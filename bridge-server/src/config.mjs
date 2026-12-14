import { randomBytes } from 'node:crypto';
import { constants, closeSync, fstatSync, fsyncSync, lstatSync, mkdirSync, openSync,
  readFileSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { isAbsolute, join } from 'node:path';

export const HOST = '127.0.0.1';
export const PORT = 3196;
export const MAX_BODY = 10 * 1024 * 1024;
export const MAX_JSON = 256 * 1024;
export const MAX_MINUTES_CHUNK = 2 * 1024 * 1024;
export const MAX_MINUTES_SEGMENT_SEC = 21_540;
export const DEFAULT_SCOPES = Object.freeze(['read_work', 'dispatch_voice', 'operate_tasks']);
export const DEVICE_SCOPES = DEFAULT_SCOPES;
export const DEVICE_ID = /^[a-zA-Z0-9._-]{3,64}$/;
export const HASH = /^[a-f0-9]{64}$/;
export const INITIAL_PROMPT = 'Frank, VibeBean, GTM, Roadmap, OKR, SKU';
const frankHome = join(homedir(), '.local', 'share', 'frank-dsh');

export class BridgeError extends Error {
  constructor(code, status = 500) {
    super(code);
    this.status = status;
    this.code = code;
  }
}

// Only internal, constant codes cross the process/log boundary.
export function errorCode(error, fallback = 'INTERNAL_ERROR') {
  return error instanceof BridgeError ? error.code : fallback;
}

export function privateDirectory(path) {
  if (!isAbsolute(path)) throw new BridgeError('ABSOLUTE_DIRECTORY_REQUIRED');
  mkdirSync(path, { recursive: true, mode: 0o700 });
  const info = lstatSync(path);
  if (!info.isDirectory() || info.uid !== process.getuid() || (info.mode & 0o777) !== 0o700)
    throw new BridgeError('PRIVATE_DIRECTORY_REQUIRED');
  return path;
}

export function assertPrivateFile(info) {
  if (!info.isFile() || info.nlink !== 1 || info.uid !== process.getuid() || (info.mode & 0o777) !== 0o600)
    throw new BridgeError('PRIVATE_FILE_REQUIRED');
}

export function writePrivateFile(path, data) {
  const fd = openSync(path, 'wx', 0o600);
  try {
    assertPrivateFile(fstatSync(fd));
    writeFileSync(fd, data);
    fsyncSync(fd);
  } finally {
    closeSync(fd);
  }
}

export function readPrivateFile(path, maxBytes = Infinity) {
  const fd = openSync(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  try {
    const info = fstatSync(fd);
    assertPrivateFile(info);
    if (info.size > maxBytes) throw new BridgeError('PRIVATE_FILE_TOO_LARGE');
    return readFileSync(fd);
  } finally {
    closeSync(fd);
  }
}

export function validateOwnerDM({ profile, ownerAudienceId, ownerActorId, expectedTenantKey }) {
  if (typeof profile !== 'string' || !/^[a-zA-Z0-9][a-zA-Z0-9._-]{0,100}$/.test(profile) ||
      typeof ownerAudienceId !== 'string' || !/^oc_[a-zA-Z0-9_-]{3,100}$/.test(ownerAudienceId) ||
      typeof ownerActorId !== 'string' || !/^ou_[a-zA-Z0-9_-]{3,100}$/.test(ownerActorId) ||
      typeof expectedTenantKey !== 'string' || !expectedTenantKey.trim())
    throw new BridgeError('OWNER_DM_CONFIG_REQUIRED');
}

export function validateConfig(input) {
  const config = {
    host: HOST, port: PORT, adapter: 'voice_bridge', feishuUserDmEnabled: false,
    minutesUploadEnabled: true, minutesDeliveryEnabled: true,
    minutesMaxWorkBytes: 8 * 1024 ** 3, minutesMinFreeBytes: 15 * 1024 ** 3, minutesSegmentMaxSec: 19_800,
    maxCommandAgeSeconds: 7200, initialPrompt: INITIAL_PROMPT,
    pythonPath: join(frankHome, 'asr-venv/bin/python'),
    modelPath: join(frankHome, 'models/faster-whisper-base'),
    profile: '', ownerAudienceId: '', ownerActorId: '', expectedTenantKey: '', ...input,
  };
  if (config.host !== HOST || config.port !== PORT) throw new BridgeError('LOOPBACK_REQUIRED');
  if (!['voice_bridge', 'dry_run', 'feishu_user_dm'].includes(config.adapter))
    throw new BridgeError('INVALID_ADAPTER');
  if (config.adapter === 'feishu_user_dm' && config.feishuUserDmEnabled !== true)
    throw new BridgeError('USER_DM_DISABLED');
  if (config.adapter !== 'dry_run') validateOwnerDM(config);
  if (typeof config.minutesUploadEnabled !== 'boolean' || typeof config.minutesDeliveryEnabled !== 'boolean' ||
      config.minutesSegmentMaxSec > MAX_MINUTES_SEGMENT_SEC ||
      [config.minutesMaxWorkBytes, config.minutesMinFreeBytes, config.minutesSegmentMaxSec]
        .some(n => !Number.isSafeInteger(n) || n <= 0)) throw new BridgeError('INVALID_CONFIG');
  if (!Number.isSafeInteger(config.maxCommandAgeSeconds) || config.maxCommandAgeSeconds <= 0 ||
      !isAbsolute(config.modelPath) || !isAbsolute(config.pythonPath) ||
      typeof config.initialPrompt !== 'string' || Buffer.byteLength(config.initialPrompt) > 2048)
    throw new BridgeError('INVALID_CONFIG');
  if (!Array.isArray(config.devices) || !config.devices.length ||
      config.devices.some(d => typeof d?.deviceId !== 'string' || !DEVICE_ID.test(d.deviceId) ||
        typeof d.deviceSecret !== 'string' || !HASH.test(d.deviceSecret) ||
        (d.scopes !== undefined && (!Array.isArray(d.scopes) || d.scopes.some(s => !DEVICE_SCOPES.includes(s))))) ||
      new Set(config.devices.map(d => d.deviceId)).size !== config.devices.length)
    throw new BridgeError('INVALID_DEVICE_CONFIG');
  for (const path of [config.frankStateDir, config.workbenchProxyPath]) {
    if (path != null && (typeof path !== 'string' || !isAbsolute(path))) throw new BridgeError('INVALID_CONFIG');
  }
  if (config.localDesktopToken != null && (typeof config.localDesktopToken !== 'string' ||
      !/^[!-~]{1,512}$/.test(config.localDesktopToken) ||
      config.devices.some(d => d.deviceSecret === config.localDesktopToken)))
    throw new BridgeError('INVALID_CONFIG');
  return config;
}

export function pairingConfig(deviceId, options = {}) {
  const device = { deviceId, deviceSecret: randomBytes(32).toString('hex') };
  const config = validateConfig({ ...options, devices: [device] });
  return { config, pairing: { baseUrl: `http://${HOST}:${PORT}`, ...device } };
}

export function initConfig(dir, deviceId, options) {
  const { config, pairing } = pairingConfig(deviceId, options);
  privateDirectory(dir);
  const files = [['bridge.json', config], ['pairing.json', pairing]];
  if (files.some(([name]) => lstatSync(join(dir, name), { throwIfNoEntry: false })))
    throw new BridgeError('CONFIG_ALREADY_EXISTS');
  for (const [name, value] of files)
    writePrivateFile(join(dir, name), JSON.stringify(value, null, 2) + '\n');
}

export function loadConfig(dir) {
  const data = readPrivateFile(join(privateDirectory(dir), 'bridge.json'));
  const config = JSON.parse(data.toString('utf8'));
  config.workbenchProxyPath ??= process.env.FRANK_BEAN_WORKBENCH_PROXY_PATH;
  return validateConfig(config);
}

// Do not forward Frank signing keys or unrelated service credentials to child processes.
export function childEnv() {
  return { HOME: homedir(), PATH: process.env.PATH, LANG: 'en_US.UTF-8' };
}
