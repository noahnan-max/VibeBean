import { test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { authenticateV2, canonicalStringV2, pathWithSortedQuery, sha256, signRequest, signRequestV2 } from '../src/auth.mjs';
import { redact, validRef } from '../src/redact.mjs';
import { createBridge } from '../src/server.mjs';
import { config, device, fixture, http, now, tempDir } from './helpers.mjs';

const path = '/v2/home';
const body = Buffer.alloc(0);

function headers(overrides = {}, key = device.deviceSecret) {
  const fields = { method: 'GET', path, deviceId: device.deviceId, timestamp: String(now),
    nonce: randomUUID(), bodySha256: sha256(body), ...overrides };
  return { 'x-bean-sig-version': 'v2', 'x-bean-device-id': fields.deviceId, 'x-bean-timestamp': fields.timestamp,
    'x-bean-nonce': fields.nonce, 'x-bean-body-sha256': fields.bodySha256, 'x-bean-signature': signRequestV2(key, fields) };
}

test('frozen seven-line UTF-8 HMAC matches the mobile golden vector byte for byte', () => {
  const secret = '0123456789abcdef'.repeat(4);
  const fields = { method: 'GET', path, timestamp: '1797220000000', nonce: 'nonce-v2-golden-0001',
    deviceId: 'iphone-noah-15', bodySha256: sha256(body) };
  assert.equal(canonicalStringV2(fields),
    'v2\nGET\n/v2/home\n1797220000000\nnonce-v2-golden-0001\niphone-noah-15\ne3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855');
  assert.equal(signRequestV2(secret, fields), '3f4903619c7c837c46f764cfe4dc6318e6b351744c74bca94964865b4117b57a');
  assert.notEqual(signRequest(secret, fields), signRequestV2(secret, fields));
});

test('query signs decoded key then value order, repeated keys and RFC3986 escaping', async t => {
  const bridge = fixture(t);
  const url = path + "?z=&b=%E4%B8%AD&a=z&a=%20&a=*&a=!'()&name=foo%2Bbar&bare&b=a%3Db";
  const normalized = path + '?a=%20&a=%21%27%28%29&a=%2A&a=z&b=a%3Db&b=%E4%B8%AD&bare=&name=foo%2Bbar&z=';
  assert.equal(pathWithSortedQuery(url), normalized);
  assert.equal(pathWithSortedQuery(path + '?'), path);
  const signed = headers({ path: normalized });
  const get = url => http(bridge, 'GET', url, { headers: signed });
  assert.equal((await get(url + '&x=1')).status, 401);
  assert.equal((await get(url)).status, 200);
  assert.equal((await get(normalized)).body.error, 'NONCE_REPLAY');
  assert.equal((await get(path + '?a=%XX')).status, 400);
});

test('V2 requires every header, version, hash, timestamp, nonce and raw body, with persistent nonce replay checks', async t => {
  const bridge = fixture(t);
  const check = (signed, extra = {}) => authenticateV2({ method: 'GET', path, headers: signed, body, ...extra },
    new Map([[device.deviceId, device.deviceSecret]]), bridge.store, now);
  const original = headers();
  for (const key of Object.keys(original)) {
    const copy = { ...original };
    delete copy[key];
    assert.throws(() => check(copy), /UNVERIFIED_DEVICE/);
  }
  for (const timestamp of [String(now + 300_000), String(now - 300_000)])
    assert.deepEqual(check(headers({ timestamp })).scopes, ['read_work', 'dispatch_voice', 'operate_tasks']);
  for (const invalid of [{ timestamp: '1' }, { timestamp: String(now - 300001) }, { timestamp: String(now + 300001) },
    { nonce: 'short' }, { nonce: 'a'.repeat(65) }, { nonce: '_'.repeat(16) }, { bodySha256: sha256(body).toUpperCase() },
    { deviceId: 'invalid@device' }, { deviceId: 'unpaired-device' }])
    assert.throws(() => check(headers(invalid)), /UNVERIFIED_DEVICE/);
  assert.throws(() => check({ ...original, 'x-bean-sig-version': 'v1' }), /UNVERIFIED_DEVICE/);
  assert.throws(() => check(original, { body: Buffer.from('{}') }), /UNVERIFIED_DEVICE/);
  assert.throws(() => check(original, { method: 'POST' }), /UNVERIFIED_DEVICE/);
  assert.throws(() => check(original, { path: '/v2/items/search' }), /UNVERIFIED_DEVICE/);
  assert.equal(check(original).deviceId, device.deviceId);
  assert.throws(() => check(original), /NONCE_REPLAY/);
});

test('config grants honor explicit scopes, key rotation, removal and persistent revocation', async t => {
  const dir = tempDir(t);
  const open = devices => createBridge({ dir, config: { ...config, devices }, now: () => now });
  const get = (bridge, key) => http(bridge, 'GET', path, { headers: headers({}, key) });
  let bridge = open([{ ...device, scopes: ['dispatch_voice'] }]);
  try {
    assert.equal((await get(bridge)).status, 403);
    bridge.store.db.prepare("UPDATE device_grants SET scopesJson='not-json'").run();
    assert.equal((await get(bridge)).status, 401);
  } finally { await bridge.close(); }
  const replacement = { ...device, deviceSecret: 'f'.repeat(64), scopes: ['read_work', 'operate_tasks'] };
  bridge = open([replacement]);
  try {
    assert.equal((await get(bridge)).status, 401);
    assert.equal((await get(bridge, replacement.deviceSecret)).status, 200);
    const grant = bridge.store.db.prepare('SELECT * FROM device_grants').get();
    assert.equal(grant.keyHash, sha256(replacement.deviceSecret));
    assert.equal(grant.lastSeenAt, now);
    bridge.store.db.prepare("UPDATE device_grants SET status='revoked'").run();
  } finally { await bridge.close(); }
  bridge = open([replacement]);
  try {
    assert.equal((await get(bridge, replacement.deviceSecret)).status, 401);
    bridge.store.db.prepare("UPDATE device_grants SET status='active',revokedAt=?").run(now);
    assert.equal((await get(bridge, replacement.deviceSecret)).status, 401);
    bridge.store.db.prepare('UPDATE device_grants SET revokedAt=NULL').run();
  } finally { await bridge.close(); }
  bridge = open([{ ...device, deviceId: 'other-device' }]);
  try { assert.equal((await get(bridge, replacement.deviceSecret)).status, 401); }
  finally { await bridge.close(); }
});

test('redaction removes identifiers, secrets, cookies, paths, tracking payloads and personas before clipping', () => {
  const attacks = [
    'ou_xy oc_p om_- cli_0 Ou_123', 'o\u200bu_test', 'Bearer PA55', 'sk-ab12 ghp_TEST',
    'deviceSecret=oops transportSecret:another voiceBridgeSecret="yours"', 'Authorization: Bearer TOPKEY',
    '/Users/example/Work space/test', 'file:///a/b/c', '/private/tmp/sensitive', '%2FUsers%2Fx',
    'Drucker Buffett Linus Clara Orson 负责搭档', 'cookie: a=b; red=blue', '密码：doNotShow',
    '同事原话：private raw words', 'form_data={"hidden":"thing"}', 'approval_tokens data',
    'abcdefab'.repeat(8), 'demo-known-key', 'https://user:pass@example.com',
  ];
  for (const attack of attacks) {
    const output = redact('正常 ' + attack + '。结尾', ['demo-known-key']);
    assert.match(output, /^正常 /);
    assert.doesNotMatch(output, /ou_|oc_|om_|cli_|Bearer|PA55|sk-|ghp_|secret|oops|another|yours|TOPKEY|Users|Work space|file:|private|Drucker|Buffett|Linus|Clara|Orson|负责搭档|red=blue|doNotShow|raw words|thing|approval_tokens|abcdefab|demo-known-key|user:pass/i);
  }
  assert.equal(validRef('cm:ou_bad'), false);
  assert.equal(validRef('cm:commitment_' + 'a'.repeat(32)), true);
  assert.equal(redact('甲乙🟢丁', [], 3), '甲乙🟢');
  assert.equal(redact('先看 /Users/demo/Work space/test 接着处理'), '先看 〔已隐藏〕 接着处理');
  assert.equal(redact('Z'.repeat(100000)).length, 100000);
});
