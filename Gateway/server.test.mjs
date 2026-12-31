import assert from 'node:assert/strict';
import { EventEmitter, once } from 'node:events';
import { mkdtemp, readFile, rm, stat } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createHash } from 'node:crypto';
import { createServer } from 'node:http';
import test from 'node:test';
import { Readable } from 'node:stream';
import { gunzipSync } from 'node:zlib';
import { createGateway, voiceEventLog } from './server.mjs';
import { finalVoiceResult, parseVoiceResult } from './voice.mjs';

const TOKEN = 'local-test-token-0123456789';
const agent = (id, updatedAt, pendingPermissions = []) => ({
  id, title: id, workspaceId: 'w', status: 'running', provider: 'codex', updatedAt, pendingPermissions,
});

async function listen(server) {
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  return server.address().port;
}

function frame(message) {
  const data = Buffer.from(JSON.stringify(message));
  const length = data.length < 126 ? Buffer.from([0x81, data.length]) : Buffer.from([0x81, 126, data.length >> 8, data.length & 255]);
  return Buffer.concat([length, data]);
}

function respond(packet, requests, send, top) {
  if (packet.type === 'hello') {
    requests.push(packet);
    send('status', { status: 'server_info', serverId: 'mini' });
    return;
  }
  if (packet.type === 'ping') { top({ type: 'pong' }); return; }
  const message = packet.message;
  requests.push(message);
  const { requestId, agentId } = message;
  switch (message.type) {
    case 'hosts.list.request':
      send('rpc_error', { requestId, error: 'unsupported' });
      break;
    case 'fetch_agents_request':
      send('fetch_agents_response', { requestId, entries: [
        { agent: agent('a', '2026-01-01T00:00:00Z', [{
          id: 'p1', name: 'Shell', input: { command: 'echo hello', cwd: '/tmp/work', unrelated: 'hidden' },
        }]),
          project: { projectName: 'Shared', checkout: { currentBranch: 'main' } } },
        { agent: agent('b', '2026-01-02T00:00:00Z'),
          project: { projectName: 'Other', checkout: { currentBranch: ' ' } } },
      ] });
      send('agent_update', { kind: 'upsert', agent: agent('c', '2026-01-03T00:00:00Z') });
      break;
    case 'fetch_workspaces_request':
      send('fetch_workspaces_response', { requestId, entries: [{ id: 'w', name: 'Workspace', workspaceDirectory: '/tmp/work' }] });
      break;
    case 'get_providers_snapshot_request':
      send('get_providers_snapshot_response', { requestId, entries: [
        { provider: 'codex', status: 'ready', models: [
          { id: 'example', isDefault: true, thinkingOptions: [{ id: 'low' }, { id: 'high' }], defaultThinkingOptionId: 'low' },
          { id: 'hidden', isSelectable: false },
        ] },
        { provider: 'omp', status: 'ready', shownModels: ['one/two'], models: [{ id: 'one/two' }, { id: 'other' }] },
        { provider: 'disabled', status: 'ready', enabled: false, models: [{ id: 'other' }] },
        { provider: 'offline', status: 'unavailable', models: [{ id: 'other' }] },
      ] });
      break;
    case 'agent.create.request':
      send('agent.create.response', { requestId, agent: agent('voice', '2026-01-04T00:00:00Z'), error: null });
      break;
    case 'create_agent_request':
      if (message.initialPrompt === 'reject') {
        send('status', { status: 'agent_create_failed', requestId, error: 'test failure' });
      } else {
        send('status', { status: 'agent_created', requestId, agentId: 'new', agent: agent('new', '2026-01-04T00:00:00Z', [{ id: 'p2', name: 'Shell' }]) });
      }
      break;
    case 'fetch_agent_timeline_request': {
      const epoch = 'test+epoch';
      const current = message.cursor?.seq;
      let entries;
      let startCursor;
      let hasOlder;
      if (agentId === 'gzip') {
        entries = [{ seqStart: 4, seqEnd: 4, item: { type: 'assistant_message', text: 'Compressible '.repeat(180) } }];
        hasOlder = false;
      } else if (agentId === 'activity') {
        entries = [
          { seqEnd: 1, item: { type: 'tool_call', name: 'Bash', status: 'completed',
            detail: { type: 'shell', command: 'git status', exitCode: 0, output: 'private output' } } },
          { seqEnd: 2, item: { type: 'tool_call', name: 'Edit', status: 'running',
            detail: { type: 'edit', filePath: '/tmp/example', unifiedDiff: '+new line', oldString: 'private text' } } },
          { seqEnd: 3, item: { type: 'tool_call', name: 'Agent', status: 'failed',
            detail: { type: 'unknown', input: 'private input', output: 'private output' } } },
        ];
        hasOlder = false;
      } else if (current === undefined) {
        entries = [
          { seqStart: 18, seqEnd: 18, item: { type: 'reasoning', text: 'private thinking' } },
          { seqStart: 19, seqEnd: 19, item: { type: 'tool_call', status: 'completed', output: 'discarded' } },
          { seqStart: 20, seqEnd: 20, item: { type: 'tool_call', status: 'running', name: 'Shell', input: 'private', output: 'private' } },
          { seqStart: 21, seqEnd: 21, turnId: 'turn', item: { type: 'assistant_message', text: 'Done', messageId: 'message', input: 'discarded' } },
        ];
        startCursor = { epoch, seq: 18 };
        hasOlder = true;
      } else {
        entries = [{ seqStart: current - 1, seqEnd: current - 1, item: { type: 'user_message', text: 'Older' } }];
        startCursor = { epoch, seq: current - 1 };
        hasOlder = current > 2;
      }
      send('fetch_agent_timeline_response', { requestId, agentId, agent: { status: 'running' },
        epoch, entries, hasOlder, startCursor });
      break;
    }
    case 'send_agent_message_request':
      send('send_agent_message_response', { requestId, accepted: true });
      break;
    case 'archive_agent_request':
      if (agentId === 'missing') send('rpc_error', { requestId, error: 'missing' });
      else send('agent_archived', { requestId, agentId, archivedAt: '2026-01-05T00:00:00Z' });
      break;
    case 'cancel_agent_request':
      send('cancel_agent_response', { requestId, error: null });
      break;
    case 'agent_permission_response':
      send('agent_permission_resolved', { requestId, agentId, resolution: message.response });
      break;
  }
}

function inProcessDaemon(onRequest) {
  const requests = [];
  return {
    requests,
    socketFactory() {
      const socket = new EventTarget();
      socket.readyState = WebSocket.OPEN;
      const top = message => queueMicrotask(() => {
        if (socket.readyState === WebSocket.OPEN) {
          socket.dispatchEvent(new MessageEvent('message', { data: JSON.stringify(message) }));
        }
      });
      socket.send = data => {
        const packet = JSON.parse(data);
        const send = (type, payload) => top({ type: 'session', message: { type, payload } });
        if (!onRequest?.(packet.message, send)) respond(packet, requests, send, top);
      };
      socket.close = () => {
        socket.readyState = WebSocket.CLOSED;
        socket.dispatchEvent(new Event('close'));
      };
      queueMicrotask(() => socket.dispatchEvent(new Event('open')));
      return socket;
    },
    close() {},
  };
}

