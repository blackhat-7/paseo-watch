import { createHash, randomUUID, timingSafeEqual } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { mkdir, rename, rm, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { createServer as createSecureServer } from 'node:https';
import { homedir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { gzipSync } from 'node:zlib';
import { UnixWebSocket, readOwnerEndpoint } from './unix-websocket.mjs';
import { interpretVoice, lctModelIDs, tryLocalVoice, voiceContexts } from './voice.mjs';
import { createTranscriber, decodeAAC, isWatchAAC, watchPCM } from './transcribe.mjs';

const MAX_BODY = 256 * 1024;
const digest = value => createHash('sha256').update(value).digest();
const capabilities = {
  hello_rejection: true, evolvable_hello_rejection: true,
  selective_agent_timeline: true, all_providers: true,
};

class RequestError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

function hostSession({ send, close, discover, requestTimeout }) {
  const agents = new Map();
  const permissions = new Map();
  const pending = new Map();
  const permissionKey = (agentId, requestId) => JSON.stringify([agentId, requestId]);
  let bootstrapID, serverId;
  let connected = false;

  function finish(key, error, value) {
    const waiter = pending.get(key);
    if (!waiter) return;
    pending.delete(key);
    clearTimeout(waiter.timer);
    if (error) waiter.reject(error);
    else waiter.resolve(value);
  }

  function request(message, expected, key = message.requestId) {
    if (!connected) return Promise.reject(new RequestError(503, 'Daemon is offline.'));
    if (pending.has(key)) return Promise.reject(new RequestError(409, 'Request is already pending.'));
    if (pending.size >= 64) return Promise.reject(new RequestError(503, 'Too many pending requests.'));
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => finish(key, new RequestError(504, 'Daemon reply timed out.')), requestTimeout);
      pending.set(key, { resolve, reject, timer, expected });
      try { send({ type: 'session', message }); }
      catch { finish(key, new RequestError(503, 'Could not send to daemon.')); }
    });
  }

  function rememberPermission(agentId, item) {
    if (typeof agentId !== 'string' || typeof item?.id !== 'string') return;
    const { id, name, title, description } = item;
    const { command, cwd } = item.input ?? {};
    permissions.set(permissionKey(agentId, id), {
      agentId, request: { id, name, title, description, command, cwd },
    });
  }

  function forgetPermissions(agentId) {
    for (const [key, permission] of permissions) {
      if (permission.agentId === agentId) permissions.delete(key);
    }
  }

  function upsert(agent, project) {
    if (typeof agent?.id !== 'string') return;
    if (agent.archivedAt) {
      agents.delete(agent.id);
      forgetPermissions(agent.id);
      return;
    }
    const { id, title, provider, status, cwd, workspaceId, updatedAt, createdAt, lastUserMessageAt } = agent;
    const previous = agents.get(id);
    const currentBranch = project?.checkout?.currentBranch;
    const branch = typeof currentBranch === 'string' ? currentBranch.trim() || undefined : undefined;
    agents.set(id, {
      agent: { id, title, provider, status, cwd, workspaceId: workspaceId ?? previous?.agent.workspaceId, updatedAt, createdAt, lastUserMessageAt },
      project: project ? { projectName: project.projectName, workspaceName: project.workspaceName, branch } : previous?.project,
    });
    if (Array.isArray(agent.pendingPermissions)) {
      forgetPermissions(id);
      for (const item of agent.pendingPermissions) rememberPermission(id, item);
    }
  }

  function handle(frame) {
    const { type, message } = frame;
    if (type === 'hello.rejected') { close(); return; }
    if (type !== 'session' || !message?.payload) return;
    const payload = message.payload;
    const kind = message.type === 'status' ? payload.status : message.type;
    const id = payload.requestId;

    switch (kind) {
      case 'server_info':
        if (!bootstrapID) {
          serverId = payload.serverId;
          bootstrapID = randomUUID();
          send({ type: 'session', message: {
            type: 'fetch_agents_request', requestId: bootstrapID, scope: 'active',
            order: 'updated_at', page: { limit: 100 }, subscribe: {},
          } });
          discover?.();
        }
        return;
      case 'fetch_agents_response':
        if (id !== bootstrapID) return;
        for (const entry of payload.entries ?? []) upsert(entry.agent, entry.project);
        connected = true;
        return;
      case 'agent_update':
        if (payload.kind === 'upsert') upsert(payload.agent, payload.project);
        if (payload.kind === 'remove') {
          agents.delete(payload.agentId);
          forgetPermissions(payload.agentId);
        }
        return;
      case 'agent_permission_request':
        rememberPermission(payload.agentId, payload.request);
        return;
      case 'agent_permission_resolved': {
        const key = permissionKey(payload.agentId, id);
        permissions.delete(key);
        finish(key, null, payload);
        return;
      }
      case 'agent_created':
        if (!agents.has(payload.agentId)) upsert(payload.agent);
        break;
      case 'rpc_error':
        if (id === bootstrapID) { close(); return; }
        break;
      case 'agent_archived':
        agents.delete(payload.agentId);
        forgetPermissions(payload.agentId);
        break;
      case 'cancel_agent_response':
        if (payload.agent) upsert(payload.agent);
        break;
    }
    const waiter = pending.get(id);
    if (!waiter || (kind !== 'rpc_error' && !waiter.expected.includes(kind))) return;
    if (kind === 'agent.create.response') {
      const agentId = payload.agent?.id;
      if (payload.error !== null || !agentId || (payload.creation && payload.creation.phase !== 'completed')) {
        return finish(id, new RequestError(422, 'Daemon could not confirm agent creation.'));
      }
      if (!agents.has(agentId)) upsert(payload.agent);
      return finish(id, null, { kind, payload: { agentId } });
    }
    if (kind === 'rpc_error') finish(id, new RequestError(502, 'Daemon rejected the request.'));
    else finish(id, null, { kind, payload });
  }

  return {
    handle, request, agents, permissions,
    get connected() { return connected; },
    get serverId() { return serverId; },
    clear() {
      connected = false;
      bootstrapID = undefined;
      serverId = undefined;
      agents.clear();
      permissions.clear();
      for (const key of pending.keys()) finish(key, new RequestError(503, 'Daemon disconnected.'));
    },
    async respond(agentId, requestId, behavior) {
      const key = permissionKey(agentId, requestId);
      if (!connected) throw new RequestError(503, 'Daemon is offline.');
      if (!permissions.has(key)) throw new RequestError(404, 'Permission request is no longer pending.');
      await request({ type: 'agent_permission_response', agentId, requestId, response: { behavior } },
        ['agent_permission_resolved'], key);
    },
  };
}

