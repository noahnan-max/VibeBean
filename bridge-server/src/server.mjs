import { createServer } from 'node:http';
import { basename } from 'node:path';
import { authenticate } from './auth.mjs';
import { localTranscriber, probeAudio } from './asr.mjs';
import { CARD_ACTION_LIMIT, CARD_ACTION_PATH, createCardActions } from './card-actions.mjs';
import { BridgeError, errorCode, HOST, MAX_BODY, MAX_JSON, MAX_MINUTES_CHUNK, PORT, validateConfig } from './config.mjs';
import { createDelivery } from './feishu-delivery.mjs';
import { createAdapter, createTodoCandidate } from './frank-adapter.mjs';
import { createMinutesRoutes, isMinutesChunk } from './minutes-routes.mjs';
import { MinutesStore } from './minutes-store.mjs';
import { createMinutesWorker } from './minutes-worker.mjs';
import { redact } from './redact.mjs';
import { deliveryBinding, Store } from './store.mjs';
import { createV2Routes } from './v2-routes.mjs';
import { createWorkbenchClient } from './workbench-client.mjs';
import { createWorker } from './worker.mjs';

function respond(res, status, data) {
  res.writeHead(status, { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' });
  res.end(JSON.stringify(data));
}

async function readBody(req, limit) {
  let length = 0;
  const chunks = [];
  for await (const chunk of req.iterator({ destroyOnReturn: false })) {
    length += chunk.length;
    if (length > limit) throw new BridgeError('REQUEST_TOO_LARGE', 413);
    chunks.push(chunk);
  }
  return Buffer.concat(chunks, length);
}

function metadata(headers, body, now) {
  if (!/^audio\/ogg(?:\s*;.*)?$/i.test(headers['content-type'] ?? ''))
    throw new BridgeError('AUDIO_OGG_REQUIRED', 415);
  if (body.length < 4 || body.toString('latin1', 0, 4) !== 'OggS') throw new BridgeError('INVALID_OGG', 422);
  const recordingId = headers['x-bean-recording-id'];
  const serialHash = headers['x-bean-serial-hash'] ?? null;
  const recorded = headers['x-bean-recorded-at'];
  const duration = headers['x-bean-duration-ms'];
  const mode = headers['x-bean-mode'] ?? 'command';
  const recordedAt = Date.parse(recorded);
  if (!/^[1-9]\d*$/.test(recordingId) || (serialHash !== null && !/^[a-f0-9]{16}$/.test(serialHash)) ||
      !/^\d{4}-\d\d-\d\dT(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d+)?(?:Z|\+00:00)$/.test(recorded) ||
      !Number.isFinite(recordedAt) || new Date(recordedAt).toISOString().slice(0, 10) !== recorded.slice(0, 10) ||
      recordedAt > now + 300_000 || !/^[1-9]\d*$/.test(duration) || !Number.isSafeInteger(Number(duration)) ||
      !['command', 'note'].includes(mode)) throw new BridgeError('INVALID_RECORDING_METADATA', 400);
  return { recordingId, serialHash, recordedAt, reportedMs: Number(duration), mode };
}

function publicCommand(row) {
  if (!row) throw new BridgeError('COMMAND_NOT_FOUND', 404);
  const { commandId, status, mode, durationMs, transcriptPreview, replyPreview, riskLevel, errorCode } = row;
  return { ok: true, commandId, status, mode, durationMs, transcriptPreview, replyPreview, riskLevel, errorCode,
    audioSha256: row.audioSha256,
    createdAt: new Date(row.createdAt).toISOString(), updatedAt: new Date(row.updatedAt).toISOString() };
}

export function createBridge({ dir, config: input, probe = probeAudio, transcribe, voice = {}, workbench = {}, projector,
  settleMs, retryDelaysMs, patchRecoveryDelayMs = 60_000, freeDiskBytes, minutesRetryDelaysMs, minutesShutdownGraceMs,
  runLark, now = Date.now, log = code => console.error(JSON.stringify({ error: code })) }) {
  const config = validateConfig(input);
  const currentBinding = deliveryBinding(config);
  const devices = new Map(config.devices.map(d => [d.deviceId, d.deviceSecret]));
  const secrets = [...devices.values(), voice.transportSecret, voice.voiceBridgeSecret];
  if (config.localDesktopToken && secrets.includes(config.localDesktopToken)) throw new BridgeError('INVALID_CONFIG');
  if (config.localDesktopToken) secrets.push(config.localDesktopToken);
  const maxAgeMs = config.maxCommandAgeSeconds * 1000;
  const adapter = createAdapter(config, { ...voice, now });
  const store = new Store(dir, now);
  let deliver, minutesStore, minutesWorker, minutesRoutes;
  try {
    store.syncDevices(config.devices, currentBinding);
    if (config.adapter !== 'dry_run') deliver = createDelivery(config, store, runLark, secrets);
  } catch (error) {
    store.close();
    throw error;
  }
  function startMinutes() {
    if (!config.minutesUploadEnabled) return;
    try {
      minutesStore = new MinutesStore(dir, { config, now, freeDiskBytes });
      minutesStore.recover(currentBinding);
      minutesWorker = createMinutesWorker({ config, store: minutesStore, currentBinding, deliver, runLark,
        retryDelaysMs: minutesRetryDelaysMs, shutdownGraceMs: minutesShutdownGraceMs, log });
      minutesRoutes = createMinutesRoutes({ store: minutesStore, worker: minutesWorker, currentBinding });
    } catch {
      try { minutesStore?.close(); } catch { /* The independent bridge must remain available. */ }
      minutesStore = undefined;
      minutesWorker = undefined;
      log('MINUTES_STORE_UNAVAILABLE');
    }
  }
  const routes = createV2Routes({ config, devices, store, now, secrets, projector, adapter,
    getMinutesRoutes: () => minutesRoutes,
    createTodoCandidate: createTodoCandidate(config, { ...voice, now }),
    workbench: createWorkbenchClient(config, { ...workbench, now }) });
  const recognize = transcribe ?? localTranscriber(config);
  async function transcribeAndStage(input) {
    const result = await recognize(input);
    if (!input.signal.aborted && typeof result?.text === 'string' && result.text.length <= 100_000)
      store.stagedTranscript = { audioName: basename(input.path), text: redact(result.text, secrets) };
    return result;
  }
  const cardActions = createCardActions({ config, devices, transportSecret: voice.transportSecret, store,
    currentBinding, adapter, deliver, secrets, now, log, settleMs, retryDelaysMs, schedulePatchRecovery });
  const worker = createWorker({ config, store, transcribe: transcribeAndStage, adapter,
    deliver, secrets, currentBinding, maxAgeMs, log, settleMs, retryDelaysMs,
    recoverCardPatch: cardActions.recoverCardPatch, schedulePatchRecovery });
  const pending = new Map();

  async function upload(key, meta, body) {
    const id = key.deviceId + ':' + key.commandId;
    let row = store.get(key);
    let duplicate = true;
    if (!row) {
      if (pending.has(id)) {
        await pending.get(id);
        row = store.get(key);
      } else {
        duplicate = false;
        const admission = store.receive({ ...key, ...meta, deliveryBinding: currentBinding }, body, probe, maxAgeMs);
        pending.set(id, admission);
        try { row = await admission; } finally { pending.delete(id); }
      }
    }
    if (row.audioSha256 !== key.audioSha256) throw new BridgeError('COMMAND_AUDIO_CONFLICT', 409);
    if (!duplicate && row.status === 'queued') worker.wake();
    return { ok: true, commandId: row.commandId, duplicate, status: row.status, audioSha256: row.audioSha256 };
  }

  async function handle(req, res) {
    try {
      const { method, headers } = req;
      const path = req.url.split('?', 1)[0];
      const isCardAction = method === 'POST' && req.url === CARD_ACTION_PATH;
      const v2 = !isCardAction && (path.startsWith('/v2/') || path.startsWith('/local/desktop/'));
      const minutes = path.startsWith('/v2/minutes/');
      const binary = isMinutesChunk(method, path);
      const limit = isCardAction ? CARD_ACTION_LIMIT : binary ? MAX_MINUTES_CHUNK : v2 ? MAX_JSON : MAX_BODY;
      if (isCardAction) cardActions.checkHeaders(headers);
      else if (headers.origin !== undefined || (v2 && headers.trailer?.split(',').some(h => h.trim().toLowerCase() === 'origin')))
        throw new BridgeError('BROWSER_ORIGIN_NOT_ALLOWED', 403);
      if (minutes && !config.minutesUploadEnabled) throw new BridgeError('MINUTES_DISABLED', 503);
      if (minutes && (!minutesStore || closing)) throw new BridgeError('MINUTES_UNAVAILABLE', 503);
      if (Number(headers['content-length']) > limit) throw new BridgeError('REQUEST_TOO_LARGE', 413);
      if (Object.entries(req.headersDistinct).some(([k, v]) =>
        (k.startsWith('x-bean-') || k === 'content-type') && v.length !== 1))
        throw new BridgeError('DUPLICATE_HEADER', 400);
      if (binary && headers['content-type']?.toLowerCase() !== 'application/octet-stream')
        throw new BridgeError('OCTET_STREAM_REQUIRED', 415);
      if (req.headers.expect?.toLowerCase() === '100-continue') res.writeContinue();
      const body = await readBody(req, limit);
      if (isCardAction) return respond(res, 200, cardActions.handle(headers, body, req.trailers));
      if (req.trailers.origin !== undefined) throw new BridgeError('BROWSER_ORIGIN_NOT_ALLOWED', 403);
      if (v2 && Object.keys(req.trailers).some(k => k.startsWith('x-bean-') || k === 'content-type'))
        throw new BridgeError('DUPLICATE_HEADER', 400);
      if (v2) {
        const result = await routes(req, body);
        return minutes ? respond(res, result.status, result.body) : respond(res, 200, result);
      }
      if (path === '/health' && method === 'GET') {
        return respond(res, 200, { status: 'running', service: 'frank-bean-bridge',
          adapter: config.adapter, queue: store.counts() });
      }
      if (!path.startsWith('/v1/')) throw new BridgeError('NOT_FOUND', 404);
      // Existing V1 keys and six-line signatures stay intact. Only paired devices need a dynamic lookup.
      const v1Devices = devices.has(headers['x-bean-device-id']) ? devices : {
        get(id) {
          if (typeof id !== 'string') return;
          const grant = store.deviceGrant(id, devices);
          if (grant?.scopes.includes('dispatch_voice')) return grant.deviceSecret;
        },
      };
      const auth = authenticate({ method, path, headers, body }, v1Devices, store, now());
      const match = /^\/v1\/commands\/([0-9a-fA-F-]{16,64})(?:\/(audio|cancel))?$/.exec(path);
      if (!match) throw new BridgeError('NOT_FOUND', 404);
      const [, commandId, action] = match;
      const key = { ...auth, commandId };
      if (action === 'audio' && method === 'PUT') {
        const result = await upload(key, metadata(headers, body, now()), body);
        return respond(res, result.duplicate ? 200 : 202, result);
      }
      if (body.length) throw new BridgeError('EMPTY_BODY_REQUIRED', 400);
      if (!action && method === 'GET') return respond(res, 200, publicCommand(store.get(key)));
      if (action === 'cancel' && method === 'POST') {
        const status = worker.cancel(key);
        return respond(res, 200, { ok: true, commandId, status, cancelled: status === 'cancelled' });
      }
      throw new BridgeError('METHOD_NOT_ALLOWED', 405);
    } catch (error) {
      if (!req.complete) {
        res.setHeader('connection', 'close');
        req.resume();
      }
      if (!(error instanceof BridgeError)) log(errorCode(error));
      if (error instanceof BridgeError && error.code === 'INCOMPLETE_UPLOAD')
        return respond(res, 409, { ok: false, error: error.code, missingRanges: error.missingRanges });
      if (error instanceof BridgeError && error.status === 409 && Object.hasOwn(error, 'item'))
        return respond(res, 409, { ok: false, error: error.code, item: error.item });
      respond(res, error instanceof BridgeError ? error.status : 500, { error: errorCode(error) });
    }
  }

  const server = createServer({ requestTimeout: 60_000, headersTimeout: 15_000 }, handle);
  server.on('checkContinue', handle);
  let timer, patchTimer, closing;
  function recoverPatches() {
    cardActions.recoverPendingPatches().catch(() => {
      log('CARD_PATCH_RECOVERY_FAILED');
      schedulePatchRecovery();
    });
  }
  function schedulePatchRecovery() {
    if (closing || patchTimer) return;
    patchTimer = setTimeout(() => {
      patchTimer = undefined;
      recoverPatches();
    }, patchRecoveryDelayMs).unref();
  }
  function maintain() {
    try {
      if (store.cleanup(cardActions.activeKeys()).skipped) log('AUDIO_CLEANUP_SKIPPED');
    } catch { log('CLEANUP_FAILED'); }
    try {
      if (minutesStore && minutesStore.cleanup(minutesWorker.activeIds()).skipped) log('MINUTES_CLEANUP_SKIPPED');
    } catch { log('MINUTES_CLEANUP_FAILED'); }
    minutesWorker?.wake();
    recoverPatches();
  }
  function start() {
    if (timer) return;
    store.recover(currentBinding);
    // Recover in-flight effects only after this instance has acquired the listener.
    startMinutes();
    maintain();
    timer = setInterval(maintain, 3_600_000).unref();
    worker.wake();
  }
  async function shutdown() {
    clearInterval(timer);
    clearTimeout(patchTimer);
    const cardsClosed = cardActions.close();
    const minutesStopped = minutesWorker?.stop();
    if (server.listening) await new Promise(resolve => server.close(resolve));
    await Promise.allSettled(pending.values());
    await Promise.all([worker.stop(), minutesStopped, minutesStore?.flushWrites(), cardsClosed]);
    minutesStore?.close();
    store.close();
  }
  return {
    server, store, worker, cardActions, start,
    get minutesStore() { return minutesStore; },
    get minutesWorker() { return minutesWorker; },
    listen() {
      return new Promise((resolve, reject) => {
        server.once('error', reject);
        server.listen(PORT, HOST, () => {
          try { start(); resolve(server.address()); } catch (error) { reject(error); }
        });
      });
    },
    close() { return closing ??= shutdown(); },
  };
}