function inProcessRequest(server, path, body, token, method, encoding, etag, trace, type = 'audio/wav') {
  return new Promise(resolve => {
    const req = Object.assign(Readable.from(body === undefined ? [] : [Buffer.isBuffer(body) ? body : Buffer.from(JSON.stringify(body))]), {
      url: '/v1/' + path, method,
      headers: { ...(token ? { authorization: 'Bearer ' + token } : {}), 'accept-encoding': encoding, ...(etag ? { 'if-none-match': etag } : {}) },
    });
    if (trace) req.headers['x-paseo-trace'] = trace;
    if (Buffer.isBuffer(body)) req.headers['content-type'] = type;
    const headers = new Headers();
    const res = Object.assign(new EventEmitter(), {
      writable: true, status: 0, headers,
      setHeader(name, value) { headers.set(name, value); },
      writeHead(status) { this.status = status; },
      end(data) { resolve({ status: this.status, headers, text: () => data?.toString() ?? '', json: () => JSON.parse(headers.get('content-encoding') === 'gzip' ? gunzipSync(data) : data) }); },
    });
    server.emit('request', req, res);
  });
}

async function mockDaemon() {
  const sockets = new Set();
  const requests = [];
  const server = createServer();
  server.on('upgrade', (req, socket) => {
    sockets.add(socket);
    socket.on('close', () => sockets.delete(socket));
    const accept = createHash('sha1').update(req.headers['sec-websocket-key'] + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest('base64');
    socket.write('HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ' + accept + '\r\n\r\n');
    let buffer = Buffer.alloc(0);
    const send = (type, payload) => socket.write(frame({ type: 'session', message: { type, payload } }));
    socket.on('data', chunk => {
      buffer = Buffer.concat([buffer, chunk]);
      while (buffer.length >= 2) {
        const opcode = buffer[0] & 15;
        let length = buffer[1] & 127;
        let offset = 2;
        if (length === 126) {
          if (buffer.length < 4) return;
          length = buffer.readUInt16BE(2);
          offset = 4;
        }
        if (buffer.length < offset + 4 + length) return;
        const mask = buffer.subarray(offset, offset + 4);
        const payload = Buffer.from(buffer.subarray(offset + 4, offset + 4 + length));
        buffer = buffer.subarray(offset + 4 + length);
        for (let i = 0; i < payload.length; i++) payload[i] ^= mask[i % 4];
        if (opcode === 8) { socket.end(); return; }
        if (opcode !== 1) continue;
        const packet = JSON.parse(payload);
        respond(packet, requests, send, message => socket.write(frame(message)));
      }
    });
  });
  const port = await listen(server);
  return { port, requests, close() { for (const socket of sockets) socket.destroy(); server.close(); } };
}

test('rejects missing or weak startup tokens', () => {
  assert.throws(() => createGateway({ token: '' }), /openssl rand -hex 32/);
});

test('only one authenticated, valid Watch recording reaches local transcription at a time', async t => {
  // Mono 16 kHz PCM with a metadata chunk before the samples.
  const wav = Buffer.from('524946463000000057415645666d74201000000001000100803e0000007d000002001000' +
    '4a554e4b00000000646174610400000000000000', 'hex');
  const events = [];
  const pending = Promise.withResolvers();
  let calls = 0;
  const gateway = createGateway({
    token: TOKEN, webSocketFactory: inProcessDaemon().socketFactory,
    voiceLog: event => events.push(event),
    transcribe: async bytes => {
      assert.deepEqual(bytes, wav);
      if (++calls === 1) return pending.promise;
      if (calls === 2) throw new Error('private input');
      return '';
    },
  });
  t.after(() => gateway.emit('close'));
  const upload = (body, token = TOKEN) => inProcessRequest(gateway, 'transcribe', body, token, 'POST');
  assert.equal((await upload(wav, 'wrong')).status, 401);
  assert.equal((await upload({})).status, 415);
  assert.equal((await upload(Buffer.alloc(2 * 1024 * 1024 + 1))).status, 413);
  assert.equal((await upload(wav.subarray(0, -1))).status, 400);
  const stereo = Buffer.from(wav);
  stereo.writeUInt16LE(2, 22);
  assert.equal((await upload(stereo)).status, 400);
  assert.equal(calls, 0);
  const first = upload(wav);
  await new Promise(resolve => setImmediate(resolve));
  assert.equal((await upload(wav)).status, 429);
  pending.resolve('Which agents are running?');
  assert.deepEqual((await first).json(), { text: 'Which agents are running?' });
  const failure = await upload(wav);
  assert.equal(failure.status, 503);
  assert.doesNotMatch(failure.text(), /private input/);
  assert.deepEqual((await upload(wav)).json(), { text: '' });
  assert.ok(events.every(event => event.stage === 'transcribe' && event.trace.length === 36));
  assert.deepEqual(events.filter(event => event.status).map(event => [event.status, event.result]), [
    [415, 'rejected'], [413, 'rejected'], [400, 'rejected'], [400, 'rejected'], [429, 'rejected'],
    [200, 'speech'], [503, 'failed'], [200, 'empty'],
  ]);
  assert.doesNotMatch(JSON.stringify(events), /Which agents|private input|52494646/);
});

test('authenticated warmup and bounded AAC use the same single speech slot as WAV', async t => {
  const frame = Buffer.from('fff9606001600000d00007', 'hex'); // 16 kHz mono AAC-LC silence
  const events = [], pcm = Buffer.from('decoded');
  const decoding = Promise.withResolvers();
  let prepared = 0, decoded = 0;
  const transcribe = async wav => {
    assert.equal(wav, pcm);
    return 'private speech';
  };
  transcribe.prepare = () => { prepared++; };
  const gateway = createGateway({
    token: TOKEN, webSocketFactory: inProcessDaemon().socketFactory, transcribe,
    voiceLog: event => events.push(event),
    decodeAudio: bytes => {
      decoded++;
      assert.deepEqual(bytes, frame);
      return decoding.promise;
    },
  });
  t.after(() => gateway.emit('close'));
  const post = (path, body, token = TOKEN) => inProcessRequest(gateway, path, body, token, 'POST',
    undefined, undefined, '12345678-ABCD-4321-ABCD-123456789ABC', 'audio/aac');
  assert.equal((await post('transcribe/prepare', {}, 'wrong')).status, 401);
  assert.equal((await post('transcribe/prepare', { audio: 'private' })).status, 400);
  assert.equal(prepared, 0);
  assert.equal((await post('transcribe/prepare', {})).status, 200);
  assert.equal(prepared, 1);
  assert.equal((await post('transcribe', frame, 'wrong')).status, 401);
  assert.equal((await post('transcribe', frame.subarray(0, -1))).status, 400);
  const stereo = Buffer.from(frame);
  stereo[3] = 0x80;
  assert.equal((await post('transcribe', stereo)).status, 400);
  assert.equal((await post('transcribe', Buffer.concat(Array(800).fill(frame)))).status, 400);
  assert.equal((await post('transcribe', Buffer.alloc(512 * 1024 + 1))).status, 413);
  assert.equal(decoded, 0);
  const request = post('transcribe', frame);
  await new Promise(resolve => setImmediate(resolve));
  assert.equal((await post('transcribe', frame)).status, 429);
  decoding.resolve(pcm);
  assert.deepEqual((await request).json(), { text: 'private speech' });
  assert.equal(decoded, 1);
  assert.equal(events.filter(e => e.stage === 'prepare' && e.status === 200).length, 1);
  assert.equal(events.filter(e => e.result === 'decoding').length, 1);
  assert.doesNotMatch(JSON.stringify(events), /private|fff960/);
});

test('interpretation cannot introduce a message or silently drop local execution', () => {
  const result = { action: 'start', computer: 'PC', workspace: 'Example', chat: '', model: 'Example',
    effort: 'high', localOnly: false, message: 'Invented task' };
  const text = 'On the PC use a local model and count the files';
  assert.deepEqual(parseVoiceResult(JSON.stringify(result), text), { ...result, message: '', localOnly: true });
  assert.throws(() => parseVoiceResult(JSON.stringify({ ...result, action: 'approve' }), text));
  assert.throws(() => parseVoiceResult(JSON.stringify({ ...result, cwd: '/untrusted' }), text));
});

test('spoken corrections cannot authorize work or replace task text with invented content', () => {
  const edit = { action: 'start', computer: '', workspace: '', chat: '', model: 'Example',
    effort: 'high', localOnly: false, message: '' };
  const words = 'No, use local Example with high effort';
  assert.deepEqual(parseVoiceResult(JSON.stringify(edit), words, 'review'), { ...edit, localOnly: true });
  for (const invalid of [{ action: 'accept' }, { action: 'reply' }, { message: 'Do new work' }]) {
    assert.throws(() => parseVoiceResult(JSON.stringify({ ...edit, ...invalid }), words, 'review'));
  }
});

test('LCT selects the local provider without pinning the current model name', () => {
  const result = { action: 'start', computer: '', workspace: '', chat: '', model: '',
    effort: '', localOnly: false, message: 'Run tests' };
  const request = parseVoiceResult(JSON.stringify(result), 'Use LCT. Run tests');
  assert.equal(request.localOnly, true);
  assert.equal(request.model, 'lct');
  const changed = parseVoiceResult(JSON.stringify({ ...result, message: '' }), 'Use my local model instead', 'review');
  assert.equal(changed.localOnly, true);
  assert.equal(changed.model, 'default');
});

test('LCT follows the live endpoint, refreshes OMP and refuses stale confirmations', async t => {
  const lctURL = 'http://127.0.0.1:6868/v1/models';
  let active = 'first', cached = 'first', refreshes = 0;
  t.mock.method(globalThis, 'fetch', async (url, options) => {
    assert.equal(url, lctURL);
    assert.equal(options.redirect, 'error');
    assert.equal(options.headers, undefined);
    if (!active) throw new Error('offline');
    return Response.json({ data: [{ id: active }] });
  });
  const mock = inProcessDaemon((message, send) => {
    const requestId = message?.requestId;
    if (message?.type === 'get_providers_snapshot_request') {
      send('get_providers_snapshot_response', { requestId, entries: [
        { provider: 'omp', status: 'ready', models: [
          { id: 'lct/' + cached, thinkingOptions: [{ id: 'low', isDefault: true }] },
          { id: 'lct-other/' + cached }
        ] },
        { provider: 'other', status: 'ready', models: [{ id: 'lct/' + cached }] },
      ] });
      return true;
    }
    if (message?.type === 'refresh_providers_snapshot_request') {
      assert.deepEqual(message.providers, ['omp']);
      refreshes++;
      cached = active;
      send('refresh_providers_snapshot_response', { requestId, acknowledged: true });
      return true;
    }
  });
  const gateway = createGateway({ token: TOKEN, webSocketFactory: mock.socketFactory, lctURL });
  t.after(() => gateway.emit('close'));
  await new Promise(resolve => setImmediate(resolve));
  const get = async () => (await inProcessRequest(gateway, 'workspaces', undefined, TOKEN, 'GET')).json();
  const create = model => inProcessRequest(gateway, 'agents', {
    serverId: 'mini', workspaceId: 'w', provider: 'omp', model, cwd: '/tmp/work', initialPrompt: 'check'
  }, TOKEN, 'POST');
  const local = async () => (await get()).models.filter(m => m.local);
  assert.deepEqual((await local()).map(m => m.model), ['lct/first']);
  assert.equal(refreshes, 0);
  active = 'second';
  assert.equal((await create('lct/first')).status, 409);
  assert.deepEqual(await local(), [{ serverId: 'mini', provider: 'omp', model: 'lct/second',
    efforts: ['low'], defaultEffort: 'low', local: true }]);
  assert.equal(refreshes, 1);
  assert.equal((await create('lct/second')).status, 201);
  active = null;
  assert.equal((await create('lct/second')).status, 409);
  assert.deepEqual((await get()).models.map(m => m.provider + '/' + m.model),
    ['omp/lct-other/second', 'other/lct/second']);
  assert.deepEqual(mock.requests.filter(m => m.type === 'create_agent_request').map(m => m.config.model), ['lct/second']);
});

test('authenticated gateway routes with a mock WebSocket daemon', async t => {
  const interpreted = [];
  let mock;
  try { mock = await mockDaemon(); }
  catch (error) {
    if (error.code !== 'EPERM' && error.code !== 'EACCES') throw error;
    t.diagnostic('Loopback bind is blocked. Using in-process HTTP requests and mock WebSocket frames.');
    mock = inProcessDaemon();
  }
  const gateway = createGateway({
    token: TOKEN, daemonURL: mock.port ? 'ws://127.0.0.1:' + mock.port + '/ws' : undefined,
    interpret: async (text, context) => { interpreted.push([text, context]); return { action: 'running' }; },
    localModels: ['omp/one/two'],
    auth: { kind: 'localCredential', token: 'mock' }, webSocketFactory: mock.socketFactory,
  });
  t.after(() => {
    if (gateway.listening) gateway.close();
    else gateway.emit('close');
    mock.close();
  });
  const port = mock.port ? await listen(gateway) : undefined;
  async function call(path, { body, token = TOKEN, status = 200, method = body === undefined ? "GET" : "POST", encoding = "identity", withHeaders = false, etag } = {}) {
    const response = port ? await fetch('http://127.0.0.1:' + port + '/v1/' + path, {
      method,
      headers: { ...(token ? { Authorization: 'Bearer ' + token } : {}), 'Accept-Encoding': encoding, ...(etag ? { 'If-None-Match': etag } : {}) },
      body: body === undefined ? undefined : JSON.stringify(body),
    }) : await inProcessRequest(gateway, path, body, token, method, encoding, etag);
    assert.equal(response.status, status);
    assert.equal(response.headers.get('cache-control'), 'no-store');
    const data = status === 304 ? await response.text() : await response.json();
    return withHeaders ? { data, headers: response.headers } : data;
  }
  await t.test('401 for missing and incorrect tokens', async () => {
    for (const token of ['', 'incorrect']) assert.deepEqual(await call('snapshot', { token, status: 401 }), { error: 'Unauthorized.' });
  });
  await t.test('only authenticated dictation reaches the interpreter, with no daemon action', async () => {
    const body = { text: 'What is running?' };
    await call('interpret', { body, token: 'wrong', status: 401 });
    await call('interpret', { body: { ...body, history: [] }, status: 400 });
    await call('interpret', { body: { text: ' ' }, status: 400 });
    assert.deepEqual(await call('interpret', { body }), { action: 'running' });
    await call('interpret', { body: { ...body, context: 'private conversation' }, status: 400 });
    await call('interpret', { body: { ...body, context: 'review' } });
    assert.deepEqual(interpreted, [[body.text, undefined], [body.text, 'review']]);
    assert.ok(!mock.requests.some(request => ['create_agent_request','send_agent_message_request'].includes(request.type)));
  });
  await t.test('snapshot and live update with pending permission priority', async () => {
    let snapshot;
    for (let attempt = 0; attempt < 50; attempt++) {
      snapshot = await call('snapshot');
      if (snapshot.agents.length === 3) break;
      await new Promise(resolve => setTimeout(resolve, 20));
    }
    assert.equal(snapshot.connected, true);
    assert.equal(snapshot.serverId, 'mini');
    assert.deepEqual(snapshot.agents.map(entry => entry.agent.id), ['a', 'c', 'b']);
    assert.deepEqual(snapshot.permissions[0].request, {
      id: 'p1', name: 'Shell', command: 'echo hello', cwd: '/tmp/work',
    });
    assert.equal(mock.requests[0].clientType, 'cli');
    assert.equal(mock.requests[0].auth.kind, 'localCredential');
    assert.equal(mock.requests[0].capabilities.all_providers, true);
    assert.deepEqual(mock.requests[1].subscribe, {});
    assert.equal(mock.requests[1].page.limit, 100);
  });
  await t.test('workspaces', async () => {
    const page = await call('workspaces');
    assert.equal(page.workspaces[0].id, 'w');
    assert.equal(mock.requests.findLast(row => row.type === 'fetch_workspaces_request').page.limit, 20);
    assert.deepEqual(page.models, [
      { serverId: 'mini', provider: 'codex', model: 'example', isDefault: true, efforts: ['low', 'high'], defaultEffort: 'low' },
      { serverId: 'mini', provider: 'omp', model: 'one/two', efforts: [], local: true },
    ]);
  });
  await t.test('create agent and reject failed creation', async () => {
    const body = { workspaceId: 'w', cwd: '/tmp/work', provider: 'codex', model: 'example', effort: 'high', initialPrompt: 'hello' };
    assert.equal((await call('agents', { body, status: 201 })).agent.id, 'new');
    assert.deepEqual(mock.requests.at(-1).config, { cwd: '/tmp/work', provider: 'codex', model: 'example', thinkingOptionId: 'high' });
    await call('agents', { body: { ...body, provider: 'omp', model: 'one/two', effort: undefined }, status: 201 });
    assert.deepEqual(mock.requests.at(-1).config, { cwd: '/tmp/work', provider: 'omp', model: 'one/two' });
    await call('agents', { body: { ...body, model: '' }, status: 400 });
    await call('agents', { body: { ...body, initialPrompt: 'reject' }, status: 422 });
  });
  await t.test('timeline is trimmed and a sparse tail backfills twice', async () => {
    const offset = mock.requests.length;
    const page = await call('agents/a/timeline');
    assert.deepEqual(page.entries.map(entry => entry.seqEnd), [16, 17, 18, 20, 21]);
    assert.deepEqual(page.entries[2].item, { type: 'thinking' });
    assert.deepEqual(page.entries[3].item, { type: 'tool_call', status: 'running', name: 'Shell' });
    assert.deepEqual(page.entries[4].item, { type: 'assistant_message', text: 'Done', messageId: 'message', turnId: 'turn' });
    assert.doesNotMatch(JSON.stringify(page), /private|discarded/);
    assert.deepEqual(page.oldestCursor, { epoch: 'test+epoch', seq: 16 });
    assert.equal(page.hasOlder, true);
    const requests = mock.requests.slice(offset);
    assert.deepEqual(requests.map(item => [item.direction, item.limit]), [['tail', 15], ['before', 25], ['before', 25]]);
    assert.ok(requests.every(item => item.wholeTurns === undefined && item.projection === 'projected'));
  });
  await t.test('tool activity includes commands, status and diffs without raw inputs or output', async () => {
    const page = await call('agents/activity/timeline');
    assert.deepEqual(page.entries.map(row => row.item), [
      { type: 'tool_call', name: 'Bash', kind: 'shell', status: 'completed', text: 'git status', exitCode: 0 },
      { type: 'tool_call', name: 'Edit', kind: 'edit', status: 'running', text: '/tmp/example', diff: '+new line' },
      { type: 'tool_call', name: 'Agent', kind: 'unknown', status: 'failed' },
    ]);
  });
  await t.test('before cursor forwards one bounded request and validates inputs', async () => {
    const offset = mock.requests.length;
    const page = await call('agents/a/timeline?limit=60&beforeEpoch=test%2Bepoch&beforeSeq=16');
    assert.equal(page.entries[0].seqEnd, 15);
    assert.equal(mock.requests.length, offset + 1);
    assert.equal(mock.requests.at(-1).direction, 'before');
    assert.deepEqual(mock.requests.at(-1).cursor, { epoch: 'test+epoch', seq: 16 });
    await call('agents/a/timeline?limit=61', { status: 400 });
    await call('agents/a/timeline?beforeSeq=16', { status: 400 });
  });
  await t.test('gzip is negotiated only for larger payloads when accepted', async () => {
    const zipped = await call('agents/gzip/timeline', { encoding: 'gzip, br', withHeaders: true });
    assert.equal(zipped.headers.get('content-encoding'), 'gzip');
    assert.equal(zipped.headers.get('vary'), 'Accept-Encoding');
    assert.equal(zipped.data.entries[0].item.text, 'Compressible '.repeat(180));
    const validator = zipped.headers.get('etag');
    assert.match(validator, /^"[a-f0-9]{32}-gzip"$/);
    const unchanged = await call('agents/gzip/timeline',
      { encoding: 'gzip', etag: validator, status: 304, withHeaders: true });
    assert.equal(unchanged.headers.get('etag'), validator);
    assert.equal(unchanged.data, '');
    const plain = await call('agents/gzip/timeline', { etag: validator, withHeaders: true });
    assert.notEqual(plain.headers.get('etag'), validator);
    const refused = await call('agents/gzip/timeline', { encoding: 'gzip;q=0', withHeaders: true });
    assert.equal(refused.headers.get('content-encoding'), null);
    const small = await call('agents/a/timeline', { encoding: 'gzip', withHeaders: true });
    assert.equal(small.headers.get('content-encoding'), null);
  });
  await t.test('message', async () => {
    assert.deepEqual(await call('agents/a/messages', { body: { text: 'hello', messageId: 'm' } }), { accepted: true });
    assert.equal(mock.requests.at(-1).messageId, 'm');
  });
  await t.test('cancel', async () => {
    assert.deepEqual(await call('agents/a/cancel', { body: {} }), { stopped: true });
  });
  await t.test('snapshot and timeline validators change when a permission resolves', async () => {
    const paths = ['snapshot', 'agents/a/timeline'];
    const before = [];
    for (const path of paths) {
      const first = await call(path, { withHeaders: true });
      const etag = first.headers.get('etag');
      assert.match(etag, /^"[a-f0-9]{32}"$/);
      assert.ok(first.data.permissions.some(item => item.request.id === 'p1'));
      const unchanged = await call(path, { etag, status: 304, withHeaders: true });
      assert.equal(unchanged.headers.get('etag'), etag);
      assert.equal(unchanged.data, '');
      before.push(etag);
    }
    assert.deepEqual(await call('permissions/p1', { body: { agentId: 'a', behavior: 'allow' } }), { resolved: true });
    for (const [i, path] of paths.entries()) {
      const changed = await call(path, { etag: before[i], withHeaders: true });
      assert.notEqual(changed.headers.get('etag'), before[i]);
      assert.deepEqual(changed.data.permissions.map(item => item.request.id), ['p2']);
    }
  });
  await t.test('DELETE archives the agent and discards its pending permissions', async () => {
    await call('agents/missing', { method: 'DELETE', status: 422 });
    assert.equal((await call('snapshot')).permissions[0].agentId, 'new');
    assert.deepEqual(await call('agents/new', { method: 'DELETE' }), { archived: true });
    assert.equal(mock.requests.at(-1).type, 'archive_agent_request');
    const snapshot = await call('snapshot');
    assert.equal(snapshot.agents.some(entry => entry.agent.id === 'new'), false);
    assert.deepEqual(snapshot.permissions, []);
  });
  await t.test('oversize body gets 413', async () => {
    await call('agents/a/messages', { body: { text: 'x'.repeat(256 * 1024), messageId: 'm' }, status: 413 });
  });
});

test('aggregates connected hosts and routes operations by server ID', async t => {
  const requests = [];
  let emit, routeId, openCount = 0;
  const directory = status => ({
    self: { serverId: 'mini', label: 'Mac mini' },
    hosts: [{ serverId: 'air', label: 'MacBook Air', enabled: true, status }],
  });
  const gateway = createGateway({
    token: TOKEN,
    webSocketFactory() {
      const socket = new EventTarget();
      socket.readyState = WebSocket.OPEN;
      function top(frame) {
        queueMicrotask(() => socket.dispatchEvent(new MessageEvent('message', { data: JSON.stringify(frame) })));
      }
      emit = (type, payload) => top({ type: 'session', message: { type, payload } });
      socket.send = data => {
        const frame = JSON.parse(data);
        const message = frame.message;
        const { requestId } = message ?? {};
        switch (message?.type) {
          case 'hosts.list.request':
            assert.equal(message.observe, true);
            emit('hosts.list.response', { requestId, directory: directory('online'), subscriptionId: 'directory' });
            break;
          case 'hosts.route.open.request':
            assert.equal(message.serverId, 'air');
            routeId = 'route-' + ++openCount;
            emit('hosts.route.open.response', { requestId, routeId });
            break;
          case 'hosts.route.frame.request': {
            assert.equal(message.routeId, routeId);
            assert.equal(message.binary, false);
            const inner = JSON.parse(message.data);
            const deliver = (type, payload) => emit('hosts.route.frame', {
              subscriptionId: routeId, binary: false,
              data: JSON.stringify({ type: 'session', message: { type, payload } }),
            });
            if (inner.type === 'hello') {
              assert.equal(inner.auth, undefined);
              assert.equal(inner.capabilities.all_providers, true);
              deliver('status', { status: 'server_info', serverId: 'air' });
            } else respond(inner, requests, deliver, () => {});
            break;
          }
          case 'hosts.route.close.request': break;
          default: respond(frame, [], emit, top);
        }
      };
      socket.close = () => { socket.readyState = WebSocket.CLOSED; };
      queueMicrotask(() => socket.dispatchEvent(new Event('open')));
      return socket;
    },
  });
  t.after(() => gateway.emit('close'));
  const call = async (path, method = 'GET', body, status = 200) => {
    const response = await inProcessRequest(gateway, path, body, TOKEN, method, 'identity');
    assert.equal(response.status, status);
    return response.json();
  };
  await new Promise(resolve => setImmediate(resolve));
  let snapshot = await call('snapshot');
  assert.deepEqual(snapshot.hosts.map(host => [host.label, host.online]), [['Mac mini', true], ['MacBook Air', true]]);
  assert.deepEqual(snapshot.agents.filter(row => row.agent.id === 'a').map(row => row.agent.workspaceId), ['w', 'w']);
  assert.equal(snapshot.agents.find(row => row.agent.id === 'a').project.branch, 'main');
  assert.equal('branch' in snapshot.agents.find(row => row.agent.id === 'b').project, false);
  assert.deepEqual(snapshot.permissions.map(row => row.serverId), ['mini', 'air']);
  assert.deepEqual((await call('workspaces')).workspaces.map(row => row.serverId), ['mini', 'air']);
  assert.deepEqual((await call('workspaces?serverId=air')).workspaces.map(row => row.serverId), ['air']);
  assert.deepEqual((await call('workspaces?serverId=air')).models.map(row => row.serverId), ['air', 'air']);
  const timeline = await call('agents/a/timeline?serverId=air');
  assert.ok(timeline.entries.length);
  assert.equal(timeline.permissions.length, 2);
  assert.ok(requests.some(message => message.type === 'fetch_agent_timeline_request'));
  await call('agents/a/messages', 'POST', { text: 'Hello', messageId: 'm', serverId: 'air' });
  assert.equal(requests.at(-1).type, 'send_agent_message_request');
  await call('permissions/p1', 'POST', { serverId: 'air', agentId: 'a', behavior: 'allow' });
  assert.deepEqual((await call('snapshot')).permissions.map(row => row.serverId), ['mini']);
  await call('agents/a?serverId=air', 'DELETE');
  assert.deepEqual((await call('snapshot')).agents.filter(row => row.agent.id === 'a').map(row => row.serverId), ['mini']);
  emit('hosts.route.closed', { subscriptionId: routeId, code: 'offline' });
  await new Promise(resolve => setImmediate(resolve));
  snapshot = await call('snapshot');
  assert.equal(snapshot.hosts.find(host => host.serverId === 'air').online, false);
  assert.ok(snapshot.agents.every(row => row.serverId === 'mini'));
  await call('agents/a/timeline?serverId=air', 'GET', undefined, 503);
  emit('hosts.changed', { subscriptionId: 'directory', directory: directory('offline') });
  emit('hosts.changed', { subscriptionId: 'directory', directory: directory('online') });
  await new Promise(resolve => setImmediate(resolve));
  snapshot = await call('snapshot');
  assert.equal(openCount, 2);
  assert.ok(snapshot.agents.some(row => row.serverId === 'air'));
});

test('quick asks resolve the PC home directory and prefer its main Downloads workspace', async t => {
  const { homedir } = await import('node:os');
  const cwd = homedir() + '/Downloads';
  const daemon = inProcessDaemon((message, send) => {
    if (message?.type !== 'fetch_workspaces_request') return false;
    send('fetch_workspaces_response', { requestId: message.requestId, entries: [
      { id: 'other', name: 'Downloads', workspaceDirectory: '/tmp/Downloads' },
      { id: 'old', name: 'Previous', workspaceDirectory: cwd },
      { id: 'main', name: 'Downloads', workspaceDirectory: cwd },
    ] });
    assert.equal(message.filter.cwd, cwd);
    return true;
  });
  const gateway = createGateway({ token: TOKEN, webSocketFactory: daemon.socketFactory });
  t.after(() => gateway.emit('close'));
  await new Promise(resolve => setImmediate(resolve));
  const page = await inProcessRequest(gateway, 'workspaces?downloads=1', undefined, TOKEN, 'GET');
  assert.deepEqual(page.json().workspaces.map(row => row.id), ['main']);
});

test('only the Watch quick context supports direct asks and local-only requests stay local', () => {
  const result = { action: 'quick', message: '', computer: '', workspace: '', model: '', effort: '', chat: '', localOnly: false };
  assert.throws(() => parseVoiceResult(JSON.stringify(result), 'Hello'));
  assert.throws(() => parseVoiceResult(JSON.stringify(result), 'Hello', 'review'));
  const ask = parseVoiceResult(JSON.stringify(result), 'Use my local model to list files', 'quick');
  assert.equal(ask.localOnly, true);
});

test('Watch interpretation uses the active LCT model, or falls back once without dispatching work', async t => {
  const mock = inProcessDaemon();
  const calls = [];
  const local = [], events = [];
  const text = 'Use LCT with high effort instead';
  const request = { text, context: 'review' };
  const proposal = { action: 'start', computer: '', workspace: '', model: '', effort: 'high', chat: '', message: '', localOnly: false };
  let active = 'one', busy = false, output = proposal;
  t.mock.method(globalThis, 'fetch', async (url, options) => {
    assert.equal(options.redirect, 'error');
    switch (new URL(url).pathname) {
      case '/v1/models': return Response.json({ data: active ? [{ id: active }] : [] });
      case '/metrics': return new Response('llamacpp:requests_processing ' + Number(busy));
      case '/v1/chat/completions': {
        const body = JSON.parse(options.body);
        local.push(body);
        return Response.json({ choices: [{ finish_reason: 'stop', message: { content: JSON.stringify(output) } }] });
      }
      default: throw new Error('Unexpected endpoint');
    }
  });
  const gateway = createGateway({
    token: TOKEN, webSocketFactory: mock.socketFactory, lctURL: 'http://127.0.0.1:6868/v1/models',
    voiceLog: event => events.push(event),
    interpret: async (...args) => { calls.push(args); return { action: 'clarify' }; },
  });
  t.after(() => gateway.emit('close'));
  const ask = async () => (await inProcessRequest(gateway, 'interpret', request, TOKEN, 'POST')).json();
  assert.deepEqual(await ask(), { ...proposal, model: 'lct', localOnly: true });
  active = 'two';
  assert.equal((await ask()).action, 'start');
  assert.deepEqual(calls, []);
  assert.deepEqual(local.map(body => body.model), ['one', 'two']);
  assert.equal(local[0].messages.length, 2);
  assert.deepEqual(local[0].messages[1], { role: 'user', content: text });
  assert.equal(local[0].tools, undefined);
  busy = true;
  assert.equal((await ask()).action, 'clarify');
  busy = false;
  active = '';
  assert.equal((await ask()).action, 'clarify');
  assert.equal(local.length, 2);
  active = 'two';
  output = { ...proposal, action: 'approve' };
  assert.equal((await ask()).action, 'clarify');
  output = { ...proposal, message: 'invented' };
  assert.equal((await ask()).action, 'clarify');
  assert.equal(local.length, 4);
  assert.deepEqual(events.map(e => e.result).filter(result => result.startsWith('local')),
    ['local', 'local', 'local_busy', 'local_offline', 'local_invalid', 'local_invalid']);
  assert.equal(events.filter(e => e.result === 'codex').length, 4);
  assert.deepEqual(calls, Array(4).fill([text, 'review']));
  assert.ok(!mock.requests.some(req => ['create_agent_request', 'send_agent_message_request'].includes(req.type)));
});

test('a stalled local model does not block or race the interpreter fallback', async t => {
  let stall = '/v1/models';
  const aborted = [], events = [];
  t.mock.method(globalThis, 'fetch', (url, { signal }) => {
    const path = new URL(url).pathname;
    if (path === stall) return new Promise((_, reject) => {
      signal.addEventListener('abort', () => { aborted.push(path); reject(signal.reason); }, { once: true });
    });
    return Promise.resolve(path === '/metrics' ? new Response('', { status: 200 }) : Response.json({ data: [{ id: 'one' }] }));
  });
  const calls = [];
  const gateway = createGateway({
    token: TOKEN, webSocketFactory: inProcessDaemon().socketFactory, lctURL: 'http://127.0.0.1:6868/v1/models',
    interpret: async text => { calls.push(text); return { action: 'running' }; },
    voiceLog: event => events.push(event),
  });
  t.after(() => gateway.emit('close'));
  const timer = setTimeout(() => {}, 3000);
  t.after(() => clearTimeout(timer));
  for (stall of ['/v1/models', '/v1/chat/completions']) {
    const result = await inProcessRequest(gateway, 'interpret', { text: 'Status' }, TOKEN, 'POST');
    assert.equal(result.json().action, 'running');
    assert.equal(aborted.at(-1), stall);
  }
  assert.deepEqual(calls, ['Status', 'Status']);
  assert.equal(events.filter(e => e.result === 'local_timeout').length, 2);
});

test('voice creates use a stable daemon receipt, direct work and no extra tool grants', async t => {
  const mock = inProcessDaemon();
  const gateway = createGateway({ token: TOKEN, webSocketFactory: mock.socketFactory });
  t.after(() => gateway.emit('close'));
  await new Promise(resolve => setImmediate(resolve));
  const trace = '12345678-ABCD-4321-ABCD-123456789ABC';
  const body = { workspaceId: 'w', cwd: '/tmp/work', provider: 'omp', model: 'example',
    effort: 'high', initialPrompt: 'Check the latest PDF without changing anything.' };
  const create = (id, prompt = body.initialPrompt) => inProcessRequest(gateway, 'agents',
    { ...body, initialPrompt: prompt }, TOKEN, 'POST', undefined, undefined, id);
  const offset = mock.requests.length;
  for (const text of [
    'Start a new chat in the downloads folder and check',
    '  Can you   please open a new task to list my files?',
    'Hey Siri, please ask Paseo to create an agent for me.',
    'I’d like you to start another conversation.',
    'New chat, tell me a joke.',
  ]) assert.equal((await create(trace, text)).status, 422);
  assert.equal((await create('invalid')).status, 400);
  assert.equal(mock.requests.length, offset);

  for (const id of [trace, trace.toLowerCase()]) {
    const response = await create(id);
    assert.equal(response.status, 201);
    assert.equal(response.json().agentId, 'voice');
    assert.equal(response.json().agent.id, 'voice');
  }
  const [first, second] = mock.requests.slice(offset);
  assert.equal(first.type, 'agent.create.request');
  assert.equal(first.idempotencyKey, 'watch-voice:' + trace.toLowerCase());
  assert.notEqual(first.requestId, second.requestId);
  assert.deepEqual({ ...second, requestId: first.requestId }, first);
  assert.equal(first.initialPrompt, body.initialPrompt);
  assert.equal(first.workspaceId, 'w');
  const { systemPrompt, ...config } = first.config;
  assert.match(systemPrompt, /already/i);
  assert.match(systemPrompt, /permission/i);
  assert.deepEqual(config, { cwd: '/tmp/work', provider: 'omp', model: 'example', thinkingOptionId: 'high' });
  await create('22345678-ABCD-4321-ABCD-123456789ABC', 'Explain how to start a new chat.');
  assert.notEqual(mock.requests.at(-1).idempotencyKey, first.idempotencyKey);

  assert.equal((await create(undefined, 'Start a new chat')).status, 201);
  assert.equal(mock.requests.at(-1).type, 'create_agent_request');
  assert.deepEqual(mock.requests.at(-1).config, config);
});

test('voice create rejects partial receipts and never retries as a legacy create', async t => {
  const calls = [];
  const mock = inProcessDaemon((request, send) => {
    if (request?.type !== 'agent.create.request') return false;
    calls.push(request);
    send('agent.create.response', { requestId: request.requestId, error: 'private failure',
      agent: agent('partial', '2026-01-04T00:00:00Z'), creation: { phase: 'failed', outcomeUnknown: true } });
    return true;
  });
  const gateway = createGateway({ token: TOKEN, webSocketFactory: mock.socketFactory });
  t.after(() => gateway.emit('close'));
  await new Promise(resolve => setImmediate(resolve));
  const response = await inProcessRequest(gateway, 'agents', {
    workspaceId: 'w', cwd: '/tmp/work', provider: 'codex', model: 'example', initialPrompt: 'Check my PDF',
  }, TOKEN, 'POST', undefined, undefined, '12345678-ABCD-4321-ABCD-123456789ABC');
  assert.equal(response.status, 422);
  assert.doesNotMatch(response.text(), /private failure/);
  assert.equal(calls.length, 1);
  assert.ok(!mock.requests.some(row => row.type === 'create_agent_request'));
  const snapshot = await inProcessRequest(gateway, 'snapshot', undefined, TOKEN, 'GET');
  assert.ok(!snapshot.json().agents.some(entry => entry.agent.id === 'partial'));
});

test('voice events correlate only authenticated attempts and never contain request data', async t => {
  const events = [];
  const trace = '12345678-ABCD-4321-ABCD-123456789ABC';
  const gateway = createGateway({
    token: TOKEN, webSocketFactory: inProcessDaemon().socketFactory,
    voiceLog: event => events.push(event),
    interpret: async () => { throw new DOMException('private error', 'TimeoutError'); },
  });
  t.after(() => gateway.emit('close'));
  await new Promise(resolve => setImmediate(resolve));
  const request = (path, body, id = trace, auth = TOKEN) =>
    inProcessRequest(gateway, path, body, auth, body ? 'POST' : 'GET', undefined, undefined, id);
  await request('interpret', { text: 'private request' }, trace, 'wrong');
  await request('snapshot');
  await request('agents/private/timeline');
  await request('workspaces', undefined, 'private trace');
  await request('agents', {}, null);
  assert.equal(events.length, 0);
  await request('transcribe', {});
  await request('interpret', { text: 'private request' });
  await request('workspaces?private=query');
  await request('agents', { model: 'private model', workspaceId: 'w', cwd: '/private', provider: 'test', initialPrompt: 'private' });
  await request('agents/private/messages', { messageId: 'private-id', text: 'private text' });
  assert.deepEqual(events.filter(e => e.result === 'start').map(e => e.stage),
    ['transcribe', 'interpret', 'workspaces', 'create', 'send']);
  assert.deepEqual(events.filter(e => e.status).map(e => [e.status, e.result]),
    [[404, 'setup_error'], [503, 'timeout'], [200, 'ok'], [201, 'ok'], [200, 'ok']]);
  assert.ok(events.every(e => e.trace === trace && e.elapsedMs >= 0 && Number.isFinite(Date.parse(e.time))));
  await request('interpret', { text: 'private' }, 'private-header');
  assert.notEqual(events.at(-1).trace, trace);
  assert.doesNotMatch(JSON.stringify(events), /private|local-test-token/);
});

test('voice log stays bounded and owner-only across restarts, even after a burst', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'watch-log-test-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const file = join(dir, 'voice-events.json');
  const record = voiceEventLog(file);
  await Promise.all(Array.from({ length: 250 }, (_, elapsedMs) => record({ elapsedMs })));
  await voiceEventLog(file)({ elapsedMs: 250 });
  const saved = JSON.parse(await readFile(file, 'utf8'));
  assert.equal(saved.length, 160);
  assert.equal(saved[0].elapsedMs, 91);
  assert.equal(saved.at(-1).elapsedMs, 250);
  assert.equal((await stat(file)).mode & 0o777, 0o600);
  await voiceEventLog(join(file, 'cannot-write'))({ elapsedMs: 251 });
});