function daemonClient({ daemonURL, auth, requestTimeout, webSocketFactory }) {
  let socket, heartbeat, reconnectTimer, listRequest, subscriptionId, selfLabel;
  let stopped = false, delay = 250, pongAt = 0;
  const clientId = randomUUID();
  const hosts = new Map();
  const routes = new Map();

  function send(frame) {
    if (socket?.readyState !== WebSocket.OPEN) throw new Error('Socket is closed.');
    socket.send(JSON.stringify(frame));
  }
  function control(message) { send({ type: 'session', message }); }
  function discover() {
    listRequest = randomUUID();
    control({ type: 'hosts.list.request', requestId: listRequest, observe: true });
  }
  const local = hostSession({ send, requestTimeout, discover, close: () => socket?.close() });

  function drop(id, notify = true) {
    const route = routes.get(id);
    if (!route) return;
    routes.delete(id);
    clearTimeout(route.timer);
    route.session?.clear();
    if (notify) {
      try { control({ type: 'hosts.route.close.request',
        ...(route.routeId ? { routeId: route.routeId } : { scopeId: route.scopeId }) }); }
      catch { /* Socket already closed. */ }
    }
  }

  function open(id) {
    const route = { requestId: randomUUID(), scopeId: randomUUID() };
    routes.set(id, route);
    route.timer = setTimeout(() => drop(id), requestTimeout);
    try { control({ type: 'hosts.route.open.request', serverId: id,
      requestId: route.requestId, scopeId: route.scopeId }); }
    catch { drop(id, false); }
  }

  function directory(value) {
    if (!Array.isArray(value?.hosts)) return;
    selfLabel = value.self?.label;
    const next = new Map(value.hosts.filter(host => host.serverId && host.serverId !== local.serverId)
      .map(host => [host.serverId, host]));
    for (const [id, host] of next) {
      const wasOnline = hosts.get(id)?.enabled && hosts.get(id)?.status === 'online';
      if (host.enabled && host.status === 'online') {
        if (!wasOnline && !routes.has(id)) open(id);
      } else drop(id);
    }
    for (const id of hosts.keys()) if (!next.has(id)) drop(id);
    hosts.clear();
    for (const [id, host] of next) hosts.set(id, host);
  }

  function handle(frame) {
    if (frame.type === 'pong') { pongAt = Date.now(); return; }
    const { type, payload } = frame.message ?? {};
    if (frame.type === 'session' && payload) {
      if (type === 'hosts.list.response' && payload.requestId === listRequest) {
        subscriptionId = payload.subscriptionId;
        directory(payload.directory);
        return;
      }
      if (type === 'hosts.changed' && subscriptionId && payload.subscriptionId === subscriptionId) {
        directory(payload.directory);
        return;
      }
      if (type === 'hosts.route.open.response' || type === 'rpc_error') {
        for (const [id, route] of routes) {
          if (route.requestId !== payload.requestId) continue;
          if (type === 'rpc_error') { drop(id); return; }
          if (route.routeId || typeof payload.routeId !== 'string') return;
          route.routeId = payload.routeId;
          const sendInner = inner => control({ type: 'hosts.route.frame.request',
            routeId: route.routeId, data: JSON.stringify(inner), binary: false });
          route.send = sendInner;
          route.session = hostSession({ send: sendInner, requestTimeout, close: () => drop(id) });
          sendInner({ type: 'hello', clientId: route.scopeId, clientType: 'cli', protocolVersion: 1, capabilities });
          return;
        }
        if (type === 'hosts.route.open.response') {
          if (typeof payload.routeId === 'string' &&
              ![...routes.values()].some(route => route.routeId === payload.routeId)) {
            control({ type: 'hosts.route.close.request', routeId: payload.routeId });
          }
          return;
        }
      }
      if (type === 'hosts.route.frame' || type === 'hosts.route.closed') {
        for (const [id, route] of routes) {
          if (route.routeId !== payload.subscriptionId) continue;
          if (type === 'hosts.route.closed') drop(id, false);
          else if (payload.binary === false && typeof payload.data === 'string') {
            const inner = JSON.parse(payload.data);
            if (inner.type === 'session' && inner.message?.type === 'status' &&
                inner.message.payload?.status === 'server_info' && inner.message.payload.serverId !== id) {
              drop(id);
              return;
            }
            route.session.handle(inner);
            if (route.session.connected) clearTimeout(route.timer);
          }
          return;
        }
      }
    }
    local.handle(frame);
    if (local.connected) delay = 250;
  }

  function disconnected(current) {
    if (socket !== current) return;
    socket = undefined;
    clearInterval(heartbeat);
    local.clear();
    for (const id of routes.keys()) drop(id, false);
    hosts.clear();
    listRequest = subscriptionId = selfLabel = undefined;
    if (!stopped) {
      reconnectTimer = setTimeout(connect, delay);
      delay = Math.min(delay * 2, 15000);
    }
  }

  function connect() {
    const current = webSocketFactory(daemonURL);
    socket = current;
    pongAt = Date.now();
    heartbeat = setInterval(() => {
      if (Date.now() - pongAt > (local.connected ? 45000 : 25000)) {
        disconnected(current);
        current.close();
        return;
      }
      if (local.connected && current.readyState === WebSocket.OPEN) {
        try { send({ type: 'ping' }); }
        catch { disconnected(current); current.close(); }
        for (const [id, host] of hosts) {
          if (!host.enabled || host.status !== 'online') continue;
          const route = routes.get(id);
          if (!route) open(id);
          else if (route.session?.connected) {
            try { route.send({ type: 'ping' }); }
            catch { drop(id); }
          }
        }
      }
    }, 10000);
    current.addEventListener('open', () => {
      if (socket === current) send({ type: 'hello', clientId, clientType: 'cli', protocolVersion: 1, auth, capabilities });
    });
    current.addEventListener('message', event => {
      if (socket !== current || typeof event.data !== 'string') return;
      try { handle(JSON.parse(event.data)); } catch { /* Ignore malformed frames. */ }
    });
    current.addEventListener('error', () => { disconnected(current); current.close(); });
    current.addEventListener('close', () => disconnected(current));
  }

  function directoryEntries() {
    const result = [...hosts].map(([serverId, host]) => ({
      serverId, label: host.label || serverId, online: routes.get(serverId)?.session?.connected === true, isSelf: false,
    }));
    if (local.serverId) result.unshift({ serverId: local.serverId, label: selfLabel || 'Local',
      online: local.connected, isSelf: true });
    return result;
  }
  function select(serverId) {
    const session = serverId == null || serverId === local.serverId ? local : routes.get(serverId)?.session;
    if (!session?.connected) throw new RequestError(503, 'Host is offline or unknown.');
    return session;
  }
  function collect(field) {
    return directoryEntries().filter(host => host.online).flatMap(host =>
      [...select(host.serverId)[field].values()].map(value => ({
        ...value, serverId: host.serverId, hostLabel: host.label,
      })));
  }

  connect();
  return {
    select, directoryEntries,
    pendingPermissions: () => collect('permissions'),
    snapshot() {
      const permissions = collect('permissions');
      const key = (host, id) => JSON.stringify([host, id]);
      const waiting = new Set(permissions.map(item => key(item.serverId, item.agentId)));
      const activity = agent => Math.max(0, ...[agent.updatedAt, agent.createdAt, agent.lastUserMessageAt]
        .map(value => Date.parse(value)).filter(Number.isFinite));
      const priority = row => Number(waiting.has(key(row.serverId, row.agent.id)));
      const agents = collect('agents').sort((a, b) => priority(b) - priority(a) ||
        activity(b.agent) - activity(a.agent));
      return { serverId: local.serverId ?? null, connected: local.connected, hosts: directoryEntries(), agents, permissions };
    },
    stop() {
      stopped = true;
      clearTimeout(reconnectTimer);
      if (socket) {
        const current = socket;
        disconnected(current);
        current.close();
      }
    },
  };
}

