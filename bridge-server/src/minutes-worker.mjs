import { lstatSync } from 'node:fs';
import { setImmediate } from 'node:timers/promises';
import { sha256 } from './auth.mjs';
import { assertPrivateFile, BridgeError, errorCode } from './config.mjs';
import { buildMinutesCard, isMinutesLink, minutesTime } from './feishu-card.mjs';
import { isMessageId, runLark as executeLark } from './feishu-delivery.mjs';
import { checkSegment, removeParts, splitOggLossless, verifyAssembledOgg } from './minutes-media.mjs';

const UNKNOWN = 'MINUTES_EFFECT_UNKNOWN';
const QUOTA = 'MINUTES_QUOTA_EXCEEDED';
const token = value => typeof value === 'string' && /^[a-zA-Z0-9_-]{1,512}$/.test(value);
const created = p => p.state === 'minutes_created' || p.state === 'minutes_ready';

function refusal(result) {
  if (result?.ok !== false || [result, result.data].some(data =>
    data && ['minute_url', 'minute_token', 'file_token'].some(key => Object.hasOwn(data, key)))) return 'unknown';
  const error = result?.error;
  const codes = [result.code, result.errorCode, error?.code, error?.type, error?.subtype, error?.api_code,
    result.data?.code, error?.details?.code,
    typeof error === 'string' ? error : null].filter(Boolean).map(c => String(c).toLowerCase());
  if (codes.some(c => c === '2091008' || c === 'quota_exceeded') ||
      /\b(?:2091008|quota_exceeded)\b/i.test(error?.message ?? result?.message ?? '')) return 'quota';
  // Only a definitive rejection permits another chargeable request. Network/process errors never qualify.
  if (codes.some(c => ['429', '99991400', 'rate_limit', 'rate_limited', 'too_many_requests'].includes(c)))
    return 'retry';
  if (codes.some(c => ['invalid_argument', 'permission_denied', 'forbidden', 'invalid_file_token'].includes(c)))
    return 'failed';
  return 'unknown';
}

const receiptHint = /(?:"(?:minute_url|minute_token|file_token)"|\b(?:minute_url|minute_token|file_token)\b)/i;

function cliError(error) {
  // lark-cli may print a structured API rejection and exit nonzero.
  if (error?.signal || error?.killed || error?.name === 'AbortError') return null;
  if (!Number.isInteger(error?.code)) return null;
  let refusalObj = null;
  for (const output of [error.stdout, error.stderr]) {
    if (typeof output !== 'string' || !output.trim()) continue;
    if (receiptHint.test(output)) return null;
    try {
      const parsed = JSON.parse(output);
      if (parsed?.ok !== false || refusalObj) return null;
      refusalObj = parsed;
    } catch { /* No authoritative JSON on this stream. */ }
  }
  return refusalObj;
}