test('initial voice requests distinguish refusals and blocked controls, preserving local-only review', () => {
  const request = { action: 'clarify', computer: '', workspace: '', chat: '', model: '', effort: '', message: '', localOnly: false };
  for (const context of ['quick', undefined]) {
    for (const [action, text] of [['cancel', 'Never mind'], ['blocked', 'Stop this agent']]) {
      assert.equal(parseVoiceResult(JSON.stringify({ ...request, action }), text, context).action, action);
    }
    const local = parseVoiceResult(JSON.stringify(request), 'Use L.C.T. for this', context);
    assert.equal(local.localOnly, true);
    assert.equal(local.model, 'lct');
  }
  assert.throws(() => parseVoiceResult(JSON.stringify({ ...request, action: 'blocked' }), 'Stop', 'review'));
});

test('only uncertain initial dictation gets a second opinion, without losing its context or destination', async t => {
  const calls = [], events = [];
  const mock = inProcessDaemon();
  const empty = { action: 'clarify', computer: '', workspace: '', chat: '', model: '', effort: '', message: '', localOnly: false };
  let local = empty, secondary = { ...empty, action: 'quick' };
  t.mock.method(globalThis, 'fetch', async url => {
    if (new URL(url).pathname === '/v1/models') return Response.json({ data: [{ id: 'active' }] });
    if (new URL(url).pathname === '/metrics') return new Response('');
    return Response.json({ choices: [{ finish_reason: 'stop', message: { content: JSON.stringify(local) } }] });
  });
  const gateway = createGateway({
    token: TOKEN, webSocketFactory: mock.socketFactory, lctURL: 'http://127.0.0.1:6868/v1/models',
    voiceLog: event => events.push(event),
    interpret: async (...args) => {
      calls.push(args);
      if (!secondary) throw new Error('private failure');
      return secondary;
    },
  });
  t.after(() => gateway.emit('close'));
  const text = 'Check for unsent drafts in my email and list them.';
  const ask = async context => (await inProcessRequest(gateway, 'interpret', { text, context }, TOKEN, 'POST')).json();
  assert.deepEqual(await ask('quick'), secondary);
  secondary = { ...empty, action: 'start', message: text };
  assert.deepEqual(await ask(), secondary);
  assert.deepEqual(calls, [[text, 'quick'], [text, undefined]]);
  assert.deepEqual(await ask('review'), empty);
  for (const action of ['cancel', 'blocked', 'quick', 'running']) {
    local = { ...empty, action };
    assert.deepEqual(await ask('quick'), local);
  }
  assert.equal(calls.length, 2);
  secondary = { ...empty, action: 'quick' };
  local = { ...empty, localOnly: true };
  assert.equal((await ask('quick')).localOnly, true);
  local = { ...empty, computer: 'Mac', model: 'private model' };
  assert.deepEqual(await ask('quick'), local);
  secondary = empty;
  local = empty;
  assert.deepEqual(await ask('quick'), empty);
  secondary = null;
  assert.deepEqual(await ask('quick'), local);
  assert.equal(calls.length, 6);
  local = { ...empty, action: 'start' };
  secondary = { ...empty, action: 'quick' };
  assert.deepEqual(await ask('quick'), secondary);
  assert.deepEqual(calls.at(-1), [text, 'quick']);
  assert.deepEqual(await ask('task'), local);
  assert.equal(calls.length, 7);
  assert.equal(events.filter(e => e.result === 'local_missing_task').length, 1);
  assert.equal(events.filter(e => e.result === 'local_uncertain').length, 6);
  assert.ok(events.some(e => e.result === 'needs_review'));
  assert.doesNotMatch(JSON.stringify(events), /private|unsent/);
  assert.ok(!mock.requests.some(req => ['create_agent_request', 'send_agent_message_request'].includes(req.type)));
});

