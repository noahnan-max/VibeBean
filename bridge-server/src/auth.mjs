import { createHash, createHmac, timingSafeEqual } from 'node:crypto';
import { BridgeError, DEVICE_ID, HASH } from './config.mjs';

export const sha256 = bytes => createHash('sha256').update(bytes).digest('hex');

export function canonicalString({ method, path, timestamp, nonce, deviceId, bodySha256 }) {
  return [method.toUpperCase(), path.split('?', 1)[0], timestamp, nonce, deviceId, bodySha256].join('\n');
}

export function signRequest(deviceSecret, fields) {
  return createHmac('sha256', Buffer.from(deviceSecret, 'utf8'))
    .update(canonicalString(fields), 'utf8').digest('hex');
}

const equalHex = (a, b) => timingSafeEqual(Buffer.from(a, 'hex'), Buffer.from(b, 'hex'));

export function authenticate({ method, path, headers, body }, devices, store, now = Date.now()) {
  const deviceId = headers['x-bean-device-id'];
  const timestamp = headers['x-bean-timestamp'];
  const nonce = headers['x-bean-nonce'];
  const bodySha256 = headers['x-bean-body-sha256'];
  const signature = headers['x-bean-signature'];
  const secret = devices.get(deviceId);
  if (![deviceId, timestamp, nonce, bodySha256, signature].every(v => typeof v === 'string') ||
      !DEVICE_ID.test(deviceId) || !secret || !/^\d{13}$/.test(timestamp) ||
      Math.abs(now - Number(timestamp)) > 300_000 || !/^[a-zA-Z0-9-]{16,64}$/.test(nonce) ||
      !HASH.test(signature) || !HASH.test(bodySha256) ||
      !equalHex(signature, signRequest(secret, { method, path, timestamp, nonce, deviceId, bodySha256 })) ||
      !equalHex(bodySha256, sha256(body))) {
    throw new BridgeError('UNVERIFIED_DEVICE', 401);
  }
  if (!store.useNonce(deviceId, nonce, now)) throw new BridgeError('NONCE_REPLAY', 409);
  return { deviceId, audioSha256: bodySha256 };
}

// The V1 path (above) deliberately drops the query. V2 signs its RFC 3986 representation.
const encode = value => encodeURIComponent(value).replace(/[!'()*]/g,
  c => '%' + c.charCodeAt(0).toString(16).toUpperCase());
const compare = (a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b));

export function pathWithSortedQuery(path) {
  const separator = path.indexOf('?');
  if (separator < 0) return path;
  const route = path.slice(0, separator);
  try {
    const entries = path.slice(separator + 1).split('&').filter(Boolean).map(field => {
      const pos = field.indexOf('=');
      return pos < 0 ? [decodeURIComponent(field), ''] :
        [decodeURIComponent(field.slice(0, pos)), decodeURIComponent(field.slice(pos + 1))];
    });
    entries.sort(([a, b], [c, d]) => compare(a, c) || compare(b, d));
    const query = entries.map(([k, v]) => encode(k) + '=' + encode(v)).join('&');
    return query ? route + '?' + query : route;
  } catch {
    throw new BridgeError('INVALID_QUERY', 400);
  }
}

export function canonicalStringV2({ method, path, timestamp, nonce, deviceId, bodySha256 }) {
  return ['v2', method.toUpperCase(), pathWithSortedQuery(path), timestamp, nonce, deviceId, bodySha256].join('\n');
}

export function signRequestV2(deviceSecret, fields) {
  return createHmac('sha256', Buffer.from(deviceSecret, 'utf8'))
    .update(canonicalStringV2(fields), 'utf8').digest('hex');
}

export function authenticateV2({ method, path, headers, body }, devices, store, now = Date.now(), scope = 'read_work') {
  const deviceId = headers['x-bean-device-id'];
  const timestamp = headers['x-bean-timestamp'];
  const nonce = headers['x-bean-nonce'];
  const bodySha256 = headers['x-bean-body-sha256'];
  const signature = headers['x-bean-signature'];
  if (headers['x-bean-sig-version'] !== 'v2' ||
      ![deviceId, timestamp, nonce, bodySha256, signature].every(v => typeof v === 'string') ||
      !DEVICE_ID.test(deviceId) || !/^\d{13}$/.test(timestamp) || Math.abs(now - Number(timestamp)) > 300_000 ||
      !/^[a-zA-Z0-9-]{16,64}$/.test(nonce) || !HASH.test(signature) || !HASH.test(bodySha256) ||
      !equalHex(bodySha256, sha256(body))) throw new BridgeError('UNVERIFIED_DEVICE', 401);
  const grant = store.deviceGrant(deviceId, devices);
  if (!grant || !equalHex(signature, signRequestV2(grant.deviceSecret,
    { method, path, timestamp, nonce, deviceId, bodySha256 }))) throw new BridgeError('UNVERIFIED_DEVICE', 401);
  if (!grant.scopes.includes(scope)) throw new BridgeError('SCOPE_REQUIRED', 403);
  if (!store.useNonce(deviceId, nonce, now)) throw new BridgeError('NONCE_REPLAY', 409);
  store.touchGrant(deviceId, now);
  return { deviceId, scopes: grant.scopes };
}
