import { test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { readdirSync, writeFileSync } from 'node:fs';
import { setImmediate } from 'node:timers/promises';
import { sha256 } from '../src/auth.mjs';
import { MAX_BODY } from '../src/config.mjs';
import { audio, command, config, device, fixture, http, liveConfig, now, path, signed, upload } from './helpers.mjs';

test('100 concurrent uploads admit one file and one transcription; a later conflict is 409', async t => {
  let probes = 0;
  let transcripts = 0;
  const bridge = fixture(t, {
    probe: async () => { probes++; await setImmediate(); return 2345; },
    transcribe: async () => { transcripts++; return { text: '查一下明天的日程', speechMs: 2000 }; },
  });
  const results = await Promise.all(Array.from({ length: 100 }, () => upload(bridge)));
  await bridge.worker.idle();
  assert.equal(results.filter(r => r.status === 202).length, 1);
  assert.equal(results.filter(r => r.status === 200 && r.body.duplicate).length, 99);
  assert.deepEqual(results.find(r => r.status === 202).body, {
    ok: true, commandId: command, duplicate: false, status: 'queued', audioSha256: sha256(audio),
  });
  assert.equal(probes, 1);
  assert.equal(transcripts, 1);
  assert.equal(readdirSync(bridge.store.audioDir).length, 1);
  const duplicate = await upload(bridge);
  assert.equal(duplicate.body.status, 'completed');
  const other = Buffer.from('OggS-different');
  assert.deepEqual(await upload(bridge, command, { body: other }), {
    status: 409, body: { error: 'COMMAND_AUDIO_CONFLICT' },
  });
  const result = await signed(bridge, 'GET', path);
  assert.deepEqual(result.body, { ok: true, status: 'completed', mode: 'command', commandId: command,
    audioSha256: sha256(audio), durationMs: 2345, transcriptPreview: '查一下明天的日程',
    replyPreview: '已在本地完成转写。', riskLevel: 'R1',
    errorCode: null, createdAt: new Date(now).toISOString(), updatedAt: new Date(now).toISOString() });
  assert.deepEqual(await http(bridge, 'GET', '/health'), { status: 200, body: {
    status: 'running', service: 'frank-bean-bridge', adapter: 'dry_run',
    queue: { queued: 0, processing: 0, completed: 1, failed: 0 },
  } });
  assert.deepEqual((await signed(bridge, 'POST', path + '/cancel')).body,
    { ok: true, commandId: command, status: 'completed', cancelled: false });
});

test('same commandId across two devices has separate ownership, including read and cancellation', async t => {
  const other = { deviceId: 'other-phone', deviceSecret: '2'.repeat(64) };
  const bridge = fixture(t, { config: { ...config, devices: [device, other] } });
  await upload(bridge);
  assert.equal((await signed(bridge, 'GET', path, { auth: other })).status, 404);
  assert.deepEqual(await signed(bridge, 'POST', path + '/cancel', { auth: other }), {
    status: 200, body: { ok: true, commandId: command, status: 'cancelled', cancelled: true },
  });
  const otherAudio = Buffer.from('OggS-two');
  const result = await upload(bridge, command, { body: otherAudio, auth: other });
  assert.equal(result.status, 202);
  assert.equal(result.body.status, 'cancelled');
  await bridge.worker.idle();
  assert.equal((await signed(bridge, 'GET', path)).body.status, 'completed');
  assert.equal((await signed(bridge, 'GET', path, { auth: other })).body.audioSha256, sha256(otherAudio));
  assert.equal(bridge.store.counts().completed, 1);
});

test('cancel during ffprobe wins admission, discards staged audio and never wakes the worker', async t => {
  const probing = Promise.withResolvers();
  const resume = Promise.withResolvers();
  const bridge = fixture(t, { probe: async () => { probing.resolve(); return resume.promise; } });
  await bridge.worker.idle();
  const wake = t.mock.method(bridge.worker, 'wake');
  const pending = upload(bridge);
  await probing.promise;
  assert.equal(readdirSync(bridge.store.audioDir).length, 1);
  const cancelled = await signed(bridge, 'POST', path + '/cancel');
  resume.resolve(2500);
  assert.deepEqual(cancelled, { status: 200, body: { ok: true, commandId: command, status: 'cancelled', cancelled: true } });
  const receipt = { ok: true, commandId: command, status: 'cancelled', duplicate: false, audioSha256: sha256(audio) };
  assert.deepEqual(await pending, { status: 202, body: receipt });
  assert.deepEqual(await upload(bridge), { status: 200, body: { ...receipt, duplicate: true } });
  assert.equal((await upload(bridge, command, { body: Buffer.from('OggS-other') })).status, 409);
  assert.deepEqual(await signed(bridge, 'POST', path + '/cancel'), cancelled);
  const row = (await signed(bridge, 'GET', path)).body;
  assert.equal(row.status, 'cancelled');
  assert.equal(row.audioSha256, receipt.audioSha256);
  assert.equal(bridge.store.get({ ...device, commandId: command }).audioName, null);
  assert.equal(bridge.store.db.prepare('SELECT count(*) n FROM staged_audio').get().n, 0);
  assert.deepEqual(readdirSync(bridge.store.audioDir), []);
  assert.equal(wake.mock.callCount(), 0);
});

test('audio size cap covers fixed and chunked bodies, including the exact 10 MiB boundary', async t => {
  const bridge = fixture(t);
  const url = path + '/audio';
  assert.equal((await http(bridge, 'PUT', url, { headers: { 'content-length': MAX_BODY + 1 } })).status, 413);
  const bytes = Buffer.alloc(MAX_BODY);
  audio.copy(bytes);
  assert.equal((await http(bridge, 'PUT', url, { chunks: [bytes, Buffer.from('x')] })).status, 413);
  assert.equal((await upload(bridge, command, { body: bytes })).status, 202);
});

test('reject bad Ogg, malformed header fields, invalid paths and invalid probe duration before admission', async t => {
  let probes = 0;
  const bridge = fixture(t, { probe: async () => { probes++; return NaN; } });
  assert.equal((await upload(bridge, 'not-an-id')).status, 404);
  assert.equal((await upload(bridge, command, { body: Buffer.from('no OggS') })).status, 422);
  assert.equal((await upload(bridge, command, { headers: { 'content-type': 'video/ogg' } })).status, 415);
  for (const [key, value] of [['mode', 'other'], ['duration-ms', '1.1'], ['recording-id', '0'],
    ['serial-hash', 'abc'], ['recorded-at', '2026-02-30T00:00:00Z'],
    ['recorded-at', new Date(now + 300001).toISOString()], ['recorded-at', 'yesterday']]) {
    assert.equal((await upload(bridge, command, { headers: { ['x-bean-' + key]: value } })).status, 400);
  }
  assert.equal(probes, 0);
  assert.equal((await upload(bridge)).status, 422);
  assert.equal(probes, 1);
  assert.deepEqual(readdirSync(bridge.store.audioDir), []);
});

test('old audio stays expired_manual_review even on fresh retries; age is rechecked after ASR', async t => {
  let time = now;
  let calls = 0;
  const bridge = fixture(t, { now: () => time, transcribe: async () => {
    calls++;
    time++;
    return { text: '同意', speechMs: 1000 };
  } });
  const headers = { 'x-bean-recorded-at': new Date(now - 7200001).toISOString() };
  const accepted = await upload(bridge, command, { headers });
  assert.equal(accepted.status, 202);
  assert.equal(accepted.body.status, 'expired_manual_review');
  assert.equal((await upload(bridge)).body.status, 'expired_manual_review');
  assert.equal(calls, 0);
  const id = randomUUID();
  const exact = await upload(bridge, id, { headers: { 'x-bean-recorded-at': new Date(now - 7200000).toISOString() } });
  assert.equal(exact.body.status, 'queued');
  await bridge.worker.idle();
  assert.equal(calls, 1);
  assert.equal((await signed(bridge, 'GET', '/v1/commands/' + id)).body.status, 'expired_manual_review');
});

test('a large duration mismatch fails ingestion and leaves the same command ID available to retry', async t => {
  const bridge = fixture(t);
  const incomplete = await upload(bridge, command, { headers: { 'x-bean-duration-ms': '30000' } });
  assert.deepEqual(incomplete, { status: 422, body: { error: 'AUDIO_DURATION_MISMATCH' } });
  assert.deepEqual(readdirSync(bridge.store.audioDir), []);
  assert.equal((await upload(bridge)).status, 202);
});

test('note archived privately, empty or too-short utterances ignored; no Frank or Lark calls', async t => {
  let external = 0;
  const uncalled = () => { external++; throw new Error('unexpected'); };
  const outputs = [{ text: '转账', speechMs: 1300 }, { text: '', speechMs: 500 },
    { text: '同意', speechMs: 200 }, { text: '…', speechMs: 1000 }];
  const bridge = fixture(t, {
    config: liveConfig,
    voice: { transportSecret: 'x'.repeat(64), fetchImpl: uncalled }, runLark: uncalled,
    transcribe: async () => outputs.shift(),
  });
  await upload(bridge, command, { headers: { 'x-bean-mode': 'note' } });
  await bridge.worker.idle();
  const note = bridge.store.get({ ...device, commandId: command });
  assert.equal(note.note, '转账');
  assert.equal(note.status, 'completed');
  assert.equal(note.mode, 'note');
  assert.equal(note.riskLevel, null);
  for (let i = 0; i < 3; i++) {
    const id = randomUUID();
    await upload(bridge, id);
    await bridge.worker.idle();
    assert.equal((await signed(bridge, 'GET', '/v1/commands/' + id)).body.status, 'ignored_silence');
  }
  assert.equal(external, 0);
});

test('cancel pending and in-flight transcription, preserving cancellation after delayed completion', async t => {
  const wait = Promise.withResolvers();
  const bridge = fixture(t, { transcribe: async () => wait.promise });
  await upload(bridge);
  const id = randomUUID();
  await upload(bridge, id);
  assert.deepEqual(bridge.store.counts(), { queued: 1, processing: 1, completed: 0, failed: 0 });
  for (const cmd of [id, command]) {
    const response = await signed(bridge, 'POST', '/v1/commands/' + cmd + '/cancel');
    assert.deepEqual(response.body, { ok: true, commandId: cmd, status: 'cancelled', cancelled: true });
  }
  wait.resolve({ text: '同意', speechMs: 1000 });
  await bridge.worker.idle();
  assert.equal((await signed(bridge, 'GET', path)).body.status, 'cancelled');
});

test('file change during transcription is rejected and internal errors remain private', async t => {
  const bridge = fixture(t, { transcribe: async ({ path }) => {
    writeFileSync(path, 'OggS-changed');
    return { text: 'secret text', speechMs: 500 };
  } });
  await upload(bridge);
  await bridge.worker.idle();
  const result = await signed(bridge, 'GET', path);
  assert.equal(result.body.status, 'failed');
  assert.equal(result.body.errorCode, 'AUDIO_CHANGED');
  assert.equal(result.body.transcriptPreview, '');
});

test('the production listener always requests 127.0.0.1:3196', async t => {
  const bridge = fixture(t);
  const calls = [];
  t.mock.method(bridge.server, 'listen', (port, host, cb) => {
    calls.push({ host, port });
    cb();
  });
  await bridge.listen();
  assert.deepEqual(calls, [{ host: '127.0.0.1', port: 3196 }]);
});

test('expiry uses the configured command TTL, separate from the signature window', async t => {
  const bridge = fixture(t, { config: { ...config, maxCommandAgeSeconds: 30 } });
  const response = await upload(bridge, command, {
    headers: { 'x-bean-recorded-at': new Date(now - 30001).toISOString() },
  });
  assert.equal(response.status, 202);
  assert.equal(response.body.status, 'expired_manual_review');
});
