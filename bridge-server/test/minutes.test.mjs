import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import fs, { existsSync, lstatSync, readdirSync, symlinkSync, unlinkSync } from 'node:fs';
import { syncBuiltinESMExports } from 'node:module';
import { join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { sha256, signRequestV2 } from '../src/auth.mjs';
import { childEnv, MAX_BODY, MAX_JSON, MAX_MINUTES_CHUNK, validateConfig, writePrivateFile } from '../src/config.mjs';
import { buildMinutesCard, cardEnvelopeBytes } from '../src/feishu-card.mjs';
import { runLark as runCli } from '../src/feishu-delivery.mjs';
import { checkSegment, computeSegmentPlan, splitOggLossless, verifyAssembledOgg } from '../src/minutes-media.mjs';
import { MinutesStore } from '../src/minutes-store.mjs';
import { createBridge } from '../src/server.mjs';
import { deliveryBinding } from '../src/store.mjs';
import { config, device, fixture, http, liveConfig, now, ownerDM, tempDir, upload, v2 } from './helpers.mjs';

const base = '/v2/minutes/uploads';
const path = id => base + '/' + id;
const cancel = (app, id) => v2(app, 'POST', '/v2/minutes/recordings/' + id + '/cancel', {});
const complete = (app, id, auth) => v2(app, 'POST', path(id) + '/complete', {}, auth);
const get = (app, id, auth) => v2(app, 'GET', path(id), undefined, auth);
const capabilities = (app, auth) => v2(app, 'GET', '/v2/capabilities', undefined, auth);
const available = () => 64 * 1024 ** 3;
const proxy = { 'x-forwarded-for': '192.0.2.1', 'x-forwarded-proto': 'https', 'x-real-ip': '192.0.2.1', via: 'proxy' };
const other = { deviceId: 'second-phone', deviceSecret: 'a'.repeat(64) };
const data = Buffer.from('OggSabcdefghijklmn');
const DAY = 86_400_000;

function meta(bytes = data, extra = {}) {
  return { recordingId: randomUUID(), destination: 'feishu_minutes', recorderRef: '1'.repeat(32),
    sourceFileId: 123, recordedAt: Date.parse('2026-12-14T01:00:00Z'), durationMs: 12_000, totalBytes: bytes.length,
    chunkSize: bytes.length, audioSha256: sha256(bytes), marksMs: [1200, 3400], ...extra };
}

function binary(app, url, body, { auth = device, nonce = randomUUID(), hash = sha256(body), headers = {},
  method = 'PUT' } = {}) {
  const fields = { method, path: url, deviceId: auth.deviceId, nonce, timestamp: String(now), bodySha256: hash };
  return http(app, method, url, { body, headers: {
    ...(headers['transfer-encoding'] ? {} : { 'content-length': body.length }),
    'content-type': 'application/octet-stream', 'x-bean-sig-version': 'v2', 'x-bean-device-id': fields.deviceId,
    'x-bean-nonce': nonce, 'x-bean-timestamp': fields.timestamp, 'x-bean-body-sha256': hash,
    'x-bean-signature': signRequestV2(auth.deviceSecret, fields), ...headers,
  } });
}

const put = (app, id, index, body, options) => binary(app, path(id) + '/chunks/' + index, body, options);
const open = (t, options = {}) => fixture(t, { freeDiskBytes: available, ...options });

async function stage(app, bytes, extra = {}) {
  const begin = await v2(app, 'POST', base, meta(bytes, extra));
  assert.equal(begin.status, 201);
  const id = begin.body.recordingId;
  assert.equal((await put(app, id, 0, bytes)).status, 200);
  return id;
}

async function submit(app, bytes, extra) {
  const id = await stage(app, bytes, extra);
  assert.deepEqual(await complete(app, id), { status: 202, body: { ok: true, recordingId: id, status: 'verifying' } });
  return id;
}

test('minutes defaults preserve existing limits and reject unsafe flags, quotas and segment sizes', () => {
  const cfg = validateConfig(config);
  assert.deepEqual([MAX_BODY, MAX_JSON, MAX_MINUTES_CHUNK], [10 * 1024 ** 2, 256 * 1024, 2 * 1024 ** 2]);
  assert.deepEqual([cfg.minutesUploadEnabled, cfg.minutesDeliveryEnabled, cfg.minutesMaxWorkBytes,
    cfg.minutesMinFreeBytes, cfg.minutesSegmentMaxSec], [true, true, 8 * 1024 ** 3, 15 * 1024 ** 3, 19_800]);
  for (const key of ['minutesUploadEnabled', 'minutesDeliveryEnabled'])
    assert.throws(() => validateConfig({ ...config, [key]: 'false' }), /INVALID_CONFIG/);
  for (const key of ['minutesMaxWorkBytes', 'minutesMinFreeBytes', 'minutesSegmentMaxSec'])
    for (const value of [0, -1, 2.5, '5', 2 ** 53, null])
      assert.throws(() => validateConfig({ ...config, [key]: value }), /INVALID_CONFIG/);
  assert.equal(validateConfig({ ...config, minutesSegmentMaxSec: 21_540 }).minutesSegmentMaxSec, 21_540);
  for (const minutesSegmentMaxSec of [21_541, 21_600, 21_601])
    assert.throws(() => validateConfig({ ...config, minutesSegmentMaxSec }), /INVALID_CONFIG/);
});

test('private STRICT WAL ledger is independent, accepts unbounded duration and validates metadata before admission', async t => {
  const dir = tempDir(t);
  const app = open(t, { dir });
  const { db } = app.minutesStore;
  assert.equal(lstatSync(join(dir, 'minutes.sqlite')).mode & 0o777, 0o600);
  assert.equal(lstatSync(join(dir, 'minutes')).mode & 0o777, 0o700);
  for (const [key, value] of Object.entries({ journal_mode: 'wal', synchronous: 2, foreign_keys: 1, busy_timeout: 5000 }))
    assert.equal(Object.values(db.prepare('PRAGMA ' + key).get())[0], value);
  const tables = "SELECT name,strict FROM pragma_table_list WHERE name LIKE 'minutes_%'";
  assert.equal(app.store.db.prepare(tables).all().length, 0);
  assert.equal(db.prepare(tables).all().length, 4);
  assert.ok(db.prepare(tables).all().every(r => r.strict === 1));
  const spec = meta(data, { durationMs: 48 * 3600_000, chunkSize: 1 });
  for (const bad of [{ destination: 'frank' }, { recordingId: '../traversal.ogg' }, { recorderRef: 'Z'.repeat(32) },
    { sourceFileId: 0 }, { recordedAt: 'yesterday' }, { durationMs: 0 }, { totalBytes: 2 ** 53 },
    { chunkSize: MAX_MINUTES_CHUNK + 1 }, { chunkSize: 0 }, { chunkCount: 1 }, { audioSha256: 'x'.repeat(64) },
    { marksMs: [-1] }, { marksMs: [spec.durationMs + 1] }, { marksMs: Array(2001).fill(0) }])
    assert.equal((await v2(app, 'POST', base, { ...spec, ...bad })).status, 400);
  assert.equal((await v2(app, 'POST', base, spec)).status, 201);
  const row = app.minutesStore.get(spec.recordingId);
  assert.equal(row.ownerScope, deliveryBinding(validateConfig(config)));
  assert.equal(row.durationMs, 48 * 3600_000);
  assert.deepEqual(JSON.parse(row.marksJson), spec.marksMs);
  assert.equal(row.chunkCount, data.length);
});

test('out-of-order upload, exact final length, hash conflicts, gaps, duplicate complete and cross-phone resume', async t => {
  const app = open(t, { config: { ...config, devices: [device, other] } });
  const spec = meta(data, { chunkSize: 4 });
  const id = spec.recordingId;
  const start = await v2(app, 'POST', base, spec);
  assert.deepEqual(start, { status: 201, body: { ok: true, recordingId: id, status: 'uploading', chunkSize: 4,
    chunkCount: 5, uploadedChunks: 0, missingRanges: [[0, 4]] } });
  const chunk = i => data.subarray(i * 4, i * 4 + 4);
  assert.equal((await put(app, id, 4, chunk(1))).status, 400);
  assert.equal((await put(app, id, 5, chunk(1))).status, 400);
  assert.equal((await put(app, id, 0, chunk(4))).status, 400);
  for (const i of [4, 1]) assert.equal((await put(app, id, i, chunk(i))).status, 200);
  assert.equal((await put(app, id, 1, chunk(1))).body.duplicate, true);
  assert.deepEqual(await put(app, id, 1, chunk(2)), { status: 409, body: { error: 'CHUNK_CONFLICT' } });
  assert.deepEqual(await complete(app, id), { status: 409, body: { ok: false, error: 'INCOMPLETE_UPLOAD',
    missingRanges: [[0, 0], [2, 3]] } });
  const dup = await v2(app, 'POST', base, meta(), other);
  assert.equal(dup.status, 200);
  assert.equal(dup.body.recordingId, id);
  assert.equal(dup.body.chunkSize, 4);
  assert.equal(dup.body.uploadedChunks, 2);
  for (const bad of [{ audioSha256: sha256('other') }, { totalBytes: 11 }, { durationMs: 5000 }])
    assert.deepEqual(await v2(app, 'POST', base, meta(data, bad), other),
      { status: 409, body: { error: 'RECORDING_CONFLICT' } });
  assert.equal((await v2(app, 'POST', base, { ...spec, sourceFileId: 999 })).status, 409);
  for (const i of [3, 0, 2]) assert.equal((await put(app, id, i, chunk(i), { auth: other })).status, 200);
  const file = app.minutesStore.audioPath(app.minutesStore.get(id));
  assert.equal(lstatSync(file).mode & 0o777, 0o600);
  assert.deepEqual(fs.readFileSync(file), data);
  assert.deepEqual((await get(app, id, other)).body.missingRanges, []);
  assert.equal((await complete(app, id, other)).status, 202);
  assert.equal((await complete(app, id)).status, 202);
  assert.equal((await put(app, id, 0, chunk(0))).status, 409);
  await app.minutesWorker.idle();
  assert.equal((await get(app, id)).body.errorCode, 'INVALID_OGG_OPUS');
});

test('admission checks actual usage, reservations and injected disk space, without blocking existing sessions', async t => {
  let free = 9;
  const app = open(t, { config: { ...config, minutesMinFreeBytes: 10, minutesMaxWorkBytes: data.length + 1 },
    freeDiskBytes: () => free });
  const spec = meta();
  const quota = { status: 507, body: { error: 'STORAGE_QUOTA_EXCEEDED' } };
  assert.deepEqual(await v2(app, 'POST', base, spec), quota);
  free = 10;
  assert.deepEqual(await v2(app, 'POST', base, spec), quota);
  free += data.length;
  const existing = join(app.minutesStore.dir, 'existing');
  writePrivateFile(existing, 'xx');
  assert.deepEqual(await v2(app, 'POST', base, spec), quota);
  unlinkSync(existing);
  assert.equal((await v2(app, 'POST', base, spec)).status, 201);
  assert.deepEqual(await v2(app, 'POST', base, meta(data, { sourceFileId: 2 })), quota);
  free = 0;
  assert.equal((await v2(app, 'POST', base, spec)).status, 200);
});

test('only the signed binary PUT admits 2 MiB, preserves proxy headers and rejects Origin, replay and hash drift', async t => {
  const dir = tempDir(t);
  let app = open(t, { dir });
  const bytes = Buffer.alloc(MAX_MINUTES_CHUNK);
  const spec = meta(bytes);
  const id = spec.recordingId;
  const url = path(id) + '/chunks/0';
  assert.equal((await v2(app, 'POST', base, spec)).status, 201);
  for (const [method, target] of [['POST', base], ['POST', url], ['PUT', url + '/extra'], ['PUT', path(id) + '/chunks/-1'],
    ['POST', path(id) + '/complete'], ['POST', '/v2/sync'], ['POST', '/v2/dispatch'], ['GET', path(id)]])
    assert.equal((await binary(app, target, bytes.subarray(0, MAX_JSON + 1), { method })).status, 413);
  assert.equal((await binary(app, url, Buffer.alloc(MAX_MINUTES_CHUNK + 1))).status, 413);
  assert.equal((await binary(app, url, bytes, { headers: { 'content-type': 'application/json' } })).status, 415);
  assert.equal((await binary(app, url, data, { headers: { origin: 'null' } })).status, 403);
  assert.equal((await binary(app, url, data, { headers: { trailer: 'Origin', 'transfer-encoding': 'chunked' } })).status, 403);
  assert.equal((await binary(app, url, bytes, { hash: sha256(data) })).status, 401);
  assert.equal((await binary(app, '/v2/capabilities', Buffer.alloc(0), { method: 'GET', headers: proxy })).status, 200);
  const nonce = randomUUID();
  assert.equal((await binary(app, url, bytes, { nonce, headers: proxy })).status, 200);
  await app.close();
  app = open(t, { dir });
  assert.deepEqual(await binary(app, url, bytes, { nonce }), { status: 409, body: { error: 'NONCE_REPLAY' } });
  assert.equal((await get(app, id)).body.uploadedChunks, 1);
});

test('scopes apply to every minutes endpoint, including paired phones and revocation', async t => {
  const reader = { ...device, scopes: ['read_work'] };
  const writer = { ...other, scopes: ['dispatch_voice'] };
  const app = open(t, { config: { ...config, devices: [reader, writer] } });
  assert.equal((await capabilities(app)).body.features.feishuMinutes, false);
  const spec = meta();
  const id = spec.recordingId;
  assert.equal((await v2(app, 'POST', base, spec)).status, 403);
  assert.equal((await v2(app, 'POST', base, spec, writer)).status, 201);
  assert.equal((await get(app, id, writer)).status, 403);
  assert.equal((await get(app, id)).status, 200);
  assert.equal((await put(app, id, 0, data)).status, 403);
  assert.equal((await complete(app, id)).status, 403);
  assert.equal((await cancel(app, id)).status, 403);
  const paired = app.store.exchangePairingTicket(app.store.issuePairingTicket().ticket);
  assert.equal((await capabilities(app, paired)).body.features.feishuMinutes, true);
  assert.equal((await put(app, id, 0, data, { auth: paired })).status, 200);
  app.store.db.prepare('UPDATE device_grants SET revokedAt=? WHERE deviceId=?').run(now, paired.deviceId);
  assert.equal((await complete(app, id, paired)).status, 401);
  assert.equal((await get(app, id, paired)).status, 401);
  assert.equal((await put(app, id, 0, data, { auth: paired })).status, 401);
});

test('disabled minutes feature is advertised as off and all minutes routes return 503', async t => {
  const dir = tempDir(t);
  const app = open(t, { dir, config: { ...config, minutesUploadEnabled: false } });
  assert.equal(existsSync(join(dir, 'minutes.sqlite')), false);
  assert.equal(existsSync(join(dir, 'minutes')), false);
  const id = randomUUID();
  assert.equal((await capabilities(app)).body.features.feishuMinutes, false);
  for (const response of await Promise.all([v2(app, 'POST', base, meta()), get(app, id), complete(app, id),
    cancel(app, id), put(app, id, 0, data), v2(app, 'GET', '/v2/minutes/other')]))
    assert.deepEqual(response, { status: 503, body: { error: 'MINUTES_DISABLED' } });
});

function synthesize(duration = 12, frame = 20, options = []) {
  return execFileSync('/opt/homebrew/bin/ffmpeg', ['-v', 'error', '-nostdin', '-f', 'lavfi',
    '-i', 'sine=sample_rate=48000:frequency=440:duration=' + duration, '-c:a', 'libopus',
    '-frame_duration', String(frame), ...options, '-f', 'ogg', 'pipe:1'], { env: childEnv() });
}

function decodedSamples(file) {
  const pcm = execFileSync('/opt/homebrew/bin/ffmpeg', ['-v', 'error', '-xerror', '-nostdin',
    '-i', file, '-ar', '48000', '-ac', '1', '-f', 's16le', 'pipe:1'], { env: childEnv(), maxBuffer: 4 * 1024 ** 2 });
  return pcm.length / 2;
}

// Compare the ordered hashes of compressed packets, including the final codec flush packet.
function packets(file) {
  const json = execFileSync('/opt/homebrew/bin/ffprobe', ['-v', 'error', '-protocol_whitelist', 'file', '-f', 'ogg',
    '-select_streams', 'a:0', '-show_packets', '-show_data_hash', 'sha256', '-show_entries',
    'packet=data_hash:stream=codec_name:format=duration', '-of', 'json', file], { env: childEnv() });
  const result = JSON.parse(json);
  assert.equal(result.streams[0].codec_name, 'opus');
  assert.ok(result.packets.length && result.packets.every(p => /^SHA256:/.test(p.data_hash)));
  return result.packets.map(p => p.data_hash);
}

test('balanced plans for 6/8/12/24/48 hours, including the exact 5.5 hour boundary', () => {
  for (const [hours, partCount, partSec] of [[5.5, 1, 19800], [6, 2, 10800], [8, 2, 14400],
    [12, 3, 14400], [24, 5, 17280], [48, 9, 19200]])
    assert.deepEqual(computeSegmentPlan(hours * 3600), { partCount, partSec });
  assert.deepEqual(computeSegmentPlan(12, 5), { partCount: 3, partSec: 4 });
  assert.deepEqual(computeSegmentPlan(12.1, 5), { partCount: 3, partSec: 5 });
  for (const value of [0, -1, NaN, Infinity]) assert.throws(() => computeSegmentPlan(value));
});

test('real Ogg Opus stream is split losslessly into three consecutive four-second parts without whole-file reads', async t => {
  const dir = tempDir(t);
  const id = randomUUID();
  const input = join(dir, 'input.ogg');
  const bytes = synthesize();
  writePrivateFile(input, bytes);
  const reads = [t.mock.method(fs, 'readFileSync', assert.fail), t.mock.method(fs, 'readFile', assert.fail),
    t.mock.method(fs.promises, 'readFile', assert.fail)];
  syncBuiltinESMExports();
  try {
    const info = await verifyAssembledOgg(input, sha256(bytes), bytes.length);
    assert.ok(Math.abs(info.durationSec - 12) < 0.001);
    await assert.rejects(verifyAssembledOgg(input, sha256(data), bytes.length), /MINUTES_AUDIO_CHANGED/);
    await assert.rejects(verifyAssembledOgg(input, sha256(bytes), bytes.length + 1), /MINUTES_AUDIO_CHANGED/);
    const [single] = await splitOggLossless(input, dir, id, info.durationSec, 12);
    assert.equal(join(dir, single.filePath), input);
    assert.equal(single.sha256, sha256(bytes));
    assert.deepEqual(readdirSync(dir), ['input.ogg']);
    const parts = await splitOggLossless(input, dir, id, info.durationSec, 5);
    assert.deepEqual(parts.map(p => [p.partNo, p.startSec, p.endSec]), [[1, 0, 4], [2, 4, 8], [3, 8, 12]]);
    const source = packets(input);
    let total = 0;
    for (const p of parts) {
      const file = join(dir, p.filePath);
      assert.equal(lstatSync(file).mode & 0o777, 0o600);
      const part = await verifyAssembledOgg(file, p.sha256, p.byteSize);
      assert.equal(part.durationSec, 4);
      const count = decodedSamples(file);
      assert.equal(count, 192_000);
      total += count;
      const start = p.startSec * 48_000 + info.preSkip;
      const firstPacket = Math.max(0, Math.floor((start - 3840) / 960));
      assert.equal(part.preSkip, start - firstPacket * 960);
      if (p.partNo > 1) assert.ok(part.preSkip >= 3840);
      const lastPacket = Math.ceil((p.endSec * 48_000 + info.preSkip) / 960);
      assert.deepEqual(packets(file), source.slice(firstPacket, lastPacket));
    }
    assert.equal(total, decodedSamples(input));
    for (const read of reads) assert.equal(read.mock.callCount(), 0);
  } finally {
    for (const read of reads) read.mock.restore();
    syncBuiltinESMExports();
  }
});

test('non-aligned Opus cuts with short and long packets decode independently to the exact original sample count', async t => {
  const dir = tempDir(t);
  for (const [duration, frame] of [[3.17, 2.5], [2, 40], [2.237, 60], [2.0001, 120]]) {
    const file = join(dir, frame + '.ogg');
    writePrivateFile(file, synthesize(duration, frame));
    const info = await verifyAssembledOgg(file);
    const parts = await splitOggLossless(file, dir, randomUUID(), info.durationSec, 1, { verified: info });
    assert.equal(parts.length, Math.ceil(info.totalSamples / 48_000));
    const counts = parts.map(p => decodedSamples(join(dir, p.filePath)));
    assert.ok(Math.max(...counts) - Math.min(...counts) <= 1);
    assert.equal(counts.reduce((a, b) => a + b), decodedSamples(file));
    assert.equal(info.totalSamples, decodedSamples(file));
  }
});

test('segment guards use exact samples, raw probe time and the 6 GiB size ceiling', () => {
  assert.equal(computeSegmentPlan(21_540, 21_540).partCount, 1);
  assert.equal(computeSegmentPlan(21_540 + 1 / 48_000, 21_540).partCount, 2);
  assert.equal(computeSegmentPlan(21_600, 21_540).partCount, 2);
  assert.throws(() => computeSegmentPlan(21_600, 21_600), /INVALID_MINUTES_DURATION/);
  const limit = { durationSec: 21_600, probeSec: 21_600, byteSize: 6 * 1024 ** 3 };
  checkSegment(limit);
  for (const value of [{ durationSec: 21_600 + 1 / 48_000 }, { probeSec: 21_600.001 }, { byteSize: limit.byteSize + 1 }])
    assert.throws(() => checkSegment({ ...limit, ...value }), /MINUTES_SEGMENT_LIMIT/);
});

// Independent bitwise CRC lets each structural corruption get past the checksum check.
function checksum(page) {
  page.writeUInt32LE(0, 22);
  let crc = 0;
  for (const b of page) {
    crc ^= b << 24;
    for (let i = 0; i < 8; i++) crc = crc & 0x80000000 ? (crc << 1) ^ 0x04c11db7 : crc << 1;
  }
  page.writeUInt32LE(crc >>> 0, 22);
  return page;
}

function oggPages(bytes) {
  const pages = [];
  for (let start = 0; start < bytes.length;) {
    const count = bytes[start + 26];
    const end = start + 27 + count + bytes.subarray(start + 27, start + 27 + count).reduce((a, b) => a + b, 0);
    pages.push(bytes.subarray(start, end));
    start = end;
  }
  return pages;
}

test('ffprobe sees six hours plus one sample, which is blocked as a single segment and split into two', async t => {
  // Two 60 ms DTX frames per packet keep a real six-hour Ogg timeline below 400 KiB.
  const [head, tags] = oggPages(synthesize(0.1));
  head.writeUInt16LE(0, 27 + head[26] + 10);
  const pages = [checksum(head), tags];
  const samples = 21_600 * 48_000 + 1;
  for (let decoded = 0; decoded < samples;) {
    const n = Math.min(240, Math.ceil((samples - decoded) / 5760));
    const page = Buffer.alloc(27 + 2 * n);
    page.write('OggS');
    decoded += 5760 * n;
    page[5] = decoded >= samples ? 4 : 0;
    page.writeBigInt64LE(BigInt(Math.min(samples, decoded)), 6);
    page.writeUInt32LE(head.readUInt32LE(14), 14);
    page.writeUInt32LE(pages.length, 18);
    page[26] = n;
    page.fill(1, 27, 27 + n);
    page.fill(0x19, 27 + n);
    pages.push(checksum(page));
  }
  const dir = tempDir(t), file = join(dir, 'six-hours.ogg');
  writePrivateFile(file, Buffer.concat(pages));
  const verified = await verifyAssembledOgg(file);
  assert.equal(verified.totalSamples, samples);
  assert.ok(verified.probeSec > 21_600);
  assert.throws(() => checkSegment(verified), /MINUTES_SEGMENT_LIMIT/);
  const parts = await splitOggLossless(file, dir, randomUUID(), verified.durationSec, 21_540, { verified });
  assert.equal(parts.length, 2);
  assert.equal(parts[0].endSec, parts[1].startSec);
  const measured = await Promise.all(parts.map(p => verifyAssembledOgg(join(dir, p.filePath), p.sha256, p.byteSize)));
  assert.equal(measured[0].totalSamples + measured[1].totalSamples, samples);
  assert.ok(measured.every(p => p.probeSec < 21_600));
});

test('multi-page OpusTags and continued audio packets survive streaming remux and independent decode', async t => {
  const dir = tempDir(t), file = join(dir, 'continued.ogg');
  const bytes = synthesize(3.1, 20, ['-metadata', 'comment=' + 'x'.repeat(80_000),
    '-ac', '2', '-b:a', '256k', '-page_duration', '10000000']);
  const pages = oggPages(bytes);
  assert.ok(pages[2][5] & 1);
  assert.ok(pages.slice(3).some(p => p[5] & 1));
  writePrivateFile(file, bytes);
  const verified = await verifyAssembledOgg(file);
  const parts = await splitOggLossless(file, dir, randomUUID(), verified.durationSec, 2, { verified });
  let total = 0;
  for (const part of parts) {
    const output = join(dir, part.filePath);
    assert.deepEqual((await verifyAssembledOgg(output)).tags, verified.tags);
    total += decodedSamples(output);
  }
  assert.equal(total, decodedSamples(file));
});

test('Ogg integrity rejects bad CRC, missing pages, bad headers, packet framing, granules and truncation before delivery', async t => {
  const mock = fakeLark();
  const app = live(t, mock);
  const bytes = synthesize(), pages = oggPages(bytes);
  function edit(index, mutate, repair = true) {
    const copy = pages.slice();
    const page = Buffer.from(copy.at(index));
    mutate(page, 27 + page[26]);
    copy[index < 0 ? copy.length + index : index] = repair ? checksum(page) : page;
    return Buffer.concat(copy);
  }
  const corrupt = [
    edit(3, p => { p[0] = 0; }), edit(3, (p, i) => { p[i + 5] ^= 1; }, false),
    Buffer.concat(pages.filter((_, i) => i !== 3)), edit(3, p => { p[14] ^= 1; }),
    edit(0, p => { p[5] = 0; }), edit(2, p => { p[5] = 2; }), edit(-1, p => { p[5] = 0; }),
    edit(2, p => { p[5] = 1; }), edit(0, (p, i) => { p[i] ^= 1; }), edit(1, (p, i) => { p[i] ^= 1; }),
    edit(1, (p, i) => p.writeUInt32LE(0xffffffff, i + 8)), edit(3, (p, i) => { p[i] = 3; p[i + 1] = 0; }),
    edit(3, (p, i) => { p[i] = 0x80; }), edit(3, p => p.writeBigInt64LE(p.readBigInt64LE(6) - 1n, 6)),
    edit(-1, p => p.writeBigInt64LE(1n, 6)), edit(-1, p => p.writeBigInt64LE(999999n, 6)),
    bytes.subarray(0, -1), Buffer.concat([bytes, pages[0]]),
  ];
  for (const [index, bad] of corrupt.entries()) {
    const id = await submit(app, bad, { sourceFileId: index + 1 });
    await app.minutesWorker.idle();
    assert.equal(app.minutesStore.get(id).status, 'failed', 'corruption ' + index);
    assert.match(app.minutesStore.get(id).errorCode, /^INVALID_OGG/);
    assert.deepEqual(app.minutesStore.segments(id), []);
  }
  assert.deepEqual(mock.calls, []);
});

test('duration mismatch is rejected and tolerated drift uses measured duration and marks without breaking replay', async t => {
  const mock = fakeLark(), app = live(t, mock);
  const bytes = synthesize();
  const mismatch = await submit(app, bytes, { durationMs: 9999 });
  await app.minutesWorker.idle();
  assert.equal(app.minutesStore.get(mismatch).errorCode, 'MINUTES_DURATION_MISMATCH');
  assert.deepEqual(mock.calls, []);
  const extra = { durationMs: 14_000, sourceFileId: 2, marksMs: [0, 12_000, 12_001] };
  const id = await submit(app, bytes, extra);
  await app.minutesWorker.idle();
  const row = app.minutesStore.get(id);
  assert.equal(row.durationMs, 12_000);
  assert.deepEqual(JSON.parse(row.marksJson), [0, 12_000]);
  assert.match(arg(mock.list('send')[0].args, '--content'), /12 秒.*2 处重点标记/);
  const replay = await v2(app, 'POST', base, meta(bytes, extra));
  assert.equal(replay.status, 200);
  assert.equal(replay.body.recordingId, id);
  assert.equal(mock.list('minutes').length, 1);
});

test('an older ledger resumes uploads, preserves the original declaration and enforces the five percent tolerance', async t => {
  const dir = tempDir(t), bytes = synthesize(50);
  let app = open(t, { dir });
  const id = await stage(app, bytes, { durationMs: 52_500 });
  app.minutesStore.db.exec('ALTER TABLE minutes_recordings DROP COLUMN declaredDurationMs');
  await app.close();
  app = open(t, { dir });
  await complete(app, id);
  const mismatch = await submit(app, bytes, { sourceFileId: 2, durationMs: 52_501 });
  await app.minutesWorker.idle();
  assert.equal(app.minutesStore.get(id).status, 'ready');
  assert.equal(app.minutesStore.get(id).durationMs, 50_000);
  assert.equal(app.minutesStore.get(id).declaredDurationMs, 52_500);
  assert.equal(app.minutesStore.get(mismatch).errorCode, 'MINUTES_DURATION_MISMATCH');
  await app.close();
  app = open(t, { dir });
  const replay = await v2(app, 'POST', base, meta(bytes, { durationMs: 52_500 }));
  assert.equal(replay.body.recordingId, id);
  assert.equal(replay.status, 200);
});

test('dry_run and delivery switch perform local verification only, repeated complete never sends or splits twice', async t => {
  const bytes = synthesize();
  const calls = [];
  for (const cfg of [config, { ...liveConfig, minutesDeliveryEnabled: false }]) {
    const app = open(t, { config: { ...cfg, minutesSegmentMaxSec: 5 }, voice: { transportSecret: 'v'.repeat(50) },
      runLark: async (...args) => calls.push(args) });
    const id = await submit(app, bytes);
    assert.equal((await complete(app, id)).status, 202);
    await app.minutesWorker.idle();
    assert.equal((await complete(app, id)).body.status, 'ready');
    const result = (await get(app, id)).body;
    assert.equal(result.status, 'ready');
    assert.equal(result.segmentCount, 3);
    assert.ok(result.segments.every(p => p.minuteUrl === null));
    assert.equal(app.minutesStore.notification(id), undefined);
    assert.equal(readdirSync(app.minutesStore.dir).length, 4);
  }
  assert.deepEqual(calls, []);
});

test('cancelling a local upload or verification removes audio, and a wrong full digest never creates a segment', async t => {
  const bytes = synthesize();
  const app = open(t);
  const store = app.minutesStore;
  const id = await stage(app, bytes);
  assert.equal((await cancel(app, id)).body.status, 'cancelled');
  assert.equal((await complete(app, id)).status, 409);
  assert.deepEqual(readdirSync(store.dir), []);
  const verifying = await stage(app, bytes, { sourceFileId: 2 });
  store.complete(verifying);
  assert.equal((await cancel(app, verifying)).body.status, 'cancelled');
  assert.deepEqual(readdirSync(store.dir), []);
  const wrong = await submit(app, bytes, { sourceFileId: 3, audioSha256: sha256(data) });
  await app.minutesWorker.idle();
  const result = (await get(app, wrong)).body;
  assert.equal(result.status, 'failed');
  assert.equal(result.errorCode, 'MINUTES_AUDIO_CHANGED');
  assert.deepEqual(result.segments, []);
});

const arg = (args, key) => args[args.indexOf(key) + 1];
const urlFor = n => 'https://test.feishu.cn/minutes/synthetic' + n;
const receipt = n => ({ ok: true, identity: 'user', data: { minute_url: urlFor(n), minute_token: 'synthetic' + n } });
const user = { ok: true, identity: 'user', data: { open_id: ownerDM.ownerActorId, tenant_key: ownerDM.expectedTenantKey } };
const chat = { ok: true, identity: 'bot', data: { chat_mode: 'p2p', external: false,
  owner_id: ownerDM.ownerActorId, tenant_key: ownerDM.expectedTenantKey, chat_id: ownerDM.ownerAudienceId } };

function fakeLark(handlers = {}) {
  const calls = [];
  const list = op => calls.filter(c => c.op === op);
  async function runLark(file, args, options) {
    const op = args[4] === '/open-apis/authen/v1/user_info' ? 'user' :
      args[2] === 'im' ? args[3] === 'messages' ? 'patch' : 'send' : args[2];
    const call = { file, op, args, options };
    calls.push(call);
    const n = list(op).length;
    if (handlers[op]) return handlers[op](n, call);
    switch (op) {
      case 'user': return user;
      case 'drive': return { ok: true, identity: 'user', data: { file_token: 'drive_private_' + n } };
      case 'minutes': return receipt(n);
      case 'api': return chat;
      case 'send': return { ok: true, identity: 'bot', data: { message_id: 'om_test' + n, chat_id: ownerDM.ownerAudienceId } };
      case 'patch': return { ok: true, identity: 'bot' };
      default: throw new Error('Unexpected operation');
    }
  }
  return { calls, list, runLark };
}

function live(t, mock, options = {}) {
  return open(t, { config: liveConfig, runLark: mock.runLark, log: () => {}, minutesRetryDelaysMs: [0, 0],
    voice: { transportSecret: 'v'.repeat(50), fetchImpl: async () => { throw new Error('No transport'); } }, ...options });
}

test('multi-part recording sends one owner card and patches it, retains links after 24h local cleanup', async t => {
  let time = now;
  const mock = fakeLark();
  const app = live(t, mock, { config: { ...liveConfig, minutesSegmentMaxSec: 5 }, now: () => time });
  const id = await submit(app, synthesize());
  await app.minutesWorker.idle();
  const store = app.minutesStore;
  const result = (await get(app, id)).body;
  assert.equal(result.status, 'ready');
  assert.equal(result.segmentCount, 3);
  assert.deepEqual(result.segments.map(s => s.state), Array(3).fill('minutes_created'));
  assert.deepEqual(result.segments.map(s => s.minuteUrl), [1, 2, 3].map(urlFor));
  assert.deepEqual(result.segments.map(s => s.minuteToken), ['synthetic1', 'synthetic2', 'synthetic3']);
  assert.doesNotMatch(JSON.stringify(result), /private_|filePath|fileName|ownerScope|deviceId|om_test|driveFileToken/);
  assert.equal(store.notification(id).state, 'sent');
  assert.equal(store.notification(id).messageId, 'om_test1');
  assert.deepEqual(mock.calls.map(c => c.op), [
    'user', 'drive', 'user', 'minutes', 'api', 'send', 'user', 'drive', 'user', 'minutes', 'api', 'patch',
    'user', 'drive', 'user', 'minutes', 'api', 'patch',
  ]);
  for (const call of mock.list('user'))
    assert.deepEqual(call.args.slice(2), ['api', 'GET', '/open-apis/authen/v1/user_info', '--as', 'user', '--format', 'json']);
  for (const call of mock.calls) {
    assert.equal(call.file, 'lark-cli');
    assert.deepEqual(call.args.slice(0, 2), ['--profile', ownerDM.profile]);
  }
  for (const [i, call] of mock.list('drive').entries()) {
    assert.equal(call.options.timeout, 600_000);
    assert.deepEqual(call.args.slice(2), ['drive', '+upload', '--as', 'user', '--file',
      store.partPath(store.get(id), store.segments(id)[i]), '--name',
      '录音豆妙记_2026-12-14_0900_第' + (i + 1) + '段.ogg', '--format', 'json']);
    assert.deepEqual(mock.list('minutes')[i].args.slice(2),
      ['minutes', '+upload', '--as', 'user', '--file-token', 'drive_private_' + (i + 1), '--format', 'json']);
  }
  const send = mock.list('send')[0].args;
  assert.equal(arg(send, '--idempotency-key'), 'bean-min-' + sha256(id).slice(0, 36));
  assert.equal(arg(send, '--chat-id'), ownerDM.ownerAudienceId);
  assert.equal(arg(send, '--as'), 'bot');
  assert.equal(arg(send, '--msg-type'), 'interactive');
  const cards = [arg(send, '--content'), ...mock.list('patch').map(c => {
    assert.equal(arg(c.args, '--message-id'), 'om_test1');
    return JSON.parse(arg(c.args, '--data')).content;
  })];
  for (const [i, json] of cards.entries()) {
    const card = JSON.parse(json);
    assert.equal(card.schema, '2.0');
    assert.equal(card.header.template, 'grey');
    assert.equal(card.config.enable_forward, false);
    assert.match(json, /2026-12-14 09:00（北京时间）/);
    assert.match(json, /12 秒.*共 3 段.*2 处重点标记/);
    assert.doesNotMatch(json, /drive_private|om_test|ownerScope|callback|\/Users\//);
    assert.deepEqual(card.body.elements.flatMap(e => e.behaviors ?? []), [1, 2, 3].slice(0, i + 1)
      .map(n => ({ type: 'open_url', default_url: urlFor(n) })));
    assert.equal((json.match(/打开妙记/g) ?? []).length, i + 1);
  }
  assert.match(cards.at(-1), /已提交，飞书妙记生成中/);
  assert.equal((await complete(app, id)).status, 202);
  app.minutesWorker.wake();
  await app.minutesWorker.idle();
  assert.equal(mock.list('send').length, 1);
  assert.equal(mock.list('patch').length, 2);
  time += DAY - 1;
  store.cleanup();
  assert.equal(readdirSync(store.dir).length, 4);
  time += 2;
  store.cleanup(new Set([id]));
  assert.equal(readdirSync(store.dir).length, 4);
  assert.equal(store.cleanup().skipped, 0);
  assert.deepEqual(readdirSync(store.dir), []);
  assert.equal(store.get(id).audioFile, null);
  assert.deepEqual((await v2(app, 'GET', path(id), undefined, device, time)).body, result);
});

test('only a definite rejection retries minutes +upload and reuses the durable drive token', async t => {
  const mock = fakeLark({ minutes: n => n === 1 ? { ok: false, error: { code: 'rate_limited' } } : receipt(n) });
  const app = live(t, mock);
  const id = await submit(app, synthesize());
  await app.minutesWorker.idle();
  assert.equal((await get(app, id)).body.status, 'ready');
  assert.equal(mock.list('drive').length, 1);
  assert.equal(arg(mock.list('drive')[0].args, '--name'), '录音豆妙记_2026-12-14_0900.ogg');
  assert.deepEqual(mock.list('minutes').map(c => arg(c.args, '--file-token')), ['drive_private_1', 'drive_private_1']);
  assert.equal(app.minutesStore.segments(id)[0].attempts, 2);
  assert.equal(mock.list('send').length, 1);
});

test('quota_exceeded and CLI 2091008 halt further segments and retries, with an orange warning', async t => {
  const bytes = synthesize();
  for (const quota of [() => ({ ok: false, error: 'quota_exceeded', retryable: true }), () => {
    throw Object.assign(new Error('cli failed'), { code: 1, stdout: JSON.stringify({ ok: false, error: { code: 2091008 } }) });
  }]) {
    const mock = fakeLark({ minutes: quota });
    const app = live(t, mock, { config: { ...liveConfig, minutesSegmentMaxSec: 5 } });
    const id = await submit(app, bytes);
    await app.minutesWorker.idle();
    const result = (await get(app, id)).body;
    assert.equal(result.status, 'failed');
    assert.equal(result.errorCode, 'MINUTES_QUOTA_EXCEEDED');
    assert.equal(result.segments[0].state, 'failed');
    assert.equal(result.segments[0].errorCode, 'MINUTES_QUOTA_EXCEEDED');
    app.minutesWorker.wake();
    await app.minutesWorker.idle();
    assert.equal(mock.list('drive').length, 1);
    assert.equal(mock.list('minutes').length, 1);
    assert.equal(mock.list('send').length, 1);
    const warning = arg(mock.list('send')[0].args, '--content');
    assert.match(warning, /额度已用尽/);
    assert.equal(JSON.parse(warning).header.template, 'orange');
  }
});

test('lost receipts and invalid URLs never retry effects, including a send without a verified message ID', async t => {
  const bytes = synthesize();
  for (const [op, failure] of [['drive', () => { throw new Error('timeout'); }],
    ['minutes', () => { throw new Error('interrupted'); }],
    ['minutes', () => ({ ok: false, error: { code: 'NETWORK_TIMEOUT', retryable: true } })],
    ['minutes', () => ({ ok: true, data: { minute_token: 'a', minute_url: 'https://feishu.cn.invalid/minutes/a' } })],
    ['send', () => ({ ok: true, identity: 'bot', data: { message_id: 'om_lost', chat_id: 'oc_wrong' } })]]) {
    const dir = tempDir(t);
    const mock = fakeLark({ [op]: failure });
    let app = live(t, mock, { dir });
    const id = await submit(app, bytes);
    await app.minutesWorker.idle();
    await app.close();
    app = live(t, mock, { dir });
    await app.minutesWorker.idle();
    if (op === 'send') assert.equal(app.minutesStore.notification(id).state, 'unknown');
    else {
      const result = (await get(app, id)).body;
      assert.equal(result.status, 'unknown');
      assert.equal(result.segments[0].errorCode, 'MINUTES_EFFECT_UNKNOWN');
      assert.equal(result.segments[0].minuteUrl, null);
    }
    assert.equal(mock.list('drive').length, 1);
    assert.equal(mock.list('minutes').length, op === 'drive' ? 0 : 1);
    assert.equal(mock.list('send').length, 1);
  }
});

test('invalid owner DM blocks a send, and a failed PATCH resumes on the same message after restart', async t => {
  const bytes = synthesize();
  const blocked = fakeLark({ api: () => ({ ...chat, data: { ...chat.data, chat_mode: 'group' } }) });
  const first = live(t, blocked);
  await submit(first, bytes);
  await first.minutesWorker.idle();
  assert.equal(blocked.list('api').length, 1);
  assert.equal(blocked.list('send').length, 0);
  const dir = tempDir(t);
  const mock = fakeLark({ patch: n => ({ ok: n > 1, identity: 'bot' }) });
  let app = live(t, mock, { dir, config: { ...liveConfig, minutesSegmentMaxSec: 7 } });
  const id = await submit(app, bytes);
  await app.minutesWorker.idle();
  assert.equal(app.minutesStore.notification(id).state, 'pending');
  await app.close();
  app = live(t, mock, { dir });
  await app.minutesWorker.idle();
  assert.equal(app.minutesStore.notification(id).state, 'sent');
  assert.equal(mock.list('send').length, 1);
  assert.deepEqual(mock.list('patch').map(c => arg(c.args, '--message-id')), ['om_test1', 'om_test1']);
});

test('long cards keep the summary, disable forwarding and stay within the JSON and envelope budgets', () => {
  const segments = Array.from({ length: 600 }, (_, i) => ({ partNo: i + 1, durationMs: 14_400_000,
    state: 'minutes_created', minuteUrl: urlFor(i) }));
  const { card, json } = buildMinutesCard({ recordedAt: now, durationMs: 600 * 14_400_000, segments });
  assert.ok(Buffer.byteLength(json) <= 24_000);
  assert.ok(cardEnvelopeBytes(json) <= 28_000);
  assert.equal(card.config.enable_forward, false);
  assert.match(json, /共 600 段/);
  assert.match(json, /另有/);
  assert.match(json, /已提交，飞书妙记生成中/);
});

test('restart quarantines in-flight external effects, resumes local work and reuses a confirmed drive receipt', async t => {
  const dir = tempDir(t);
  const mock = fakeLark();
  const bytes = synthesize();
  let app = live(t, mock, { dir, config: { ...liveConfig, minutesDeliveryEnabled: false } });
  const ids = [];
  for (let i = 1; i <= 5; i++) ids.push(await submit(app, bytes, { sourceFileId: i }));
  await app.minutesWorker.idle();
  const [drive, creating, sending, pending, uploaded] = ids;
  const verifying = await stage(app, bytes, { sourceFileId: 6 });
  const { db } = app.minutesStore;
  app.minutesStore.complete(verifying);
  db.prepare("UPDATE minutes_recordings SET status='processing' WHERE id<>? AND status='ready'").run(sending);
  const setState = db.prepare('UPDATE minutes_segments SET state=?,driveFileToken=? WHERE recordingId=?');
  setState.run('drive_uploading', null, drive);
  setState.run('minutes_creating', 'previous1', creating);
  setState.run('drive_uploaded', 'previous2', uploaded);
  setState.run('minutes_created', 'previous3', sending);
  app.minutesStore.queueCard(app.minutesStore.get(sending));
  assert.ok(app.minutesStore.reserveCard(sending, deliveryBinding(liveConfig)));
  await app.close();
  assert.deepEqual(mock.calls, []);
  app = live(t, mock, { dir });
  await app.minutesWorker.idle();
  for (const id of [drive, creating]) {
    const row = app.minutesStore.get(id);
    assert.equal(row.status, 'unknown');
    assert.equal(row.errorCode, 'MINUTES_EFFECT_UNKNOWN');
    const [part] = app.minutesStore.segments(id);
    assert.equal(part.state, 'unknown');
    assert.equal(part.errorCode, 'MINUTES_EFFECT_UNKNOWN');
  }
  assert.equal(app.minutesStore.notification(sending).state, 'unknown');
  for (const id of [verifying, pending, uploaded]) assert.equal(app.minutesStore.get(id).status, 'ready');
  assert.deepEqual(mock.list('drive').map(c => arg(c.args, '--file')).sort(),
    [pending, verifying].map(id => app.minutesStore.audioPath(app.minutesStore.get(id))).sort());
  assert.deepEqual(mock.list('minutes').map(c => arg(c.args, '--file-token')).sort(),
    ['drive_private_1', 'drive_private_2', 'previous2']);
  assert.deepEqual(mock.list('send').map(c => arg(c.args, '--idempotency-key')).sort(),
    [pending, verifying, uploaded].map(id => 'bean-min-' + sha256(id).slice(0, 36)).sort());
  await app.close();
  const count = mock.calls.length;
  app = live(t, mock, { dir });
  await app.minutesWorker.idle();
  assert.equal(mock.calls.length, count);
});

test('owner binding change isolates unfinished audio and pending notifications from the next account', async t => {
  const mock = fakeLark();
  const dir = tempDir(t);
  let app = live(t, mock, { dir });
  const id = await stage(app, synthesize());
  await app.minutesWorker.idle();
  app.minutesStore.complete(id);
  app.minutesStore.queueCard(app.minutesStore.get(id));
  await app.close();
  app = live(t, mock, { dir, config: { ...liveConfig, ownerActorId: 'ou_other' } });
  await app.minutesWorker.idle();
  assert.equal(app.minutesStore.get(id).errorCode, 'DELIVERY_BINDING_CHANGED');
  assert.equal((await get(app, id)).status, 404);
  assert.equal((await complete(app, id)).status, 404);
  assert.equal((await cancel(app, id)).status, 404);
  assert.equal((await put(app, id, 0, data)).status, 404);
  assert.equal((await v2(app, 'POST', base, meta())).status, 201);
  assert.deepEqual(mock.calls, []);
});

test('seven-day expiry protects active uploads and unmanaged paths and keeps terminal summaries', async t => {
  let time = now;
  const app = open(t, { now: () => time });
  const store = app.minutesStore;
  const expired = [];
  for (const status of ['failed', 'unknown', 'cancelled', 'uploading']) {
    const id = await stage(app, data, { sourceFileId: expired.length + 1 });
    store.finish(id, status);
    expired.push(id);
  }
  const link = await stage(app, data, { sourceFileId: 5 });
  const linkedPath = store.audioPath(store.get(link));
  const target = join(store.dir, 'keep.ogg');
  writePrivateFile(target, 'keep');
  unlinkSync(linkedPath);
  symlinkSync(target, linkedPath);
  const escaped = await stage(app, data, { sourceFileId: 6 });
  store.db.prepare("UPDATE minutes_recordings SET audioFile='../queue.sqlite' WHERE id=?").run(escaped);
  time += 7 * DAY - 1;
  store.cleanup();
  assert.equal(readdirSync(store.dir).length, 7);
  time += 2;
  assert.equal(store.cleanup(new Set([expired[3]])).skipped, 2);
  assert.equal(store.get(expired[3]).status, 'uploading');
  store.cleanup();
  for (const id of expired) assert.equal(store.get(id).audioFile, null);
  assert.equal(store.get(expired[3]).status, 'cancelled');
  assert.equal(store.get(expired[3]).errorCode, 'UPLOAD_EXPIRED');
  assert.equal(lstatSync(linkedPath).isSymbolicLink(), true);
  assert.equal(existsSync(target), true);
  assert.equal(existsSync(join(app.store.dir, 'queue.sqlite')), true);
});

test('cancellation during drive upload keeps its receipt and never starts a minutes creation', async t => {
  const entered = Promise.withResolvers(), resume = Promise.withResolvers();
  const mock = fakeLark({ drive: () => { entered.resolve(); return resume.promise; } });
  const app = live(t, mock, { config: { ...liveConfig, minutesSegmentMaxSec: 5 } });
  const id = await submit(app, synthesize());
  await entered.promise;
  try {
    assert.equal((await cancel(app, id)).body.status, 'processing');
    const parts = app.minutesStore.segments(id);
    assert.deepEqual(parts.map(p => p.state), ['drive_uploading', 'failed', 'failed']);
    assert.deepEqual(parts.slice(1).map(p => p.errorCode), ['CANCELLED', 'CANCELLED']);
  } finally { resume.resolve({ ok: true, identity: 'user', data: { file_token: 'confirmed' } }); }
  await app.minutesWorker.idle();
  const result = (await get(app, id)).body;
  assert.equal(result.status, 'cancelled');
  assert.equal(app.minutesStore.segments(id)[0].driveFileToken, 'confirmed');
  assert.ok(result.segments.every(p => p.errorCode === 'CANCELLED'));
  assert.equal(mock.list('drive').length, 1);
  assert.equal(mock.list('minutes').length, 0);
  assert.match(arg(mock.list('send')[0].args, '--content'), /已取消提交/);
});

function voiceResponse(url, request) {
  const ok = (data, status) => Response.json({ ok: true, ...data }, { status });
  const { meetingId } = JSON.parse(request.body);
  const session = { sessionId: 'session', audienceTier: 'owner_private_voice', audienceRevision: 1, revocationEpoch: 1 };
  const expiresAt = now + 60_000;
  switch (new URL(url).pathname) {
    case '/api/voice/owner-grant': return ok({ meetingId, grantToken: 'grant', expiresAt });
    case '/api/voice/sessions': return ok({ ...session, meetingId, expiresAt, capabilities: [] });
    case '/api/voice/research': return ok({ ...session, jobId: 'job', status: 'queued' }, 202);
    case '/api/voice/research/status': return ok({ ...session, jobId: 'job', status: 'ready',
      speakableSummary: '已查到', detailText: '今天没有日程。', classification: 'owner_private', allowedChannels: ['owner_dm'] });
    default: assert.fail('Unexpected request');
  }
}

test('a blocked drive upload cannot delay the five-second AI command progress card or final PATCH', async t => {
  const entered = Promise.withResolvers(), resume = Promise.withResolvers();
  const mock = fakeLark({ drive: () => { entered.resolve(); return resume.promise; } });
  const app = live(t, mock, { probe: async () => 5000, voice: { transportSecret: 'v'.repeat(50), fetchImpl: voiceResponse } });
  const id = await submit(app, synthesize());
  await entered.promise;
  try {
    const response = await upload(app, undefined, { headers: { 'x-bean-duration-ms': '5000' } });
    assert.equal(response.status, 202);
    await app.worker.idle();
    assert.equal(app.minutesStore.segments(id)[0].state, 'drive_uploading');
    assert.deepEqual(mock.calls.map(c => c.op), ['user', 'drive', 'api', 'send', 'patch']);
    assert.match(arg(mock.list('send')[0].args, '--content'), /查询中/);
    assert.match(arg(mock.list('patch')[0].args, '--data'), /今天没有日程/);
  } finally { resume.resolve({ ok: true, identity: 'user', data: { file_token: 'confirmed' } }); }
  await app.minutesWorker.idle();
  assert.equal((await get(app, id)).body.status, 'ready');
  assert.equal(mock.list('send').length, 2);
});

test('a recovered pending part is checked by digest even after a same-size replacement', async t => {
  const dir = tempDir(t);
  const mock = fakeLark();
  const bytes = synthesize();
  let app = live(t, mock, { dir, config: { ...liveConfig, minutesDeliveryEnabled: false } });
  const id = await submit(app, bytes);
  await app.minutesWorker.idle();
  const file = app.minutesStore.audioPath(app.minutesStore.get(id));
  app.minutesStore.finish(id, 'processing');
  await app.close();
  bytes[bytes.length - 1] ^= 1;
  fs.writeFileSync(file, bytes);
  app = live(t, mock, { dir });
  await app.minutesWorker.idle();
  assert.equal(app.minutesStore.get(id).errorCode, 'MINUTES_AUDIO_CHANGED');
  assert.equal(mock.list('drive').length, 0);
  assert.equal(mock.list('minutes').length, 0);
});

test('valid Ogg with a different codec and non-Ogg data both fail before delivery', async t => {
  const mock = fakeLark();
  const app = live(t, mock);
  const flac = execFileSync('/opt/homebrew/bin/ffmpeg', ['-v', 'error', '-nostdin', '-f', 'lavfi',
    '-i', 'sine=frequency=440:duration=1', '-c:a', 'flac', '-f', 'ogg', 'pipe:1'], { env: childEnv() });
  const invalid = await submit(app, Buffer.from('Not an Ogg file'));
  const wrongCodec = await submit(app, flac, { sourceFileId: 2 });
  await app.minutesWorker.idle();
  assert.equal((await get(app, invalid)).body.errorCode, 'INVALID_OGG');
  assert.equal((await get(app, wrongCodec)).body.errorCode, 'INVALID_OGG_OPUS');
  assert.deepEqual(mock.calls, []);
});

test('an explicit rate limit persists its deadline across restart, without another drive upload', async t => {
  const dir = tempDir(t);
  let time = now;
  const mock = fakeLark({ minutes: n => n === 1 ? { ok: false, code: 429 } : receipt(n) });
  const options = { dir, now: () => time, minutesRetryDelaysMs: [60_000] };
  let app = live(t, mock, options);
  const id = await submit(app, synthesize());
  await app.minutesWorker.idle();
  const [part] = app.minutesStore.segments(id);
  assert.equal(part.state, 'drive_uploaded');
  assert.equal(part.nextRetryAt, now + 60_000);
  await app.close();
  app = live(t, mock, options);
  await app.minutesWorker.idle();
  assert.equal(mock.list('minutes').length, 1);
  time = part.nextRetryAt;
  app.minutesWorker.wake();
  await app.minutesWorker.idle();
  assert.equal(mock.list('drive').length, 1);
  assert.deepEqual(mock.list('minutes').map(c => arg(c.args, '--file-token')), ['drive_private_1', 'drive_private_1']);
  assert.equal(app.minutesStore.get(id).status, 'ready');
});

test('recovery of a later uncertain segment updates the acknowledged progress card without submitting again', async t => {
  const mock = fakeLark();
  const dir = tempDir(t);
  let app = live(t, mock, { dir, config: { ...liveConfig, minutesSegmentMaxSec: 7, minutesDeliveryEnabled: false } });
  const id = await submit(app, synthesize());
  await app.minutesWorker.idle();
  const store = app.minutesStore;
  store.finish(id, 'processing');
  const [first, second] = store.segments(id);
  store.transition(first, 'minutes_created', { minuteToken: 'synthetic1', minuteUrl: urlFor(1) });
  store.transition(second, 'minutes_creating', { driveFileToken: 'drive2' });
  store.queueCard(store.get(id));
  store.cardSent(id, 'om_existing', sha256('old card'));
  await app.close();
  app = live(t, mock, { dir });
  await app.minutesWorker.idle();
  assert.deepEqual(mock.calls.map(c => c.op), ['api', 'patch']);
  const args = mock.list('patch')[0].args;
  assert.equal(arg(args, '--message-id'), 'om_existing');
  const card = JSON.parse(arg(args, '--data')).content;
  assert.match(card, /部分分段待核对/);
  assert.ok(card.includes(urlFor(1)));
  assert.equal(app.minutesStore.segments(id)[1].state, 'unknown');
});

test('every upload and retry verifies the current user and tenant, and fails closed on lookup errors', async t => {
  const bytes = synthesize();
  for (const response of [{ ...user, ok: 1 }, { ...user, identity: 'bot' }, { ...user, data: {} },
    { ...user, data: { ...user.data, open_id: 'ou_someone_else' } },
    { ...user, data: { ...user.data, tenant_key: 'wrong' } }, null, new Error('unavailable')]) {
    const mock = fakeLark({ user() {
      if (response instanceof Error) throw response;
      return response;
    } });
    const app = live(t, mock);
    const id = await submit(app, bytes);
    await app.minutesWorker.idle();
    const row = app.minutesStore.get(id);
    assert.equal(row.status, 'failed');
    assert.equal(row.errorCode, 'MINUTES_OWNER_UNVERIFIED');
    assert.equal(mock.list('user').length, 1);
    assert.equal(mock.list('drive').length + mock.list('minutes').length, 0);
  }
  for (const failAt of [2, 3]) {
    const mock = fakeLark({ user: n => n === failAt ? chat : user, minutes: () => ({ ok: false, code: 429 }) });
    const app = live(t, mock);
    const id = await submit(app, bytes);
    await app.minutesWorker.idle();
    assert.equal(app.minutesStore.get(id).errorCode, 'MINUTES_OWNER_UNVERIFIED');
    assert.equal(app.minutesStore.segments(id)[0].driveFileToken, 'drive_private_1');
    assert.equal(mock.list('drive').length, 1);
    assert.equal(mock.list('minutes').length, failAt - 2);
  }
});

test('CLI subtypes and numeric errors distinguish bounded retries, definitive refusals, quota and conflicting receipts', async t => {
  const bytes = synthesize();
  const reject = subtype => ({ ok: false, error: { type: 'api_error', subtype } });
  const quota = reject('quota_exceeded');
  const cases = [
    ...['rate_limit', 'rate_limited', 'too_many_requests', 429, 99991400].map(c => [reject(c), 'MINUTES_CREATE_FAILED', 3]),
    ...['invalid_argument', 'permission_denied', 'forbidden', 'invalid_file_token']
      .map(c => [reject(c), 'MINUTES_CREATE_FAILED', 1]),
    [quota, 'MINUTES_QUOTA_EXCEEDED', 1], [{ ok: false, error: { api_code: 2091008 } }, 'MINUTES_QUOTA_EXCEEDED', 1],
    [{ ...quota, ok: true }, 'MINUTES_EFFECT_UNKNOWN', 1], [{ error: quota.error }, 'MINUTES_EFFECT_UNKNOWN', 1],
    [{ ...receipt(1), error: quota.error }, 'MINUTES_EFFECT_UNKNOWN', 1],
    [{ ...quota, data: { file_token: 'seen' } }, 'MINUTES_EFFECT_UNKNOWN', 1],
    [{ ...reject('rate_limit'), data: { minute_token: 'seen' } }, 'MINUTES_EFFECT_UNKNOWN', 1],
    [{ ...reject('permission_denied'), data: { minute_url: urlFor(1) } }, 'MINUTES_EFFECT_UNKNOWN', 1],
    [{ ok: false, error: { subtype: 'connection_reset' } }, 'MINUTES_EFFECT_UNKNOWN', 1],
  ];
  const dir = tempDir(t);
  let response;
  const mock = fakeLark({ minutes: () => response });
  const app = live(t, mock, { dir });
  for (const [i, [result, code, attempts]] of cases.entries()) {
    response = result;
    const before = mock.list('minutes').length;
    const id = await submit(app, bytes, { sourceFileId: i + 1 });
    await app.minutesWorker.idle();
    assert.equal(app.minutesStore.get(id).errorCode, code, JSON.stringify(result));
    assert.equal(mock.list('minutes').length - before, attempts);
    assert.equal(app.minutesStore.segments(id)[0].nextRetryAt, null);
  }
  assert.equal(mock.list('drive').length, cases.length);
  const cli = fakeLark({ drive: n => n === 1 ? { ok: false, error: { api_code: 99991400 } } :
    { ok: true, identity: 'user', data: { file_token: 'token' } },
    minutes: (n, { options }) => n > 1 ? receipt(n) :
      runCli(process.execPath, ['-e', 'console.error(' + JSON.stringify(JSON.stringify(reject('rate_limit'))) + ');process.exitCode=1'], options) });
  const retry = live(t, cli);
  const id = await submit(retry, bytes);
  await retry.minutesWorker.idle();
  assert.equal(retry.minutesStore.get(id).status, 'ready');
  assert.equal(cli.list('drive').length, 2);
  assert.equal(cli.list('minutes').length, 2);
});

test('maintenance retries a thrown PATCH on the same verified message without any upload or resend', async t => {
  const mock = fakeLark({ patch(n) {
    if (n === 1) throw new Error('temporary outage');
    return { ok: true, identity: 'bot' };
  } });
  const app = live(t, mock, { config: { ...liveConfig, minutesSegmentMaxSec: 7 } });
  const id = await submit(app, synthesize());
  await app.minutesWorker.idle();
  const before = app.minutesStore.notification(id);
  assert.equal(before.state, 'pending');
  assert.equal(before.messageId, 'om_test1');
  app.minutesWorker.wake();
  await app.minutesWorker.idle();
  assert.equal(app.minutesStore.notification(id).state, 'sent');
  assert.deepEqual(mock.list('patch').map(c => arg(c.args, '--message-id')), ['om_test1', 'om_test1']);
  assert.equal(mock.list('send').length, 1);
  assert.equal(mock.list('minutes').length, 2);
});

test('cancellation during either identity check settles pending and drive_uploaded parts before the next write', async t => {
  const bytes = synthesize();
  for (const step of [1, 2]) {
    const entered = Promise.withResolvers(), resume = Promise.withResolvers();
    const mock = fakeLark({ user(n) {
      if (n !== step) return user;
      entered.resolve();
      return resume.promise;
    } });
    const app = live(t, mock);
    const id = await submit(app, bytes);
    await entered.promise;
    try {
      const [before] = app.minutesStore.segments(id);
      assert.equal(before.state, step === 1 ? 'pending' : 'drive_uploaded');
      assert.equal((await cancel(app, id)).body.status, 'cancelled');
      const [after] = app.minutesStore.segments(id);
      assert.equal(after.driveFileToken, before.driveFileToken);
      assert.equal(after.nextRetryAt, null);
      assert.equal(after.errorCode, 'CANCELLED');
      assert.equal(app.minutesStore.notification(id).state, 'pending');
    } finally { resume.resolve(user); }
    await app.minutesWorker.idle();
    assert.equal(mock.list('drive').length, step - 1);
    assert.equal(mock.list('minutes').length, 0);
    assert.equal(mock.list('send').length, 1);
  }
});

test('cancelled drive_uploaded retry survives restart and partial cleanup keeps the created link and identity', async t => {
  const dir = tempDir(t);
  let time = now;
  const mock = fakeLark({ minutes: n => n === 1 ? receipt(n) : { ok: false, error: { subtype: 'rate_limit' } } });
  const options = { dir, now: () => time, config: { ...liveConfig, minutesSegmentMaxSec: 5 }, minutesRetryDelaysMs: [60_000] };
  let app = live(t, mock, options);
  const bytes = synthesize();
  const id = await submit(app, bytes);
  await app.minutesWorker.idle();
  assert.equal(app.minutesStore.segments(id)[1].nextRetryAt, now + 60_000);
  assert.equal((await cancel(app, id)).body.status, 'partial');
  await app.minutesWorker.idle();
  const parts = app.minutesStore.segments(id);
  assert.equal(parts[0].minuteUrl, urlFor(1));
  assert.equal(parts[1].driveFileToken, 'drive_private_2');
  assert.equal(parts[1].nextRetryAt, null);
  assert.deepEqual(parts.slice(1).map(p => p.errorCode), ['CANCELLED', 'CANCELLED']);
  assert.match(arg(mock.list('patch').at(-1).args, '--data'), /已提交 1 \/ 3 段，其余分段已取消/);
  await app.close();
  time += 60_001;
  app = live(t, mock, options);
  await app.minutesWorker.idle();
  assert.equal(mock.list('drive').length, 2);
  assert.equal(mock.list('minutes').length, 2);
  assert.equal(mock.list('send').length, 1);
  const store = app.minutesStore;
  time = now + 7 * DAY - 1;
  store.cleanup();
  assert.equal(readdirSync(store.dir).length, 4);
  time += 2;
  store.cleanup(new Set([id]));
  assert.equal(readdirSync(store.dir).length, 4);
  store.cleanup();
  assert.deepEqual(readdirSync(store.dir), []);
  assert.equal(store.get(id).audioFile, null);
  assert.ok(store.segments(id).every(p => p.filePath === null));
  assert.equal(store.segments(id)[0].minuteUrl, urlFor(1));
  const replay = await v2(app, 'POST', base, meta(bytes), device, time);
  assert.equal(replay.status, 200);
  assert.equal(replay.body.recordingId, id);
  assert.equal(replay.body.status, 'partial');
});

test('cancellation lets an in-flight minutes creation settle but never schedules another part or retry', async t => {
  const bytes = synthesize();
  for (const success of [true, false]) {
    const entered = Promise.withResolvers(), resume = Promise.withResolvers();
    const mock = fakeLark({ minutes: () => { entered.resolve(); return resume.promise; } });
    const app = live(t, mock, { config: { ...liveConfig, minutesSegmentMaxSec: 5 } });
    const id = await submit(app, bytes);
    await entered.promise;
    try {
      assert.equal((await cancel(app, id)).body.status, 'processing');
      assert.equal(app.minutesStore.get(id).errorCode, 'CANCELLED');
      assert.equal(app.minutesStore.segments(id)[0].state, 'minutes_creating');
    } finally { resume.resolve(success ? receipt(1) : { ok: false, code: 429 }); }
    await app.minutesWorker.idle();
    assert.equal(app.minutesStore.get(id).status, success ? 'partial' : 'cancelled');
    assert.equal(app.minutesStore.segments(id)[0].minuteUrl, success ? urlFor(1) : null);
    assert.equal(mock.list('drive').length, 1);
    assert.equal(mock.list('minutes').length, 1);
  }
});

test('workspace admission reserves split copies and sparse holes and checks disk again at the measured cut', async t => {
  const required = 2 * data.length;
  const limits = { ...config, minutesSegmentMaxSec: 5, minutesMinFreeBytes: 10, minutesMaxWorkBytes: required };
  const small = open(t, { config: { ...limits, minutesMaxWorkBytes: required - 1 } });
  assert.equal((await v2(small, 'POST', base, meta())).status, 507);
  let free = required + 9;
  const app = open(t, { config: limits, freeDiskBytes: () => free });
  const spec = meta(data, { chunkSize: 4 });
  assert.equal((await v2(app, 'POST', base, spec)).status, 507);
  free++;
  assert.equal((await v2(app, 'POST', base, spec)).status, 201);
  assert.equal((await put(app, spec.recordingId, 4, data.subarray(16))).status, 200);
  const second = meta(data, { sourceFileId: 2, durationMs: 4000 });
  free = available();
  assert.equal((await v2(app, 'POST', base, second)).status, 507);
  const sparse = open(t, { config: { ...limits, minutesMaxWorkBytes: 1000 }, freeDiskBytes: () => free });
  assert.equal((await v2(sparse, 'POST', base, spec)).status, 201);
  assert.equal((await put(sparse, spec.recordingId, 4, data.subarray(16))).status, 200);
  free = 10 + required - data.subarray(16).length + data.length - 1;
  assert.equal((await v2(sparse, 'POST', base, second)).status, 507);
  free++;
  assert.equal((await v2(sparse, 'POST', base, second)).status, 201);

  const bytes = synthesize();
  const mock = fakeLark();
  const exact = live(t, mock, { config: { ...liveConfig, minutesSegmentMaxSec: 5, minutesMaxWorkBytes: 2 * bytes.length } });
  const exactId = await submit(exact, bytes);
  await exact.minutesWorker.idle();
  assert.equal(exact.minutesStore.get(exactId).errorCode, 'STORAGE_QUOTA_EXCEEDED');
  assert.equal(readdirSync(exact.minutesStore.dir).length, 1);
  for (const byDisk of [true, false]) {
    free = available();
    // The declaration just fits a single file. Measurement makes a copy necessary.
    const check = live(t, mock, { config: { ...liveConfig, minutesSegmentMaxSec: 11, minutesMinFreeBytes: 10,
      minutesMaxWorkBytes: byDisk ? available() : bytes.length * 2 - 1 }, freeDiskBytes: () => free });
    const id = await stage(check, bytes, { durationMs: 11_000 });
    if (byDisk) free = bytes.length + 9;
    await complete(check, id);
    await check.minutesWorker.idle();
    assert.equal(check.minutesStore.get(id).errorCode, 'STORAGE_QUOTA_EXCEEDED');
    assert.equal(readdirSync(check.minutesStore.dir).length, 1);
    assert.deepEqual(check.minutesStore.segments(id), []);
  }
  assert.deepEqual(mock.calls, []);
});

test('only expired local sessions can be rebuilt, transactionally, using an old or new recording ID', async t => {
  let time = now, free = available();
  const app = open(t, { now: () => time, freeDiskBytes: () => free });
  const store = app.minutesStore;
  const ids = [];
  for (let i = 0; i < 8; i++) ids.push(await stage(app, data, { sourceFileId: i + 1 }));
  time += 7 * DAY + 1;
  store.cleanup();
  time = now;
  const bytes = synthesize();
  for (const [index, original] of ids.slice(0, 2).entries()) {
    const id = index ? original : randomUUID();
    const spec = meta(bytes, { recordingId: id, sourceFileId: index + 1 });
    assert.equal(store.get(original).errorCode, 'UPLOAD_EXPIRED');
    assert.equal((await v2(app, 'POST', base, { ...spec, audioSha256: 'bad' })).status, 400);
    free = 0;
    assert.equal((await v2(app, 'POST', base, spec)).status, 507);
    assert.equal(store.progress(store.get(original)).uploadedChunks, 1);
    free = available();
    const opened = await v2(app, 'POST', base, spec);
    assert.equal(opened.status, 201);
    assert.equal(opened.body.status, 'uploading');
    assert.equal(opened.body.recordingId, id);
    assert.equal(opened.body.uploadedChunks, 0);
    if (original !== id) assert.equal(store.get(original), undefined);
    assert.equal((await put(app, id, 0, bytes)).status, 200);
    assert.equal((await complete(app, id)).status, 202);
    await app.minutesWorker.idle();
    assert.equal(store.get(id).status, 'ready');
  }
  const blocked = [['pending', 'drive', null], ['pending', null, 'minute'], ['unknown', null, null],
    ['minutes_creating', null, null], ['failed', null, null]];
  for (const [i, [state, drive, minute]] of blocked.entries()) {
    const id = ids[i + 2];
    store.db.prepare(`INSERT INTO minutes_segments (recordingId,partNo,startSec,endSec,durationMs,byteSize,sha256,
      fileName,updatedAt,state,driveFileToken,minuteToken) VALUES (?,1,0,12,12000,?,?,'original.ogg',?,?,?,?)`)
      .run(id, data.length, sha256(data), now, state, drive, minute);
    const response = await v2(app, 'POST', base, meta(data, { sourceFileId: i + 3 }));
    assert.equal(response.status, 200);
    assert.equal(response.body.recordingId, id);
    assert.equal(response.body.status, 'cancelled');
    assert.equal(store.segments(id)[0].state, state);
  }
  store.finish(ids[7], 'unknown', 'MINUTES_EFFECT_UNKNOWN');
  assert.equal((await v2(app, 'POST', base, meta(data, { sourceFileId: 8 }))).body.status, 'unknown');
});

test('an instance that has not started cannot quarantine another instance’s in-flight upload', async t => {
  const dir = tempDir(t);
  const entered = Promise.withResolvers(), release = Promise.withResolvers();
  const mock = fakeLark({ drive: () => { entered.resolve(); return release.promise; } });
  const app = live(t, mock, { dir });
  const id = await submit(app, synthesize());
  await entered.promise;
  try {
    const second = createBridge({ dir, config: liveConfig, now: () => now,
      runLark: mock.runLark, voice: { transportSecret: 'v'.repeat(50) } });
    await second.close();
    assert.equal(app.minutesStore.segments(id)[0].state, 'drive_uploading');
  } finally { release.resolve({ ok: true, identity: 'user', data: { file_token: 'confirmed' } }); }
  await app.minutesWorker.idle();
  assert.equal(app.minutesStore.get(id).status, 'ready');
});

test('corrupt minutes.sqlite or a recovery failure disables only minutes and keeps health, V1 and V2 working', async t => {
  for (const corrupt of [true, false]) {
    const dir = tempDir(t), codes = [];
    if (corrupt) writePrivateFile(join(dir, 'minutes.sqlite'), 'invalid sqlite file'.repeat(32));
    else t.mock.method(MinutesStore.prototype, 'recover', () => { throw new Error('untrusted detail'); }, { times: 1 });
    const app = open(t, { dir, log: code => codes.push(code) });
    assert.equal(app.minutesStore, undefined);
    assert.deepEqual(codes, ['MINUTES_STORE_UNAVAILABLE']);
    assert.equal((await http(app, 'GET', '/health')).body.status, 'running');
    assert.equal((await capabilities(app)).body.features.feishuMinutes, false);
    assert.equal((await v2(app, 'POST', '/v2/commands/search', {})).status, 200);
    assert.equal((await upload(app)).status, 202);
    await app.worker.idle();
    const id = randomUUID();
    for (const result of await Promise.all([v2(app, 'POST', base, meta()), get(app, id), put(app, id, 0, data),
      complete(app, id), cancel(app, id), v2(app, 'GET', '/v2/minutes/anything')]))
      assert.deepEqual(result, { status: 503, body: { error: 'MINUTES_UNAVAILABLE' } });
    await app.close();
  }
});

test('chunk datasync stays outside SQLite and the event loop, serializes by recording and never records failed writes', async t => {
  const app = open(t);
  const store = app.minutesStore;
  const ids = [];
  for (let i = 1; i <= 3; i++) ids.push((await v2(app, 'POST', base, meta(data, { sourceFileId: i }))).body.recordingId);
  const handle = await fs.promises.open(join(store.dir, 'probe'), 'wx', 0o600);
  const proto = Object.getPrototypeOf(handle), datasync = proto.datasync;
  await handle.close();
  const entered = Promise.withResolvers(), release = Promise.withResolvers();
  let calls = 0;
  t.mock.method(proto, 'datasync', async function () {
    if (++calls === 1) { entered.resolve(); await release.promise; }
    if (calls === 3) throw Object.assign(new Error('full'), { code: 'ENOSPC' });
    await datasync.call(this);
  });
  const first = put(app, ids[0], 0, data);
  await entered.promise;
  const duplicate = put(app, ids[0], 0, data);
  const conflict = put(app, ids[0], 0, Buffer.alloc(data.length));
  try {
    assert.equal((await http(app, 'GET', '/health')).status, 200);
    assert.equal((await get(app, ids[0])).body.uploadedChunks, 0);
    assert.equal((await complete(app, ids[0])).status, 409);
    assert.equal((await put(app, ids[1], 0, data)).status, 200);
    assert.equal(calls, 2);
    assert.equal(store.db.isTransaction, false);
  } finally { release.resolve(); }
  assert.equal((await first).body.duplicate, false);
  assert.equal((await duplicate).body.duplicate, true);
  assert.equal((await conflict).body.error, 'CHUNK_CONFLICT');
  assert.deepEqual(fs.readFileSync(store.audioPath(store.get(ids[0]))), data);
  assert.equal((await put(app, ids[2], 0, data)).status, 507);
  assert.equal((await get(app, ids[2])).body.uploadedChunks, 0);
  assert.equal((await put(app, ids[2], 0, data)).status, 200);
  assert.equal(store.writes.size, 0);
});

test('cancelling an upload during async flush leaves neither a chunk receipt nor a local file', async t => {
  const app = open(t);
  const id = (await v2(app, 'POST', base, meta())).body.recordingId;
  const handle = await fs.promises.open(join(app.minutesStore.dir, 'probe'), 'wx', 0o600);
  const proto = Object.getPrototypeOf(handle);
  await handle.close();
  const entered = Promise.withResolvers(), release = Promise.withResolvers();
  t.mock.method(proto, 'datasync', () => { entered.resolve(); return release.promise; });
  const request = put(app, id, 0, data);
  await entered.promise;
  try { assert.equal((await cancel(app, id)).body.status, 'cancelled'); }
  finally { release.resolve(); }
  assert.equal((await request).status, 409);
  assert.equal((await get(app, id)).body.uploadedChunks, 0);
  assert.equal(app.minutesStore.get(id).audioFile, null);
  assert.deepEqual(readdirSync(app.minutesStore.dir), ['probe']);
});

test('shutdown grants an in-flight write time to commit its receipt and starts no further operations', async t => {
  const dir = tempDir(t);
  const entered = Promise.withResolvers(), release = Promise.withResolvers();
  const mock = fakeLark({ minutes(n, call) { entered.resolve(call.options.signal); return release.promise; } });
  const app = live(t, mock, { dir, minutesShutdownGraceMs: 1000, config: { ...liveConfig, minutesSegmentMaxSec: 5 } });
  const id = await submit(app, synthesize());
  const signal = await entered.promise;
  let closed = false;
  const closing = app.close().then(() => { closed = true; });
  try {
    app.minutesWorker.wake();
    await delay(25);
    assert.equal(signal.aborted, false);
    assert.equal(closed, false);
    assert.equal(app.minutesStore.segments(id)[0].state, 'minutes_creating');
  } finally { release.resolve(receipt(1)); }
  await closing;
  assert.deepEqual(mock.calls.map(c => c.op), ['user', 'drive', 'user', 'minutes']);
  const reopened = live(t, mock, { dir, config: { ...liveConfig, minutesDeliveryEnabled: false } });
  const parts = reopened.minutesStore.segments(id);
  assert.equal(parts[0].minuteUrl, urlFor(1));
  assert.deepEqual(parts.map(p => p.state), ['minutes_created', 'pending', 'pending']);
});

test('shutdown terminates a detached CLI wrapper and its native child before closing SQLite and never replays the write',
  { skip: process.platform === 'win32', timeout: 15_000 }, async t => {
    const dir = tempDir(t), marker = join(dir, 'cli-started');
    // A private test process group only. The grandchild ignores TERM and has no inherited pipes.
    const native = `
      process.on('SIGTERM', () => {});
      require('node:fs').writeFileSync(process.argv[1], JSON.stringify([process.ppid, process.pid]));
      setTimeout(() => process.exit(1), 10000);
    `;
    const wrapper = `
      require('node:child_process').spawn(process.execPath, ['-e', process.argv[1], process.argv[2]], { stdio: 'ignore' });
    `;
    const mock = fakeLark({ minutes: (n, { options }) => runCli(process.execPath,
      ['-e', wrapper, native, marker], options) });
    const app = live(t, mock, { dir, minutesShutdownGraceMs: 40 });
    const id = await submit(app, synthesize());
    for (let i = 0; i < 400 && !existsSync(marker); i++) await delay(10);
    assert.ok(existsSync(marker));
    const pids = JSON.parse(fs.readFileSync(marker, 'utf8'));
    assert.ok(pids.every(pid => process.kill(pid, 0)));
    const store = app.minutesStore, close = store.close.bind(store);
    let snapshot;
    t.mock.method(store, 'close', () => {
      snapshot = { row: store.get(id), part: store.segments(id)[0], alive: pids.filter(pid => {
        try { return process.kill(pid, 0); } catch (error) { return error.code !== 'ESRCH'; }
      }) };
      close();
    });
    await app.close();
    assert.deepEqual(snapshot.alive, []);
    assert.equal(snapshot.row.status, 'unknown');
    assert.equal(snapshot.part.state, 'unknown');
    assert.equal(snapshot.part.driveFileToken, 'drive_private_1');
    assert.equal(snapshot.part.errorCode, 'MINUTES_EFFECT_UNKNOWN');
    const reopened = live(t, mock, { dir });
    await reopened.minutesWorker.idle();
    assert.equal(reopened.minutesStore.get(id).status, 'unknown');
    assert.equal(mock.list('drive').length, 1);
    assert.equal(mock.list('minutes').length, 1);
  });

test('contradictory nonzero CLI output with rate_limit on stdout and receipt on stderr goes straight to unknown without retry',
  async t => {
    const mock = fakeLark({
      minutes() {
        throw Object.assign(new Error('LARK_CLI_FAILED'), {
          code: 1,
          stdout: JSON.stringify({ ok: false, error: { subtype: 'rate_limit', code: '99991400' } }),
          stderr: JSON.stringify(receipt(1)),
        });
      },
    });
    const app = live(t, mock);
    const id = await submit(app, synthesize());
    await app.minutesWorker.idle();
    assert.equal(mock.list('minutes').length, 1);
    assert.equal((await get(app, id)).body.status, 'unknown');
    assert.equal(app.minutesStore.segments(id)[0].state, 'unknown');
  });

test('concurrent admission during split cannot exceed minutesMaxWorkBytes with duplicated metadata and pre-roll', async t => {
  const bytes = synthesize();
  // Room for A original + A parts (exact 2x + small slack) + B only if A's overhead wasn't accounted for.
  const bData = Buffer.alloc(bytes.length, 7);
  const maxWork = bytes.length * 3 - 512;
  const mock = fakeLark();
  const app = live(t, mock, {
    config: { ...liveConfig, minutesSegmentMaxSec: 5, minutesMinFreeBytes: 10, minutesMaxWorkBytes: maxWork },
  });
  const entered = Promise.withResolvers(), release = Promise.withResolvers();
  const realCheck = app.minutesStore.checkQuota.bind(app.minutesStore);
  let admittedB;
  t.mock.method(app.minutesStore, 'checkQuota', (reserved, splittingId) => {
    const res = realCheck(reserved, splittingId);
    if (splittingId && !admittedB) {
      admittedB = true;
      entered.resolve();
    }
    return res;
  });
  const idA = await submit(app, bytes, { sourceFileId: 101 });
  await entered.promise;
  // Admit B concurrently while A is about to write its split parts.
  const resB = await v2(app, 'POST', base, meta(bData, { sourceFileId: 102, durationMs: 4000 }));
  await app.minutesWorker.idle();
  if (resB.status === 201) {
    // If B was admitted before A finished, A's live page quota check must refuse exceeding maxWork.
    assert.equal(app.minutesStore.get(idA).errorCode, 'STORAGE_QUOTA_EXCEEDED');
  } else {
    assert.equal(resB.status, 507);
    assert.equal(app.minutesStore.get(idA).status, 'ready');
  }
  const actualBytes = readdirSync(app.minutesStore.dir).reduce(
    (sum, name) => sum + fs.lstatSync(join(app.minutesStore.dir, name)).size, 0);
  assert.ok(actualBytes <= maxWork, `disk bytes ${actualBytes} exceeded maxWork ${maxWork}`);
  release.resolve();
});

test('wrapper exiting early with detached-stdio grandchild still reaps the process group before closing SQLite',
  { skip: process.platform === 'win32', timeout: 15_000 }, async t => {
    const dir = tempDir(t), marker = join(dir, 'early-wrapper-child');
    const grandchild = `
      process.on('SIGTERM', () => {});
      require('node:fs').writeFileSync(process.argv[1], String(process.pid));
      setTimeout(() => process.exit(0), 10000);
    `;
    // Wrapper spawns grandchild with stdio:'ignore', unrefs it, and exits immediately while grandchild keeps running!
    const wrapper = `
      const c = require('node:child_process').spawn(process.execPath, ['-e', process.argv[1], process.argv[2]], { stdio: 'ignore' });
      c.unref();
      setTimeout(() => process.exit(0), 150);
    `;
    const mock = fakeLark({
      minutes: (n, { options }) => runCli(process.execPath, ['-e', wrapper, grandchild, marker], options),
    });
    const app = live(t, mock, { dir, minutesShutdownGraceMs: 2000 });
    const id = await submit(app, synthesize());
    for (let i = 0; i < 400 && !existsSync(marker); i++) await delay(10);
    assert.ok(existsSync(marker));
    const childPid = Number(fs.readFileSync(marker, 'utf8'));
    await app.close();
    let stillAlive = false;
    try { process.kill(childPid, 0); stillAlive = true; } catch (error) { stillAlive = error.code !== 'ESRCH'; }
    assert.equal(stillAlive, false);
    const reopened = live(t, mock, { dir, config: { ...liveConfig, minutesDeliveryEnabled: false } });
    assert.equal(reopened.minutesStore.segments(id)[0].state, 'unknown');
  });