async function readBytes(req, limit) {
  const chunks = [];
  let size = 0;
  // Keep the response socket open long enough to send 413.
  for await (const chunk of req.iterator({ destroyOnReturn: false })) {
    size += chunk.length;
    if (size > limit) {
      req.resume();
      throw new RequestError(413, 'Request body is too large.');
    }
    chunks.push(chunk);
  }
  return Buffer.concat(chunks);
}

async function readBody(req, optional = false) {
  const bytes = await readBytes(req, MAX_BODY);
  if (optional && bytes.length === 0) return {};
  try {
    const body = JSON.parse(bytes);
    if (body && typeof body === 'object' && !Array.isArray(body)) return body;
  } catch { /* Report invalid JSON below. */ }
  throw new RequestError(400, 'Invalid JSON object.');
}

function required(value) {
  if (typeof value !== 'string' || !value.trim()) throw new RequestError(400, 'Missing or invalid field.');
  return value;
}

async function runningLctModels(url) {
  return new Set((await lctModelIDs(url)).map(id => 'lct/' + id));
}

function modelChoices(entries, serverId) {
  const choices = [];
  for (const { provider, status, enabled, models, shownModels } of entries) {
    if (status !== 'ready' || enabled === false) continue;
    for (const model of models ?? []) {
      if (model.isSelectable === false || (shownModels?.length && !shownModels.includes(model.id))) continue;
      const options = model.thinkingOptions ?? [];
      choices.push({
        serverId, provider, model: model.id, isDefault: model.isDefault,
        efforts: options.map(option => option.id),
        defaultEffort: model.defaultThinkingOptionId ?? options.find(option => option.isDefault)?.id,
      });
    }
  }
  return choices;
}

