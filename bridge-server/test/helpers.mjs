import { randomUUID } from 'node:crypto';
import { mkdtempSync, rmSync } from 'node:fs';
import { request } from 'node:http';
import { duplexPair } from 'node:stream';
import { fileURLToPath } from 'node:url';
import { sha256, signRequest, signRequestV2 } from '../src/auth.mjs';
import { createBridge } from '../src/server.mjs';

export const device = { deviceId: 'device-test', deviceSecret: 'b'.repeat(64) };
export const config = { devices: [device], adapter: 'dry_run' };
export const ownerDM = { profile: 'mock-bot', ownerAudienceId: 'oc_testowner', ownerActorId: 'ou_testowner',
  expectedTenantKey: 'tenant-test' };
export const liveConfig = { ...config, adapter: 'voice_bridge', ...ownerDM };
export const audio = Buffer.from('OggS-synthetic-test-audio');
export const now = 1797214000000;
export const command = '11111111-2222-4333-8444-555555555555';
export const path = '/v1/commands/' + command;
export const recording = {
  'content-type': 'audio/ogg', 'x-bean-recording-id': '123', 'x-bean-duration-ms': '2500',
  'x-bean-recorded-at': new Date(now).toISOString(),
};

export function tempDir(t) {
  const dir = mkdtempSync(fileURLToPath(new URL('.test-', import.meta.url)));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  return dir;
}

export function fixture(t, options = {}) {
  let bridge;
  t.after(async () => { if (bridge) await bridge.close(); });
  const dir = options.dir ?? tempDir(t);
  bridge = createBridge({
    dir, config, now: () => now, probe: async () => 2500,
    settleMs: 0, retryDelaysMs: [0, 0, 0],
    transcribe: async () => ({ text: '今天天气怎么样', speechMs: 1800 }),
    runLark: async () => { throw new Error('Unexpected delivery'); },
    ...options,
  });
  bridge.start();
  return bridge;
}

export function signatureHeaders(method, url, body = Buffer.alloc(0), {
  deviceId = device.deviceId, deviceSecret = device.deviceSecret,
  timestamp = String(now), nonce = randomUUID(), bodySha256 = sha256(body),
} = {}) {
  const signature = signRequest(deviceSecret, { method, path: url, timestamp, nonce, deviceId, bodySha256 });
  return { 'x-bean-device-id': deviceId, 'x-bean-timestamp': timestamp, 'x-bean-nonce': nonce,
    'x-bean-body-sha256': bodySha256, 'x-bean-signature': signature };
}

// Exercise node:http framing, request parsing and response handling without opening a TCP port.
export function http(bridge, method, url, { headers = {}, body, chunks } = {}) {
  return new Promise((resolve, reject) => {
    const req = request({
      method, host: '127.0.0.1', path: url, headers: { connection: 'close', ...headers },
      createConnection() {
        const [client, peer] = duplexPair();
        bridge.server.emit('connection', peer);
        return client;
      },
    }, res => {
      const parts = [];
      res.on('data', c => parts.push(c));
      res.on('error', reject);
      res.on('end', () => {
        try {
          resolve({ status: res.statusCode, body: JSON.parse(Buffer.concat(parts).toString()) });
        } catch (error) { reject(error); }
      });
    });
    req.on('error', reject);
    if (chunks) for (const chunk of chunks) req.write(chunk);
    req.end(body);
  });
}

export function signed(bridge, method, url, { body, headers, auth } = {}) {
  return http(bridge, method, url, { body, headers: { ...signatureHeaders(method, url, body, auth), ...headers } });
}

export function v2(bridge, method, url, data, auth = device, time = now) {
  const body = data === undefined ? Buffer.alloc(0) : Buffer.from(JSON.stringify(data));
  const fields = { method, path: url, deviceId: auth.deviceId, timestamp: String(time), nonce: randomUUID(),
    bodySha256: sha256(body) };
  const headers = { 'content-type': 'application/json', 'x-bean-sig-version': 'v2', 'x-bean-device-id': fields.deviceId,
    'x-bean-timestamp': fields.timestamp, 'x-bean-nonce': fields.nonce, 'x-bean-body-sha256': fields.bodySha256,
    'x-bean-signature': signRequestV2(auth.deviceSecret, fields) };
  return http(bridge, method, url, { headers, body });
}

export function upload(bridge, id = command, { body = audio, headers, auth } = {}) {
  return signed(bridge, 'PUT', '/v1/commands/' + id + '/audio',
    { body, headers: { ...recording, ...headers }, auth });
}
