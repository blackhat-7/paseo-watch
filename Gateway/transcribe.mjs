import { execFile, fork } from 'node:child_process';
import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import { homedir, tmpdir } from 'node:os';
import { join } from 'node:path';
import { promisify } from 'node:util';

const run = promisify(execFile);
const model = join(homedir(), '.paseo/models/local-speech/sherpa-onnx-nemo-parakeet-tdt-0.6b-v2-int8');

// AVAudioRecorder may include metadata between the format and audio chunks.
export function watchPCM(wav) {
  if (wav.toString('latin1', 0, 4) !== 'RIFF' || wav.toString('latin1', 8, 12) !== 'WAVE' ||
      wav.readUInt32LE(4) !== wav.length - 8) return false;
  let pcm = false;
  for (let offset = 12; offset + 8 <= wav.length;) {
    const type = wav.toString('latin1', offset, offset + 4);
    const size = wav.readUInt32LE(offset + 4);
    offset += 8;
    if (offset + size > wav.length) return false;
    if (type === 'fmt ') {
      if (pcm || size < 16 || wav.readUInt16LE(offset) !== 1 || wav.readUInt16LE(offset + 2) !== 1 ||
          wav.readUInt32LE(offset + 4) !== 16000 || wav.readUInt16LE(offset + 14) !== 16) return false;
      pcm = true;
    }
    if (type === 'data') return pcm && size > 0 && size % 2 === 0 && size <= 46 * 32000 &&
      wav.subarray(offset, offset + size);
    offset += size + size % 2;
  }
  return false;
}

async function transcribeVoice(executable, wav, timeout) {
  const dir = await mkdtemp(join(tmpdir(), 'paseo-speech-'));
  try {
    const path = join(dir, 'input.wav');
    await writeFile(path, wav, { mode: 0o600 });
    const { stdout, stderr } = await run(executable, [
      ...['encoder', 'decoder', 'joiner'].map(name => '--' + name + '=' + join(model, name + '.int8.onnx')),
      '--tokens=' + join(model, 'tokens.txt'), '--model-type=nemo_transducer', '--num-threads=3', path,
    ], { env: {}, timeout, killSignal: 'SIGKILL' });
    const line = (stdout + '\n' + stderr).split('\n').find(row => row.startsWith('{'));
    return JSON.parse(line).text.trim();
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
}

// Each 16 kHz mono AAC-LC ADTS frame carries 1024 samples. Allow encoder
// priming and padding, then enforce the actual 46 second limit on PCM.
export function isWatchAAC(bytes) {
  let frames = 0;
  for (let i = 0; i < bytes.length;) {
    if (i + 7 > bytes.length || bytes[i] !== 0xff || (bytes[i + 1] & 0xf6) !== 0xf0 ||
        (bytes[i + 2] & 0xfd) !== 0x60 || bytes[i + 3] >> 6 !== 1 || (bytes[i + 6] & 3)) return false;
    const size = ((bytes[i + 3] & 3) << 11) | (bytes[i + 4] << 3) | (bytes[i + 5] >> 5);
    if (size <= 7 || i + size > bytes.length || ++frames > Math.ceil(46 * 16000 / 1024) + 3) return false;
    i += size;
  }
  return frames > 0;
}

export async function decodeAAC(ffmpeg, bytes) {
  const job = run(ffmpeg, [
    '-v', 'error', '-xerror', '-nostdin', '-protocol_whitelist', 'pipe', '-f', 'aac', '-codec_whitelist', 'aac',
    '-i', 'pipe:0', '-ar', '16000', '-ac', '1', '-t', '46', '-bitexact', '-f', 'wav', 'pipe:1',
  ], { env: {}, timeout: 3000, killSignal: 'SIGKILL', encoding: 'buffer', maxBuffer: 46 * 32000 + 44 });
  job.child.stdin.on('error', () => {}).end(bytes);
  const { stdout: wav } = await job;
  // A non-seekable WAV writer leaves both chunk lengths unknown.
  if (wav.length <= 44 || wav.toString('ascii', 36, 40) !== 'data') throw new Error('Invalid audio');
  wav.writeUInt32LE(wav.length - 8, 4);
  wav.writeUInt32LE(wav.length - 44, 40);
  return wav;
}

export function createTranscriber(executable, addon) {
  let worker, idle, pending;
  function close() {
    clearTimeout(idle);
    worker?.kill('SIGKILL');
    worker = undefined;
    pending?.reject(new Error('Speech worker stopped'));
  }
  function prepare() {
    if (!addon) return;
    if (!worker) {
      const child = fork(new URL('./speech-worker.mjs', import.meta.url), [addon, model], {
        env: {}, execArgv: [], serialization: 'advanced', stdio: ['ignore', 'ignore', 'ignore', 'ipc'],
      });
      worker = child;
      const stopped = () => { if (worker === child) close(); };
      child.once('error', stopped);
      child.once('exit', stopped);
      child.on('message', text => { if (worker === child) pending?.resolve(text); });
    }
    clearTimeout(idle);
    idle = setTimeout(close, 5 * 60 * 1000).unref();
  }

  // The gateway admits only one recording at a time.
  async function transcribe(wav, mark) {
    // The native worker and CLI share the Watch's request budget.
    const deadline = performance.now() + 15000;
    if (addon) {
      const timeout = setTimeout(close, 10000);
      try {
        prepare();
        return await new Promise((resolve, reject) => {
          pending = { resolve, reject };
          worker.send(watchPCM(wav), error => { if (error) reject(error); });
        });
      } catch {
        close();
        mark?.('cli_fallback');
      } finally {
        clearTimeout(timeout);
        pending = undefined;
      }
    }
    return transcribeVoice(executable, wav, Math.max(1, Math.floor(deadline - performance.now())));
  }
  return Object.assign(transcribe, { prepare, close });
}
