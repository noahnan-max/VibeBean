import { execFile } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';
import { sha256 } from './auth.mjs';
import { BridgeError, childEnv } from './config.mjs';

const exec = promisify(execFile);
const script = fileURLToPath(new URL('../python/transcribe_bean.py', import.meta.url));

export async function probeAudio(path) {
  try {
    const { stdout } = await exec('/opt/homebrew/bin/ffprobe', [
      '-v', 'error', '-protocol_whitelist', 'file', '-f', 'ogg', '-select_streams', 'a:0',
      '-show_entries', 'stream=codec_type:format=duration', '-of', 'json', path,
    ], { timeout: 12_000, env: childEnv(), maxBuffer: 65536 });
    const { streams, format } = JSON.parse(stdout);
    const ms = Math.round(Number(format.duration) * 1000);
    if (streams[0]?.codec_type === 'audio' && Number.isSafeInteger(ms) && ms > 0) return ms;
  } catch (error) {
    if (error.code === 'ENOENT') throw new BridgeError('FFPROBE_UNAVAILABLE', 503);
  }
  throw new BridgeError('INVALID_OGG', 422);
}

export function verifyResult(result, audioSha256, durationMs) {
  if (typeof result?.text !== 'string' || result.text.length > 100_000 ||
      result.audioSha256 !== audioSha256 || result.transcriptSha256 !== sha256(result.text) ||
      result.durationMs !== durationMs || !Number.isSafeInteger(result.speechMs) || result.speechMs < 0)
    throw new BridgeError('ASR_RESULT_INVALID');
  return result;
}

export function localTranscriber(config) {
  return async ({ path, audioSha256, durationMs, signal }) => {
    const input = JSON.stringify({
      path, sha256: audioSha256, modelPath: config.modelPath, initial_prompt: config.initialPrompt,
    });
    const job = exec(config.pythonPath, ['-I', '-B', script], {
      timeout: 600_000, maxBuffer: 1024 * 1024, signal, env: childEnv(),
    });
    job.child.stdin.on('error', () => {}); // A failed spawn is handled by the promise.
    job.child.stdin.end(input);
    let output;
    try {
      output = JSON.parse((await job).stdout);
    } catch (error) {
      let code;
      try { code = JSON.parse(error.stdout).error; } catch { /* fail closed */ }
      if (['BEAN_AUDIO_CHANGED', 'BEAN_LOCAL_MODEL_UNAVAILABLE', 'BEAN_INVALID_DURATION',
        'BEAN_AUDIO_FILE_REJECTED', 'BEAN_TRANSCRIPT_LIMIT'].includes(code)) throw new BridgeError(code);
      throw new BridgeError('ASR_FAILED');
    }
    return verifyResult(output, audioSha256, durationMs);
  };
}

export function usableText(result) {
  if (typeof result?.text !== 'string' || result.text.length > 100_000 ||
      !Number.isSafeInteger(result.speechMs) || result.speechMs < 0) throw new BridgeError('ASR_RESULT_INVALID');
  const text = result.text.trim();
  return result.speechMs >= 300 && /[\p{L}\p{N}]/u.test(text) ? text : '';
}