test('Watch interpretation recovers the original casing but rejects a changed instruction', () => {
  const text = 'Start a new chat in Downloads and check the newest files without changing anything.';
  const result = { action: 'quick', computer: '', chat: '', workspace: '', model: '', effort: '',
    message: 'Check the newest files without changing anything.', localOnly: false };
  const task = parseVoiceResult(JSON.stringify(result), text, 'quick');
  assert.equal(task.message, 'check the newest files without changing anything.');
  assert.ok(text.includes(task.message));
  assert.throws(() => parseVoiceResult(JSON.stringify({ ...result, message: 'Change the newest files.' }), text, 'quick'));
});

test('a paraphrased final task falls back to review without accepting the model text', () => {
  const words = 'Open a new chat on my Mac in Downloads and check the three newest files.';
  const draft = { action: 'quick', computer: 'Mac', chat: '', workspace: 'Downloads', model: '', effort: '',
    message: 'Check the three newest files in Downloads.', localOnly: false };
  assert.deepEqual(finalVoiceResult(JSON.stringify(draft), words, 'quick'), {
    ...draft, action: 'clarify', message: '',
  });
  const local = finalVoiceResult(JSON.stringify({ ...draft, computer: 'PC' }), 'Use my local model to check files.', 'quick');
  assert.equal(local.localOnly, true);
  assert.equal(local.action, 'clarify');
  for (const invalid of [{ action: 'reply' }, { action: 'approve' }, { computer: 'Other' }, { extra: 'unsupported' }]) {
    assert.throws(() => finalVoiceResult(JSON.stringify({ ...draft, ...invalid }), words, 'quick'));
  }
  assert.throws(() => finalVoiceResult(JSON.stringify({ ...draft, action: 'start' }), words, 'review'));
});

