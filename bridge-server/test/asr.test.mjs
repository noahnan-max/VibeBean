import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { join } from 'node:path';
import { sha256 } from '../src/auth.mjs';
import { childEnv, validateConfig, writePrivateFile } from '../src/config.mjs';
import { localTranscriber, probeAudio, verifyResult } from '../src/asr.mjs';
import { config, tempDir } from './helpers.mjs';

test('digest-bound Python result fails closed on transcript, input hash or duration drift', () => {
  const audioSha256 = sha256('input');
  const result = { text: 'Frank', transcriptSha256: sha256('Frank'), audioSha256, durationMs: 1800, speechMs: 1000 };
  assert.equal(verifyResult(result, audioSha256, 1800), result);
  for (const invalid of [{ text: 'different' }, { transcriptSha256: '0'.repeat(64) }, { durationMs: 900 },
    { audioSha256: sha256('different') }, { speechMs: -1 }]) {
    assert.throws(() => verifyResult({ ...result, ...invalid }, audioSha256, 1800), /ASR_RESULT_INVALID/);
  }
});

test('real FFmpeg + ffprobe + isolated Python worker filter a synthetic silent Ogg offline', async t => {
  const dir = tempDir(t);
  const audio = execFileSync('/opt/homebrew/bin/ffmpeg', ['-v', 'error', '-nostdin', '-f', 'lavfi',
    '-i', 'anullsrc=r=16000:cl=mono', '-t', '0.95', '-c:a', 'libopus', '-f', 'ogg', 'pipe:1'],
  { env: childEnv() });
  const path = join(dir, 'silence.ogg');
  writePrivateFile(path, audio);
  const durationMs = await probeAudio(path);
  assert.ok(durationMs > 900 && durationMs < 1100);
  const run = localTranscriber(validateConfig({ ...config, pythonPath: '/usr/bin/python3', modelPath: dir }));
  const result = await run({ path, audioSha256: sha256(audio), durationMs });
  assert.equal(result.speechMs, 0);
  assert.equal(result.text, '');
  await assert.rejects(run({ path, audioSha256: sha256('wrong'), durationMs }), /BEAN_AUDIO_CHANGED/);
  const bad = join(dir, 'bad.ogg');
  writePrivateFile(bad, 'OggS-invalid');
  await assert.rejects(probeAudio(bad), /INVALID_OGG/);
});