export function createMinutesWorker({ config, store, currentBinding, deliver, runLark = executeLark,
  retryDelaysMs = [1000, 5000, 30_000], shutdownGraceMs = 8000, log }) {
  const localOnly = config.adapter === 'dry_run' || !config.minutesDeliveryEnabled;
  let active, running, retryTimer, retryAt;
  let requested = false, stopping = false;

  function bound(id) {
    const row = store.get(id);
    return row?.ownerScope === currentBinding ? row : null;
  }

  function schedule(at) {
    if (stopping) return;
    if (at <= store.now()) { requested = true; return; }
    if (retryTimer && retryAt <= at) return;
    clearTimeout(retryTimer);
    retryAt = at;
    retryTimer = setTimeout(() => {
      retryTimer = undefined;
      wake();
    }, Math.max(0, at - store.now())).unref();
  }

  async function verify(row, signal) {
    const { id } = row;
    try {
      const path = store.audioPath(row);
      assertPrivateFile(lstatSync(path));
      const verified = await verifyAssembledOgg(path, row.audioSha256, row.totalBytes, signal);
      if (signal.aborted || bound(id)?.status !== 'verifying') return;
      const measuredMs = verified.totalSamples / 48;
      const declaredMs = row.declaredDurationMs ?? row.durationMs;
      if (Math.abs(declaredMs - measuredMs) > Math.max(2000, measuredMs * 0.05))
        throw new BridgeError('MINUTES_DURATION_MISMATCH', 422);
      store.recordDuration(row, measuredMs);
      const parts = await splitOggLossless(path, store.dir, id, verified.durationSec, config.minutesSegmentMaxSec, {
        signal,
        verified,
        beforeSplit: ({ partCount, tagsBytes } = {}) => {
          const estimate = Math.max(row.totalBytes,
            row.totalBytes + (partCount ?? 0) * ((tagsBytes ?? 0) + 4096));
          store.setSplitReserve(id, estimate);
          return store.checkQuota(row.totalBytes, id);
        },
        beforePage: bytes => store.checkSplitPage(id, bytes),
      });
      if (signal.aborted || bound(id)?.status !== 'verifying') return;
      const date = minutesTime(row.recordedAt).replace(' ', '_').replace(':', '');
      for (const p of parts) {
        const suffix = parts.length === 1 ? '' : '_第' + p.partNo + '段';
        p.fileName = '录音豆妙记_' + date + suffix + '.ogg';
      }
      store.savePlan(row, parts, localOnly);
    } catch (error) {
      if (!signal.aborted && bound(id)?.status === 'verifying')
        store.finish(id, 'failed', errorCode(error, 'MINUTES_VERIFY_FAILED'));
    } finally {
      store.clearSplitReserve(id);
      if (bound(id)?.status === 'cancelled') removeParts(store.dir, id);
    }
  }

  function card(id) {
    const row = bound(id);
    if (!row) throw new BridgeError('DELIVERY_BINDING_CHANGED');
    const built = buildMinutesCard({ ...row, marks: JSON.parse(row.marksJson), segments: store.segments(id) });
    if (!built) throw new BridgeError('CARD_RENDER_FAILED');
    return built.json;
  }

  async function notify(id, signal) {
    const entry = store.notification(id);
    if (localOnly || stopping || signal.aborted || !bound(id) || entry?.deliveryBinding !== currentBinding ||
        entry.state !== 'pending') return;
    try {
      let json = card(id);
      let messageId = entry.messageId;
      if (messageId === null) {
        messageId = await deliver.sendMinutesCard(id, json, signal, () => {
          if (stopping || !bound(id) || !store.reserveCard(id, currentBinding)) return false;
          active.writing = true;
          return true;
        });
        if (!isMessageId(messageId)) {
          if (active.writing) throw new BridgeError('DELIVERY_UNKNOWN');
          return;
        }
      } else if (entry.lastHash !== sha256(json)) {
        if (!isMessageId(messageId)) throw new BridgeError('INVALID_MESSAGE_ID');
        await deliver.verifyOwnerDM(signal);
        signal.throwIfAborted();
        const latest = store.notification(id);
        if (stopping || latest?.deliveryBinding !== currentBinding || latest.messageId !== messageId ||
            latest.state !== 'pending') return;
        json = card(id);
        active.writing = true;
        await deliver.patchCard(messageId, json, signal);
      }
      store.cardSent(id, messageId, sha256(json));
      if (json !== card(id)) {
        store.queueCard(bound(id));
        wake();
      }
    } catch (error) {
      // An attempted send is never replayed. A read failure or a PATCH can be retried in maintenance.
      if (entry.messageId === null) store.cardUnknown(id);
      log(errorCode(error, 'MINUTES_NOTIFICATION_FAILED'));
    } finally { active.writing = false; }
  }

  function finishPart(row, part, state, fields) {
    store.transaction(() => {
      store.transition(part, state, fields);
      store.settle(row);
    });
  }

  async function verifyUser(signal) {
    try {
      const result = await runLark('lark-cli', ['--profile', config.profile, 'api', 'GET',
        '/open-apis/authen/v1/user_info', '--as', 'user', '--format', 'json'], { signal });
      return result?.ok === true && result.identity === 'user' && result.data?.open_id === config.ownerActorId &&
        result.data?.tenant_key === config.expectedTenantKey;
    } catch { return false; }
  }

  async function submit(row, part, signal, resumed) {
    const drive = part.state === 'pending';
    let args;
    if (drive) {
      let path;
      try {
        path = store.partPath(row, part);
        if (resumed) checkSegment(await verifyAssembledOgg(path, part.sha256, part.byteSize, signal));
      } catch {
        if (stopping || signal.aborted || bound(row.id)?.status !== 'processing') return;
        return finishPart(row, part, 'failed', { errorCode: 'MINUTES_AUDIO_CHANGED' });
      }
      if (stopping || signal.aborted || bound(row.id)?.status !== 'processing') return;
      args = ['drive', '+upload', '--as', 'user', '--file', path, '--name', part.fileName];
    } else {
      if (!token(part.driveFileToken)) return finishPart(row, part, 'unknown', { errorCode: UNKNOWN });
      args = ['minutes', '+upload', '--as', 'user', '--file-token', part.driveFileToken];
    }
    const verified = await verifyUser(signal);
    const current = bound(row.id);
    // No await between this check, the conditional reservation and spawning the write.
    if (stopping || signal.aborted || current?.status !== 'processing' || current.errorCode === 'CANCELLED') return;
    if (!verified) return finishPart(row, part, 'failed', { errorCode: 'MINUTES_OWNER_UNVERIFIED' });
    const state = drive ? 'drive_uploading' : 'minutes_creating';
    const attempts = part.attempts + 1;
    store.transition(part, state, { attempts });
    const reserved = { ...part, state, attempts };
    let result;
    active.writing = true;
    try {
      result = await runLark('lark-cli', ['--profile', config.profile, ...args, '--format', 'json'],
        { signal, timeout: 600_000 });
    } catch (error) { result = cliError(error); }
    finally { active.writing = false; }
    if (signal.aborted) result = null;
    const cancelled = bound(row.id)?.errorCode === 'CANCELLED';
    const data = result?.data;
    if (result?.ok === true && !result.error && !result.errorCode && (!result.code || result.code === '0') &&
        (result.identity === undefined || result.identity === 'user')) {
      if (drive && token(data?.file_token)) {
        if (cancelled) return finishPart(row, reserved, 'failed',
          { driveFileToken: data.file_token, errorCode: 'CANCELLED' });
        store.transition(reserved, 'drive_uploaded', { driveFileToken: data.file_token, attempts: 0 });
        return;
      }
      if (!drive && token(data?.minute_token) && isMinutesLink(data?.minute_url))
        return finishPart(row, reserved, 'minutes_created', { minuteToken: data.minute_token, minuteUrl: data.minute_url });
    }
    const outcome = refusal(result);
    if (outcome === 'unknown') return finishPart(row, reserved, 'unknown', { errorCode: UNKNOWN });
    if (cancelled && outcome === 'retry') return finishPart(row, reserved, 'failed', { errorCode: 'CANCELLED' });
    if (outcome === 'retry' && attempts <= retryDelaysMs.length) {
      const nextRetryAt = store.now() + retryDelaysMs[attempts - 1];
      store.transition(reserved, part.state, { nextRetryAt, errorCode: drive ? 'DRIVE_UPLOAD_RETRY' : 'MINUTES_CREATE_RETRY' });
      return;
    }
    finishPart(row, reserved, 'failed', { errorCode: outcome === 'quota' ? QUOTA :
      drive ? 'DRIVE_UPLOAD_FAILED' : 'MINUTES_CREATE_FAILED' });
  }

  async function processRecording(id, signal) {
    let row = bound(id);
    const resumed = row?.status === 'processing';
    if (row?.status === 'verifying') await verify(row, signal);
    if (localOnly || signal.aborted) return;
    await notify(id, signal);
    while (!stopping && !signal.aborted && (row = bound(id))?.status === 'processing') {
      if (row.errorCode === 'CANCELLED') {
        store.cancel(row);
        await notify(id, signal);
        return;
      }
      const part = store.segments(id).find(p => !created(p) && p.errorCode !== 'CANCELLED');
      if (!part || ['failed', 'unknown'].includes(part.state)) {
        store.transaction(() => store.settle(row));
        await notify(id, signal);
        return;
      }
      if (!['pending', 'drive_uploaded'].includes(part.state)) return;
      if (part.nextRetryAt > store.now()) return schedule(part.nextRetryAt);
      await submit(row, part, signal, resumed);
      await notify(id, signal);
    }
  }

  async function drain() {
    // Defer hashing, probing and all delivery work until the HTTP response can be written.
    await setImmediate();
    while (requested && !stopping) {
      requested = false;
      for (const { id } of store.work(currentBinding)) {
        if (stopping) return;
        active = { id, controller: new AbortController() };
        try { await processRecording(id, active.controller.signal); }
        catch (error) { log(errorCode(error, 'MINUTES_WORK_FAILED')); }
        finally { active = undefined; }
      }
    }
  }

  function wake() {
    if (stopping || !config.minutesUploadEnabled) return;
    requested = true;
    if (running) return;
    running = drain().catch(() => log('MINUTES_WORK_FAILED')).finally(() => {
      running = undefined;
      if (requested) wake();
    });
  }

  return {
    wake,
    activeIds() { return new Set(active ? [active.id] : []); },
    cancel(row) {
      if (active?.id === row.id && row.status === 'verifying') active.controller.abort();
      const result = store.cancel(row);
      if (row.status === 'processing') wake();
      return result;
    },
    async idle() { while (running) await running; },
    async stop() {
      stopping = true;
      clearTimeout(retryTimer);
      const controller = active?.controller;
      let deadline;
      if (active?.writing) deadline = setTimeout(() => controller.abort(), shutdownGraceMs);
      else controller?.abort();
      try { await running; }
      finally { clearTimeout(deadline); }
    },
  };
}