const speechFrame = Buffer.from('fff9606001600000d00007', 'hex');
function speechPost(server, path = 'transcribe?quick=1', token = TOKEN) {
  return inProcessRequest(server, path, speechFrame, token, 'POST', undefined, undefined, undefined, 'audio/aac');
}

test('only quick dictation bundles an interpretation, with one trace and no daemon action', async t => {
  const events = [], calls = [];
  const mock = inProcessDaemon();
  const text = 'Check the latest document on my Mac.';
  const intent = { action: 'quick', computer: 'Mac' };
  const server = createGateway({
    token: TOKEN, webSocketFactory: mock.socketFactory, voiceLog: event => events.push(event),
    decodeAudio: audio => audio, transcribe: () => text,
    interpret: async (...args) => { calls.push(args); return intent; },
  });
  t.after(() => server.emit('close'));
  await new Promise(resolve => setImmediate(resolve));
  const offset = mock.requests.length;
  assert.equal((await speechPost(server, 'transcribe?quick=1', 'wrong')).status, 401);
  for (const path of ['transcribe', 'transcribe?quick=0', 'transcribe?quick=1&quick=0', 'transcribe?context=quick']) {
    assert.deepEqual((await speechPost(server, path)).json(), { text });
  }
  assert.deepEqual(calls, []);
  events.length = 0;
  assert.deepEqual((await speechPost(server)).json(), { text, intent });
  assert.deepEqual(calls, [[text, 'quick']]);
  assert.deepEqual(events.filter(e => e.status).map(e => [e.stage, e.result, e.status]), [
    ['transcribe', 'speech', 200], ['interpret', 'codex', 200],
  ]);
  assert.equal(new Set(events.map(e => e.trace)).size, 1);
  assert.doesNotMatch(JSON.stringify(events), /document|Mac|fff96060|local-test-token/);
  assert.deepEqual(mock.requests.slice(offset), []);
});

