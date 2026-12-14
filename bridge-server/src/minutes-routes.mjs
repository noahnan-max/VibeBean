import { BridgeError, MAX_MINUTES_CHUNK } from './config.mjs';

const recordingId = /^[0-9a-fA-F-]{16,64}$/;
const chunkPath = /^\/v2\/minutes\/uploads\/([0-9a-fA-F-]{16,64})\/chunks\/(0|[1-9]\d*)$/;
const uploadPath = /^\/v2\/minutes\/uploads\/([0-9a-fA-F-]{16,64})(\/complete)?$/;
const cancelPath = /^\/v2\/minutes\/recordings\/([0-9a-fA-F-]{16,64})\/cancel$/;
const positive = n => Number.isSafeInteger(n) && n > 0;
const invalid = () => { throw new BridgeError('INVALID_RECORDING_METADATA', 400); };

export const isMinutesChunk = (method, path) => method === 'PUT' && chunkPath.test(path);

function metadata(data) {
  const { id = data.recordingId, recorderRef, sourceFileId, recordedAt, durationMs, totalBytes,
    chunkSize, chunkCount, audioSha256, destination } = data;
  if (destination !== 'feishu_minutes' || typeof id !== 'string' || !recordingId.test(id) ||
      (data.recordingId !== undefined && data.recordingId !== id) ||
      typeof recorderRef !== 'string' || !/^[a-f0-9]{16,64}$/.test(recorderRef) ||
      !positive(sourceFileId) || !Number.isSafeInteger(recordedAt) || !Number.isFinite(new Date(recordedAt).getTime()) ||
      !positive(durationMs) || !positive(totalBytes) || !positive(chunkSize) || chunkSize > MAX_MINUTES_CHUNK ||
      (chunkCount !== undefined && chunkCount !== Math.ceil(totalBytes / chunkSize)) ||
      typeof audioSha256 !== 'string' || !/^[a-f0-9]{64}$/i.test(audioSha256)) invalid();
  const entries = ['marks', 'marksMs', 'marksJson'].filter(k => Object.hasOwn(data, k));
  if (entries.length > 1) invalid();
  let marks = entries.length ? data[entries[0]] : [];
  if (typeof data.marksJson === 'string') {
    try { marks = JSON.parse(data.marksJson); } catch { invalid(); }
  }
  if (!Array.isArray(marks) || marks.length > 2000 ||
      marks.some(ms => !Number.isSafeInteger(ms) || ms < 0 || ms > durationMs)) invalid();
  return { id, recorderRef, sourceFileId, recordedAt, durationMs, totalBytes, chunkSize,
    audioSha256: audioSha256.toLowerCase(), marks };
}

export function createMinutesRoutes({ store, worker, currentBinding }) {
  function owned(id) {
    const row = store.get(id);
    if (!row || row.ownerScope !== currentBinding) throw new BridgeError('RECORDING_NOT_FOUND', 404);
    return row;
  }

  function progress(row) {
    const { id, status, chunkSize, chunkCount } = row;
    return { ok: true, recordingId: id, status, chunkSize, chunkCount, ...store.progress(row) };
  }

  return async ({ method, path, headers, body, data, deviceId }) => {
    if (method === 'POST' && path === '/v2/minutes/uploads') {
      const { row, created } = store.begin(currentBinding, deviceId, metadata(data));
      return { status: created ? 201 : 200, body: progress(row) };
    }
    const chunk = method === 'PUT' && chunkPath.exec(path);
    if (chunk) {
      const row = owned(chunk[1]);
      const chunkIndex = Number(chunk[2]);
      // authenticateV2 has already matched this signed digest against the exact bytes.
      const duplicate = await store.writeChunk(row, chunkIndex, body, headers['x-bean-body-sha256']);
      return { status: 200, body: { ok: true, recordingId: row.id, chunkIndex, duplicate } };
    }
    const upload = uploadPath.exec(path);
    if (method === 'GET' && upload && !upload[2]) {
      const row = owned(upload[1]);
      const segments = store.segments(row.id).map(({ partNo, startSec, endSec, durationMs, state, errorCode,
        minuteUrl, minuteToken }) => ({ partNo, startSec, endSec, durationMs, state, errorCode, minuteUrl, minuteToken }));
      return { status: 200, body: { ...progress(row), errorCode: row.errorCode, segmentCount: row.segmentCount, segments } };
    }
    if (method === 'POST' && upload?.[2]) {
      const row = store.complete(owned(upload[1]).id);
      if (row.status === 'verifying' || row.status === 'processing') worker.wake();
      return { status: 202, body: { ok: true, recordingId: row.id, status: row.status } };
    }
    const cancel = method === 'POST' && cancelPath.exec(path);
    if (cancel) {
      const row = worker.cancel(owned(cancel[1]));
      return { status: 200, body: { ok: true, recordingId: row.id, status: row.status } };
    }
    throw new BridgeError('NOT_FOUND', 404);
  };
}