function toolPreview({ status, name, detail }) {
  const preview = { type: 'tool_call', status, name };
  if (!detail) return preview;
  preview.kind = detail.type;
  switch (detail.type) {
    case 'shell':
      preview.text = detail.command;
      preview.exitCode = detail.exitCode;
      break;
    case 'read':
    case 'edit':
    case 'write':
      preview.text = detail.filePath;
      if (detail.type === 'edit' && detail.unifiedDiff) {
        const diff = detail.unifiedDiff;
        preview.diff = diff.length > 4000 ? diff.slice(0, 4000) + '\n…' : diff;
      }
      break;
    case 'search': preview.text = detail.query; break;
    case 'sub_agent': preview.text = detail.description; break;
    case 'plain_text': preview.text = detail.label; break;
  }
  return preview;
}

function timelineEntries(entries) {
  const visible = [];
  for (const { seqStart, seqEnd, turnId, item } of entries ?? []) {
    if (!item) continue;
    const { type, text, messageId, message, name } = item;
    let display;
    if (type === 'user_message' || type === 'assistant_message') {
      if (typeof text !== 'string' || !text.length) continue;
      display = { type, text, messageId, turnId: item.turnId ?? turnId };
    } else if (type === 'error') {
      display = { type, message };
    } else if (type === 'tool_call' && name) {
      display = toolPreview(item);
    } else if (type === 'reasoning') {
      display = { type: 'thinking' };
    } else if (type === 'todo') {
      const done = item.items.filter(task => task.completed).length;
      display = { type: 'tool_call', name: 'Plan', text: `${done}/${item.items.length} done` };
    } else {
      continue;
    }
    visible.push({ seqStart, seqEnd, item: display });
  }
  return visible;
}

function acceptsGzip(header) {
  return (header ?? '').split(',').some(value => {
    const [encoding, ...parameters] = value.trim().toLowerCase().split(';');
    const quality = parameters.map(part => part.trim()).find(part => part.startsWith('q='));
    return encoding.trim() === 'gzip' && (quality === undefined || Number(quality.slice(2)) > 0);
  });
}

async function fetchTimeline(rpc, agentId, query) {
  const limit = Number(query.get('limit') ?? 15);
  if (!Number.isInteger(limit) || limit < 1 || limit > 60) {
    throw new RequestError(400, 'Invalid timeline limit.');
  }
  const epoch = query.get('beforeEpoch');
  const seq = query.get('beforeSeq');
  if ((epoch !== null || seq !== null) &&
      (!epoch?.trim() || seq === null || !/^\d+$/.test(seq) || !Number.isSafeInteger(Number(seq)))) {
    throw new RequestError(400, 'Invalid timeline cursor.');
  }
  const cursor = epoch === null ? null : { epoch, seq: Number(seq) };
  async function load(count, before) {
    const { payload } = await rpc('fetch_agent_timeline_request', {
      agentId, limit: count, direction: before ? 'before' : 'tail', projection: 'projected',
      ...(before ? { cursor: before } : {}),
    }, ['fetch_agent_timeline_response']);
    if (payload.error) throw new RequestError(422, 'Daemon could not load the timeline.');
    return payload;
  }

  let page = await load(limit, cursor);
  if (cursor && page.epoch && page.epoch !== cursor.epoch) {
    throw new RequestError(409, 'Timeline changed. Refresh the latest messages.');
  }
  const status = page.agent?.status ?? null;
  let entries = timelineEntries(page.entries);
  // A burst of tool calls should not displace the conversation on first open.
  const sparse = () => entries.length < 6 || !entries.some(({ item }) => item.type.endsWith('_message'));
  for (let i = 0; i < 2 && sparse() && page.hasOlder && page.startCursor; i++) {
    if (cursor) break; // Only the initial screen needs automatic backfill.
    const older = await load(25, page.startCursor);
    // Stop if the daemon cannot advance the cursor, or if the timeline was rebuilt.
    if (older.epoch && page.epoch && older.epoch !== page.epoch) break;
    if (older.startCursor?.epoch === page.startCursor.epoch &&
        older.startCursor?.seq >= page.startCursor.seq) break;
    entries = [...timelineEntries(older.entries), ...entries];
    page = older;
  }
  const unique = new Map(entries.map((entry, index) => [entry.seqEnd ?? `row-${index}`, entry]));
  return { agentId, status, entries: [...unique.values()], hasOlder: Boolean(page.hasOlder && page.startCursor),
    oldestCursor: page.startCursor ?? null };
}

// Coalesce writes so the request path never waits for the diagnostic file.
export function voiceEventLog(file) {
  let events = [];
  try {
    const saved = JSON.parse(readFileSync(file, 'utf8'));
    if (Array.isArray(saved)) events = saved.slice(-160);
  } catch { /* First launch or an unreadable cache. */ }
  let saving;
  async function save() {
    const temp = file + '.' + randomUUID();
    try {
      await mkdir(dirname(file), { recursive: true, mode: 0o700 });
      let snapshot;
      do {
        snapshot = events;
        await writeFile(temp, JSON.stringify(snapshot), { flag: 'wx', mode: 0o600 });
        await rename(temp, file);
      } while (events !== snapshot);
    } catch {
      await rm(temp, { force: true }).catch(() => {});
    } finally {
      saving = undefined;
    }
  }
  return event => {
    events = [...events.slice(-159), event];
    return saving ??= save();
  };
}

const traceID = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i;

const voiceInstructions = 'This chat is already open in the selected workspace. Do the work directly. Do not create chats, delegate to agents, or approve or deny permissions. Ask a specific question if a detail is missing. Keep the answer concise for speech.';

