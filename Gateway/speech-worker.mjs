import { createRequire } from 'node:module';
import { join } from 'node:path';

// Keep the native model isolated from the HTTPS gateway and create a fresh
// decoding stream for each recording. No credentials are needed here.
const [, , addon, model] = process.argv;
const sherpa = createRequire(import.meta.url)(addon);
const recognizer = sherpa.createOfflineRecognizer({
  featConfig: { sampleRate: 16000, featureDim: 80 },
  modelConfig: {
    transducer: {
      encoder: join(model, 'encoder.int8.onnx'),
      decoder: join(model, 'decoder.int8.onnx'),
      joiner: join(model, 'joiner.int8.onnx'),
    },
    modelType: 'nemo_transducer', tokens: join(model, 'tokens.txt'), numThreads: 3, provider: 'cpu',
  },
  decodingMethod: 'greedy_search',
});

process.on('message', pcm => {
  const samples = new Float32Array(pcm.length / 2);
  for (let i = 0; i < samples.length; i++) samples[i] = pcm.readInt16LE(i * 2) / 32768;
  const stream = sherpa.createOfflineStream(recognizer);
  sherpa.acceptWaveformOffline(stream, { samples, sampleRate: 16000 });
  sherpa.decodeOfflineStream(recognizer, stream);
  process.send(JSON.parse(sherpa.getOfflineStreamResultAsJson(stream)).text.trim());
});