test('quick mode skips built-in Watch responses and keeps speech when interpretation is unavailable', async t => {
  let text = '', calls = 0;
  const events = [];
  const server = createGateway({
    token: TOKEN, webSocketFactory: inProcessDaemon().socketFactory, voiceLog: event => events.push(event),
    decodeAudio: audio => audio, transcribe: () => text,
    interpret: async () => { calls++; throw new Error('private failure'); },
  });
  t.after(() => server.emit('close'));
  for (text of ['', 'Cancel.', 'No, thank you!', 'Yes, go ahead.', 'What’s running?', 'Which agents need me?',
    'Start a new chat in Downloads.', 'Start a new chat in the Downloads folder and check.',
    'Create a task on my Mac, then summarize.', 'Start a chat in my api-client project.']) {
    assert.deepEqual((await speechPost(server)).json(), { text });
  }
  assert.equal(calls, 0);
  for (text of ['Start a new chat in Downloads and check the latest document.', 'Whats running?', 'Help me start a chat.']) {
    const response = await speechPost(server);
    assert.equal(response.status, 200);
    assert.deepEqual(response.json(), { text, intent: null });
  }
  assert.equal(calls, 3);
  assert.equal(events.at(-1).status, 503);
  assert.doesNotMatch(JSON.stringify(events), /private|document/);
});