// Older Watch builds can send the whole launch instruction as the new agent's task.
function startsWithLaunch(text) {
  const words = text.toLowerCase().replace(/['’]/g, '').replace(/[^\p{L}\p{N}]+/gu, ' ').trim();
  const task = words.replace(/^(?:(?:hey|siri|paseo|please|(?:ask|tell) paseo to|(?:can|could|would|will) you|(?:i (?:want|need|would like)|id like)(?: you)? to|help me|on (?:my )?(?:pc|mac|macbook|desktop|laptop)) )+/, '');
  return /^(?:(?:start|create|open|begin|launch|make|spawn|spin up|set up)(?: me)?(?: (?:a|an|the|another))?(?: new)?|new) (?:chat|task|agent|conversation|session)\b/.test(task);
}

// Mirror the Watch's VoiceDecision and VoiceChats.localPlan shortcuts.
// Never send an acknowledgement, status shortcut or unfinished setup to a model.
const watchDecisions = new Set([
  '', 'no', 'no thanks', 'no thank you', 'nope', 'cancel', 'cancel it', 'stop', 'never mind', 'nevermind',
  'yes', 'yes please', 'yes go ahead', 'yes do it', 'yes start it', 'yes send it', 'yep', 'yeah',
  'okay go ahead', 'ok go ahead', 'ready', 'go ahead', 'do it', 'confirm', 'send', 'send it', 'start', 'start it',
]);
const watchStatus = new Set([
  'which agents are running', 'what agents are running', "what's running", 'what’s running', 'what is running', 'list my agents',
  'use paseo and tell me which agents are running', 'what needs my attention', 'which agents need me',
]);

function handledOnWatch(text) {
  const spoken = text.toLowerCase().trim();
  if (watchDecisions.has(spoken.replace(/[\s\p{P}]+/gu, ' ').trim())) return true;
  const question = spoken.replace(/^\p{P}+|\p{P}+$/gu, '');
  if (watchStatus.has(question)) return true;
  // The legacy launch guard above is broader than Watch setup. Only skip
  // interpretation for settings and unfinished commands the Watch can parse.
  const task = question.replace(/\s+/g, ' ')
    .replace(/^(?:hey )?(?:siri|paseo)[, ]+/, '')
    .replace(/^(?:(?:please|(?:can|could|would|will) you|i (?:want|need) you to|(?:ask|tell) paseo to)[, ]+)+/, '')
    .replace(/^on (?:my )?(?:pc|mac|macbook|desktop|laptop)[, ]+/, '');
  const launch = /^(?:(?:start|create|open|begin|launch|make|spawn|set up) (?:(?:a|an|the|another|me a) )?(?:new )?|new )(?:chat|task|agent|conversation|session)\b/.exec(task);
  if (!launch) return false;
  const work = task.slice(launch[0].length)
    .replace(/^ in (?:(?:my|the) )?[\p{L}\p{N}_-]+(?: (?:folder|workspace|project))?/u, '')
    .replace(/^ (?:on|of) (?:(?:my|the) )?(?:pc|mac|macbook|desktop|laptop)\b/, '');
  return !work || /^(?:[,.;:!?]? (?:and(?: then)?|to|then|that will) |[,.;:!?] )(?:(?:ask|tell) it to )?(?:check|find|summarize|search|read|list|explain|compare|review)$/.test(work);
}

function voiceFailure(error) {
  if (error?.killed || error?.name === 'TimeoutError') return 'timeout';
  if (error?.code === 'ENOENT' || error?.code === 'EACCES') return 'setup_error';
  if (error instanceof SyntaxError || error?.code === 'INVALID_RESULT') return 'invalid_result';
  return 'failed';
}

// A second opinion may resolve the action, but cannot silently change the
// destination or relax a local-only constraint from the first interpretation.
function resolveVoiceRoute(local, second) {
  if (second.action === 'blocked' || second.action === 'cancel') return second;
  const lostRoute = ['computer', 'workspace', 'chat', 'model', 'effort'].some(key =>
    local[key] && local[key].toLowerCase() !== second[key].toLowerCase());
  const result = lostRoute || (local.localOnly && second.action === 'reply') ? local : second;
  return { ...result, localOnly: local.localOnly || second.localOnly };
}

export function createGateway({
  token, daemonURL = 'ws://127.0.0.1:6767/ws', auth, requestTimeout = 45000,
  tls, interpret, transcribe, decodeAudio, voiceLog, localModels = [], lctURL,
  webSocketFactory = url => new WebSocket(url),
}) {
  if (typeof token !== 'string' || token.length < 16 || !/^[\x21-\x7e]+$/.test(token)) {
    throw new Error('Set PASEO_GATEWAY_TOKEN to at least 16 printable non-space characters. Generate it with openssl rand -hex 32.');
  }
  const peer = new URL(daemonURL);
  if (!['ws:', 'wss:'].includes(peer.protocol)) throw new Error('Invalid daemon WebSocket URL.');
  const expectedToken = digest(token);
  const daemon = daemonClient({ daemonURL, auth, requestTimeout, webSocketFactory });
  let interpreting = false;
  let transcribing = false;

  const rpcFor = serverId => (type, fields, expected) =>
    daemon.select(serverId).request({ type, requestId: randomUUID(), ...fields }, expected);
  async function catalogFor(host, rpc) {
    const read = async () => (await rpc('get_providers_snapshot_request', {}, ['get_providers_snapshot_response'])).payload.entries;
    const [snapshot, running] = await Promise.all([
      read(), host.isSelf && lctURL ? runningLctModels(lctURL) : null,
    ]);
    let entries = snapshot;
    const omp = entries.find(entry => entry.provider === 'omp');
    if (running?.size && omp?.enabled !== false &&
        [...running].some(id => !omp?.models?.some(model => model.id === id))) {
      // Paseo caches provider discovery across model switches.
      try {
        await rpc('refresh_providers_snapshot_request', { providers: ['omp'] }, ['refresh_providers_snapshot_response']);
        entries = await read();
      } catch { /* Keep the other providers from the first snapshot. */ }
    }
    const choices = modelChoices(entries, host.serverId);
    if (!host.isSelf) return choices;
    return choices.filter(choice => {
      if (running && choice.provider === 'omp' && choice.model.startsWith('lct/')) {
        if (!running.has(choice.model)) return false;
        choice.local = true;
      } else if (localModels.includes(choice.provider + '/' + choice.model)) {
        choice.local = true;
      }
      return true;
    });
  }

  const options = { requestTimeout: 60000, headersTimeout: 10000 };
  const server = tls ? createSecureServer({ ...options, ...tls }) : createServer(options);
  server.on('request', async (req, res) => {
    res.setHeader('Cache-Control', 'no-store');
    res.setHeader('Content-Type', 'application/json; charset=utf-8');
    // Only fixed event names, timing, status and the random attempt ID may be logged.
    let mark, outcome, trace;
    const header = req.headers['x-paseo-trace'];
    const tagged = typeof header === 'string' && traceID.test(header);
    const begin = stage => {
      if (!voiceLog) return;
      if (!tagged && stage !== 'transcribe' && stage !== 'interpret') return;
      if (!trace) {
        trace = tagged ? header : randomUUID();
        res.once?.('close', () => { if (!res.writableFinished) mark?.('disconnected'); });
      }
      const start = performance.now();
      mark = (result, status) => {
        voiceLog({ time: new Date().toISOString(), trace, stage, elapsedMs: Math.round(performance.now() - start), result, status });
      };
      mark('start');
    };
    const finish = status => {
      mark?.(outcome ?? (status < 400 ? 'ok' : 'rejected'), status);
      mark = outcome = undefined;
    };
    const reply = (status, value, conditional = false) => {
      finish(status);
      if (res.destroyed) return;
      const json = Buffer.from(JSON.stringify(value));
      const gzip = json.length > 1024 && acceptsGzip(req.headers['accept-encoding']);
      if (json.length > 1024 || conditional) res.setHeader('Vary', 'Accept-Encoding');
      if (conditional) {
        const etag = `"${digest(json).subarray(0, 16).toString('hex')}${gzip ? '-gzip' : ''}"`;
        res.setHeader('ETag', etag);
        const validators = req.headers['if-none-match']?.split(',') ?? [];
        if (validators.some(value => ['*', etag].includes(value.trim().replace(/^W\//, '')))) {
          res.writeHead(304);
          res.end();
          return;
        }
      }
      if (gzip) res.setHeader('Content-Encoding', 'gzip');
      res.writeHead(status);
      res.end(gzip ? gzipSync(json) : json);
    };
    function beginInterpretation() {
      begin('interpret');
      if (!interpret) {
        outcome = 'setup_error';
        throw new RequestError(404, 'Not found.');
      }
    }
    async function classify(text, context) {
      if (text.length > 4000) throw new RequestError(400, 'Expected a single request.');
      if (res.destroyed) return null;
      if (interpreting) throw new RequestError(429, 'Still interpreting a request.');
      interpreting = true;
      try {
        const local = lctURL && await tryLocalVoice(lctURL, text, context, mark);
        if (res.destroyed) return null;
        const missingTask = local?.action === 'start' && !local.message.trim();
        const uncertain = (!context || context === 'quick') && (local?.action === 'clarify' || missingTask);
        let result = local;
        if (!local || uncertain) {
          if (uncertain) mark?.(missingTask ? 'local_missing_task' : 'local_uncertain');
          mark?.('codex_start');
          try {
            const second = await interpret(text, context);
            result = uncertain ? resolveVoiceRoute(local, second) : second;
          } catch (error) {
            if (!uncertain) throw error;
            mark?.(voiceFailure(error));
          }
        }
        if (result.action === 'clarify') mark?.('needs_review');
        if (result.action === 'start' && !result.message?.trim()) mark?.('missing_task');
        outcome = result === local ? 'local' : 'codex';
        return result;
      } catch (error) {
        outcome = voiceFailure(error);
        throw new RequestError(503, 'Voice interpretation unavailable.');
      } finally {
        interpreting = false;
      }
    }
    try {
      const url = new URL(req.url, 'http://localhost');
      const path = url.pathname;
      if (!path.startsWith('/v1/')) return reply(404, { error: 'Not found.' });
      const bearer = /^Bearer ([^ ]+)$/.exec(req.headers.authorization ?? '')?.[1];
      if (!timingSafeEqual(digest(bearer ?? ''), expectedToken)) return reply(401, { error: 'Unauthorized.' });
      if (req.method === 'GET' && path === '/v1/snapshot') {
        return reply(200, { ...daemon.snapshot(), canInterpret: Boolean(interpret) }, true);
      }
      if (req.method === 'POST' && path === '/v1/transcribe/prepare' && transcribe?.prepare) {
        begin('prepare');
        if (Object.keys(await readBody(req, true)).length) throw new RequestError(400, 'Expected no audio.');
        transcribe.prepare();
        return reply(200, {});
      }
      if (req.method === 'POST' && path === '/v1/transcribe') {
        begin('transcribe');
        if (!transcribe) {
          outcome = 'setup_error';
          return reply(404, { error: 'Not found.' });
        }
        const type = req.headers['content-type'];
        const aac = type === 'audio/aac' && decodeAudio;
        if (!aac && type !== 'audio/wav') throw new RequestError(415, 'Unsupported recording type.');
        const recording = await readBytes(req, aac ? 512 * 1024 : 2 * 1024 * 1024);
        if (!(aac ? isWatchAAC(recording) : watchPCM(recording))) throw new RequestError(400, 'Invalid Watch recording.');
        if (transcribing) throw new RequestError(429, 'Already transcribing.');
        transcribing = true;
        let text;
        try {
          if (aac) mark?.('decoding');
          const wav = aac ? await decodeAudio(recording) : recording;
          if (res.destroyed) return;
          mark?.('transcribing');
          text = await transcribe(wav, mark);
          outcome = text ? 'speech' : 'empty';
        } catch (error) {
          outcome = voiceFailure(error);
          throw new RequestError(503, 'Voice transcription unavailable.');
        } finally {
          transcribing = false;
        }
        if (res.destroyed) return;
        const quick = url.searchParams.getAll('quick');
        if (quick.length !== 1 || quick[0] !== '1' || handledOnWatch(text)) return reply(200, { text });
        finish(200);
        // A failed interpretation must not discard a successfully transcribed request.
        let intent = null;
        try {
          beginInterpretation();
          intent = await classify(text.trim(), 'quick');
        } catch (error) {
          finish(error.status ?? 503);
        }
        return reply(200, { text, intent });
      }
      if (req.method === 'POST' && path === '/v1/interpret') {
        beginInterpretation();
        const body = await readBody(req);
        const text = required(body.text).trim();
        if (Object.keys(body).some(key => key !== 'text' && key !== 'context') ||
            (body.context !== undefined && !voiceContexts.includes(body.context))) {
          throw new RequestError(400, 'Expected a single request.');
        }
        return reply(200, await classify(text, body.context));
      }
      if (req.method === 'GET' && path === '/v1/workspaces') {
        begin('workspaces');
        const serverId = url.searchParams.get('serverId');
        const downloads = url.searchParams.get('downloads') === '1' ? join(homedir(), 'Downloads') : null;
        const targets = daemon.directoryEntries().filter(host => downloads ? host.isSelf :
          serverId === null ? host.online : host.serverId === serverId);
        if (serverId !== null || !targets.length) daemon.select(serverId);
        const pages = await Promise.allSettled(targets.map(async host => {
          const rpc = rpcFor(host.serverId);
          const [{ payload }, models] = await Promise.all([
            rpc('fetch_workspaces_request', { page: { limit: 20 }, filter: downloads ? { cwd: downloads } : undefined }, ['fetch_workspaces_response']),
            catalogFor(host, rpc),
          ]);
          const workspaces = (payload.entries ?? []).map(({ id, name, projectDisplayName, projectRootPath, workspaceDirectory, branch }) =>
            ({ id, name, projectDisplayName, projectRootPath, workspaceDirectory, branch, serverId: host.serverId, hostLabel: host.label }));
          if (downloads) {
            const matches = workspaces.filter(row => row.workspaceDirectory === downloads);
            const main = matches.find(row => row.name === 'Downloads') ?? matches[0];
            return { workspaces: main ? [main] : [], models };
          }
          return { workspaces, models };
        }));
        const available = pages.filter(page => page.status === 'fulfilled');
        if (!available.length && pages.length) throw pages[0].reason;
        return reply(200, {
          workspaces: available.flatMap(page => page.value.workspaces),
          models: available.flatMap(page => page.value.models),
        });
      }
      if (req.method === 'POST' && path === '/v1/agents') {
        begin('create');
        if (header !== undefined && !tagged) throw new RequestError(400, 'Invalid voice attempt ID.');
        const body = await readBody(req);
        const initialPrompt = required(body.initialPrompt);
        if (tagged && startsWithLaunch(initialPrompt)) {
          outcome = 'launch_in_prompt';
          throw new RequestError(422, 'Give the task for this chat without another launch instruction.');
        }
        const model = required(body.model);
        if (lctURL && body.provider === 'omp' && model.startsWith('lct/') &&
            daemon.select(body.serverId) === daemon.select() && !(await runningLctModels(lctURL)).has(model)) {
          throw new RequestError(409, 'That LCT model is no longer running. Refresh and review the current model.');
        }
        const fields = {
          workspaceId: required(body.workspaceId), initialPrompt,
          config: {
            cwd: required(body.cwd), provider: required(body.provider), model,
            thinkingOptionId: body.effort === undefined ? undefined : required(body.effort),
          },
        };
        const rpc = rpcFor(body.serverId);
        if (tagged) {
          fields.idempotencyKey = 'watch-voice:' + header.toLowerCase();
          fields.config.systemPrompt = voiceInstructions;
        }
        const { kind, payload } = tagged
          ? await rpc('agent.create.request', fields, ['agent.create.response'])
          : await rpc('create_agent_request', fields, ['agent_created', 'agent_create_failed']);
        if (kind === 'agent_create_failed') throw new RequestError(422, 'Daemon could not create the agent.');
        const agent = daemon.select(body.serverId).agents.get(payload.agentId)?.agent;
        return reply(201, { agentId: payload.agentId, agent });
      }
      const archive = /^\/v1\/agents\/([^/]+)$/.exec(path);
      if (req.method === 'DELETE' && archive) {
        const agentId = required(decodeURIComponent(archive[1]));
        try {
          const { payload } = await rpcFor(url.searchParams.get('serverId'))('archive_agent_request', { agentId }, ['agent_archived']);
          if (payload.agentId !== agentId) throw new RequestError(422, 'Daemon did not confirm archive.');
        } catch (error) {
          if (error instanceof RequestError && error.status === 502) {
            throw new RequestError(422, 'Daemon could not archive the agent.');
          }
          throw error;
        }
        return reply(200, { archived: true });
      }
      const route = /^\/v1\/agents\/([^/]+)\/(timeline|messages|cancel)$/.exec(path);
      if (route) {
        const agentId = required(decodeURIComponent(route[1]));
        if (req.method === 'GET' && route[2] === 'timeline') {
          const timeline = await fetchTimeline(rpcFor(url.searchParams.get('serverId')), agentId, url.searchParams);
          return reply(200, { ...timeline, permissions: daemon.pendingPermissions() }, true);
        }
        if (req.method === 'POST' && route[2] === 'messages') {
          begin('send');
          const body = await readBody(req);
          const { payload } = await rpcFor(body.serverId)('send_agent_message_request', {
            agentId, text: required(body.text), messageId: required(body.messageId),
          }, ['send_agent_message_response']);
          if (!payload.accepted || payload.error) throw new RequestError(422, 'Daemon could not send the message.');
          return reply(200, { accepted: true });
        }
        if (req.method === 'POST' && route[2] === 'cancel') {
          const body = await readBody(req, true);
          const { payload } = await rpcFor(body.serverId)('cancel_agent_request', { agentId }, ['cancel_agent_response']);
          if (payload.error) throw new RequestError(422, 'Daemon could not stop the agent.');
          return reply(200, { stopped: true });
        }
      }
      const permission = /^\/v1\/permissions\/([^/]+)$/.exec(path);
      if (req.method === 'POST' && permission) {
        const { agentId, behavior, serverId } = await readBody(req);
        if (!['allow', 'deny'].includes(behavior)) throw new RequestError(400, 'Invalid permission behavior.');
        await daemon.select(serverId).respond(required(agentId), required(decodeURIComponent(permission[1])), behavior);
        return reply(200, { resolved: true });
      }
      return reply(404, { error: 'Not found.' });
    } catch (error) {
      if (req.destroyed && !res.writable) return;
      if (error instanceof RequestError) return reply(error.status, { error: error.message });
      if (error instanceof URIError) return reply(400, { error: 'Invalid resource ID.' });
      return reply(500, { error: 'Gateway request failed.' });
    }
  });
  server.on('close', () => {
    transcribe?.close?.();
    daemon.stop();
  });
  return server;
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    const token = process.env.PASEO_GATEWAY_TOKEN;
    if (!token || token.length < 16) throw new Error('Set PASEO_GATEWAY_TOKEN. Generate it with openssl rand -hex 32.');
    let auth;
    let webSocketFactory;
    if (process.env.PASEO_DAEMON_PASSWORD) {
      auth = { kind: 'password', password: process.env.PASEO_DAEMON_PASSWORD };
    } else if (!process.env.PASEO_DAEMON_URL && readOwnerEndpoint()) {
      webSocketFactory = () => new UnixWebSocket(() => readOwnerEndpoint());
    } else {
      try {
        const credential = readFileSync(join(homedir(), '.paseo', 'local-credential'), 'utf8').trim();
        if (credential) auth = { kind: 'localCredential', token: credential };
      } catch { /* Report missing credentials below. */ }
      if (!auth) {
        throw new Error('Could not find Paseo ownerEndpoint in ~/.paseo/paseo.pid; set PASEO_DAEMON_PASSWORD or provide ~/.paseo/local-credential.');
      }
    }
    const port = Number(process.env.PASEO_GATEWAY_PORT ?? 6789);
    if (!Number.isInteger(port) || port < 1 || port > 65535) throw new Error('Invalid PASEO_GATEWAY_PORT.');
    const pem = process.env.PASEO_GATEWAY_PEM && readFileSync(process.env.PASEO_GATEWAY_PEM);
    const codex = process.env.PASEO_VOICE_CODEX;
    const sherpa = process.env.PASEO_VOICE_SHERPA;
    const ffmpeg = process.env.PASEO_VOICE_FFMPEG;
    const server = createGateway({
      token, auth, daemonURL: process.env.PASEO_DAEMON_URL, webSocketFactory,
      voiceLog: voiceEventLog(join(homedir(), '.config', 'paseo-watch', 'voice-events.json')),
      interpret: codex ? (text, context) => interpretVoice(codex, text, context) : undefined,
      transcribe: sherpa ? createTranscriber(sherpa, process.env.PASEO_VOICE_SHERPA_ADDON) : undefined,
      decodeAudio: ffmpeg ? bytes => decodeAAC(ffmpeg, bytes) : undefined,
      localModels: process.env.PASEO_VOICE_LOCAL_MODELS?.split(','),
      lctURL: process.env.PASEO_VOICE_LCT_MODELS_URL,
      tls: pem ? { key: pem, cert: pem } : undefined,
    });
    server.on('error', () => {
      console.error('Could not listen on the gateway address.');
      process.exit(1);
    });
    server.listen(port, process.env.PASEO_GATEWAY_HOST ?? '127.0.0.1', () => {
      console.log('Paseo Gateway is listening for authenticated requests.');
    });
  } catch (error) {
    console.error(error instanceof TypeError ? 'Invalid gateway configuration.' : error.message);
    process.exitCode = 1;
  }
}
