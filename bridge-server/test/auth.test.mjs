import { test } from 'node:test';
import assert from 'node:assert/strict';
import { authenticate, canonicalString, sha256, signRequest } from '../src/auth.mjs';
import { Store } from '../src/store.mjs';
import { audio, fixture, http, now, path, recording, signed, signatureHeaders, tempDir, upload } from './helpers.mjs';

test('iOS / Node HMAC-SHA256 exact six-line golden vector with a UTF-8 key', () => {
  const deviceSecret = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
  const body = Buffer.from('OggS-test-payload', 'utf8');
  const bodySha256 = '06dd43d08b8cecc97a00d99290fbc8c18e2632df12d6c979af64bf863bb484f0';
  const fields = { method: 'PUT', path: '/v1/commands/11111111-2222-4333-8444-555555555555/audio',
    timestamp: '1797214000000', nonce: 'nonce-1234567890abcdef', deviceId: 'iphone-noah-15', bodySha256 };
  assert.equal(sha256(body), bodySha256);
  assert.equal(sha256(Buffer.alloc(0)), 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855');
  assert.equal(canonicalString(fields).split('\n').length, 6);
  assert.equal(signRequest(deviceSecret, fields), '3c419ae66a9495a59f4189a1a431a8c1b4548b9ccbb0afae77164c65920b3b31');
  assert.equal(signRequest(deviceSecret, { ...fields, method: 'put', path: fields.path + '?x=1' }),
    signRequest(deviceSecret, fields));
});

test('authentication window includes both boundaries, rejects malformed headers and cross-route signatures', async t => {
  const bridge = fixture(t);
  for (const offset of [-300_000, 300_000, 0]) {
    assert.equal((await signed(bridge, 'GET', path, { auth: { timestamp: String(now + offset) } })).status, 404);
  }
  for (const auth of [{ timestamp: String(now - 300001) }, { timestamp: String(now + 300001) },
    { timestamp: '1' }, { deviceId: 'not-registered' }, { nonce: 'short' },
    { nonce: '_'.repeat(25) }, { nonce: 'a'.repeat(65) }]) {
    assert.equal((await signed(bridge, 'GET', path, { auth })).status, 401);
  }
  const headers = signatureHeaders('GET', path);
  for (const field of Object.keys(headers)) {
    const missing = { ...headers };
    delete missing[field];
    assert.equal((await http(bridge, 'GET', path, { headers: missing })).status, 401);
  }
  assert.equal((await http(bridge, 'POST', path + '/cancel', { headers })).status, 401);
  assert.equal((await http(bridge, 'GET', path + '1', { headers })).status, 401);
  assert.equal((await signed(bridge, 'GET', path, { headers: { 'x-bean-signature': 'X'.repeat(64) } })).status, 401);
  assert.equal((await http(bridge, 'GET', path + '?test=1', { headers })).status, 404);
  assert.deepEqual(await http(bridge, 'GET', path, { headers }), { status: 409, body: { error: 'NONCE_REPLAY' } });
});

test('nonce persists across reopening SQLite, expires after ten minutes and is scoped to a device', t => {
  const dir = tempDir(t);
  const store = new Store(dir);
  const nonce = 'same-nonce-1234567890';
  assert.ok(store.useNonce('phone', nonce, now));
  store.close();
  const reopened = new Store(dir);
  try {
    assert.equal(reopened.useNonce('phone', nonce, now + 599_999), false);
    assert.ok(reopened.useNonce('phone-2', nonce, now + 599_999));
    assert.ok(reopened.useNonce('phone', nonce, now + 600_000));
  } finally { reopened.close(); }
});

test('bad signature and body tampering cannot consume a valid nonce or enqueue a command', async t => {
  const bridge = fixture(t);
  const url = path + '/audio';
  const headers = { ...recording, ...signatureHeaders('PUT', url, audio) };
  const altered = Buffer.concat([audio, Buffer.from('!')]);
  assert.equal((await http(bridge, 'PUT', url, { headers, body: altered })).status, 401);
  assert.equal((await http(bridge, 'PUT', url, {
    headers: { ...headers, 'x-bean-signature': '0'.repeat(64) }, body: audio,
  })).status, 401);
  assert.equal(bridge.store.db.prepare('SELECT COUNT(*) n FROM commands').get().n, 0);
  assert.equal((await http(bridge, 'PUT', url, { headers, body: audio })).status, 202);
  assert.equal((await http(bridge, 'PUT', url, { headers, body: audio })).body.error, 'NONCE_REPLAY');
  assert.throws(() => authenticate({ method: 'GET', path, headers: {}, body: audio }, new Map(), bridge.store, now),
    /UNVERIFIED_DEVICE/);
});

test('Origin is forbidden even when empty, before auth, including health and cancel', async t => {
  const bridge = fixture(t);
  for (const [method, url] of [['GET', '/health'], ['GET', path], ['POST', path + '/cancel']]) {
    assert.deepEqual(await http(bridge, method, url, { headers: { Origin: '' } }),
      { status: 403, body: { error: 'BROWSER_ORIGIN_NOT_ALLOWED' } });
  }
  assert.equal((await upload(bridge, undefined, { headers: { Origin: 'null' } })).status, 403);
});