test('quick interpretation releases the speech slot and shares the standalone interpreter lock', async t => {
  let count = 0;
  const started = Promise.withResolvers(), pending = Promise.withResolvers();
  const server = createGateway({
    token: TOKEN, webSocketFactory: inProcessDaemon().socketFactory,
    decodeAudio: audio => audio, transcribe: () => 'Count my files.',
    interpret: async () => { count++; started.resolve(); return pending.promise; },
  });
  t.after(() => server.emit('close'));
  const first = speechPost(server);
  assert.equal(await Promise.race([started.promise.then(() => true), first.then(() => false)]), true);
  assert.deepEqual((await speechPost(server)).json(), { text: 'Count my files.', intent: null });
  assert.equal((await inProcessRequest(server, 'interpret', { text: 'Other' }, TOKEN, 'POST')).status, 429);
  assert.equal(count, 1);
  pending.resolve({ action: 'quick' });
  assert.deepEqual((await first).json(), { text: 'Count my files.', intent: { action: 'quick' } });
});

test('disconnect stops quick interpretation but preserves an in-flight create receipt', async t => {
  const events = [];
  let response;
  const disconnect = () => {
    response.destroyed = true;
    response.emit('close');
    response.end();
  };
  const mock = inProcessDaemon(message => {
    if (message?.type === 'agent.create.request') disconnect();
  });
  const server = createGateway({
    token: TOKEN, webSocketFactory: mock.socketFactory, voiceLog: event => events.push(event),
    decodeAudio: audio => audio, transcribe: () => { disconnect(); return 'Count my files.'; },
    interpret: t.mock.fn(),
  });
  server.on('request', (_, res) => { response = res; });
  t.after(() => server.emit('close'));
  await speechPost(server);
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(events.at(-1).result, 'disconnected');
  assert.ok(!events.some(e => e.stage === 'interpret'));
  await inProcessRequest(server, 'agents', {
    model: 'test', workspaceId: 'w', cwd: '/tmp', provider: 'test', initialPrompt: 'Count my files.',
  }, TOKEN, 'POST', undefined, undefined, '12345678-ABCD-4321-ABCD-123456789ABC');
  await new Promise(resolve => setImmediate(resolve));
  assert.deepEqual(events.filter(e => e.stage === 'create').map(e => [e.result, e.status]), [
    ['start', undefined], ['disconnected', undefined], ['ok', 201],
  ]);
});
