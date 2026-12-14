import { constants, lstatSync, readdirSync, statfsSync, unlinkSync } from 'node:fs';
import { open } from 'node:fs/promises';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { sha256 } from './auth.mjs';
import { assertPrivateFile, BridgeError, MAX_MINUTES_CHUNK, privateDirectory, writePrivateFile } from './config.mjs';
import { partFileName, removeParts } from './minutes-media.mjs';

const DAY = 86_400_000;
const schema = `
  PRAGMA journal_mode=WAL;
  PRAGMA synchronous=FULL;
  PRAGMA foreign_keys=ON;
  PRAGMA busy_timeout=5000;
  CREATE TABLE IF NOT EXISTS minutes_recordings (
    id TEXT PRIMARY KEY, ownerScope TEXT NOT NULL, deviceId TEXT NOT NULL,
    recorderRef TEXT NOT NULL, sourceFileId INTEGER NOT NULL,
    recordedAt INTEGER NOT NULL, durationMs INTEGER NOT NULL, declaredDurationMs INTEGER, totalBytes INTEGER NOT NULL,
    chunkSize INTEGER NOT NULL CHECK(chunkSize BETWEEN 1 AND ${MAX_MINUTES_CHUNK}),
    chunkCount INTEGER NOT NULL, audioSha256 TEXT NOT NULL, marksJson TEXT NOT NULL DEFAULT '[]',
    status TEXT NOT NULL CHECK(status IN ('uploading','verifying','processing','ready','partial',
      'failed','unknown','cancelled')),
    segmentCount INTEGER NOT NULL DEFAULT 0, errorCode TEXT, audioFile TEXT,
    createdAt INTEGER NOT NULL, updatedAt INTEGER NOT NULL,
    UNIQUE(ownerScope, recorderRef, sourceFileId)
  ) STRICT;
  CREATE INDEX IF NOT EXISTS minutes_work ON minutes_recordings(status,updatedAt);
  CREATE TABLE IF NOT EXISTS minutes_chunks (
    recordingId TEXT NOT NULL REFERENCES minutes_recordings(id), chunkIndex INTEGER NOT NULL,
    byteCount INTEGER NOT NULL, sha256 TEXT NOT NULL, receivedAt INTEGER NOT NULL,
    PRIMARY KEY(recordingId,chunkIndex)
  ) STRICT;
  CREATE TABLE IF NOT EXISTS minutes_segments (
    recordingId TEXT NOT NULL REFERENCES minutes_recordings(id), partNo INTEGER NOT NULL,
    startSec REAL NOT NULL, endSec REAL NOT NULL, durationMs INTEGER NOT NULL, byteSize INTEGER NOT NULL,
    sha256 TEXT NOT NULL, fileName TEXT NOT NULL, filePath TEXT, driveFileToken TEXT, minuteToken TEXT, minuteUrl TEXT,
    state TEXT NOT NULL CHECK(state IN ('pending','drive_uploading','drive_uploaded','minutes_creating',
      'minutes_created','minutes_ready','failed','unknown')),
    errorCode TEXT, attempts INTEGER NOT NULL DEFAULT 0, nextRetryAt INTEGER, updatedAt INTEGER NOT NULL,
    PRIMARY KEY(recordingId,partNo)
  ) STRICT;
  CREATE TABLE IF NOT EXISTS minutes_notifications (
    recordingId TEXT PRIMARY KEY REFERENCES minutes_recordings(id), deliveryBinding TEXT NOT NULL,
    messageId TEXT, state TEXT NOT NULL CHECK(state IN ('pending','sending','sent','unknown')),
    lastHash TEXT, updatedAt INTEGER NOT NULL
  ) STRICT;
`;

function freeBytes(dir) {
  const { bavail, bsize } = statfsSync(dir);
  return bavail * bsize;
}

function directoryBytes(dir, copies) {
  let size = 0;
  for (const name of readdirSync(dir)) {
    const path = join(dir, name);
    const info = lstatSync(path);
    size += info.isDirectory() ? directoryBytes(path) : info.size;
    const digest = copies && info.isFile() && /^([a-f0-9]{64})-part-\d{6,}\.ogg$/.exec(name)?.[1];
    if (digest) copies.set(digest, (copies.get(digest) ?? 0) + info.size);
  }
  return size;
}

function conflict() { throw new BridgeError('RECORDING_CONFLICT', 409); }
function quota() { throw new BridgeError('STORAGE_QUOTA_EXCEEDED', 507); }

// Never interpret client identifiers as paths, including on case-insensitive volumes.
const audioName = id => sha256(id) + '.ogg';

export class MinutesStore {
  writes = new Map();
  activeSplits = new Map();
  splitBudget = new Map();
  quotaSeq = 0;

  constructor(dir, { config, now = Date.now, freeDiskBytes = freeBytes }) {
    this.config = config;
    this.now = now;
    this.freeDiskBytes = freeDiskBytes;
    this.dir = privateDirectory(join(privateDirectory(dir), 'minutes'));
    const file = join(dir, 'minutes.sqlite');
    if (!lstatSync(file, { throwIfNoEntry: false })) writePrivateFile(file, '');
    for (const suffix of ['', '-wal', '-shm', '-journal']) {
      const info = lstatSync(file + suffix, { throwIfNoEntry: false });
      if (info) assertPrivateFile(info);
    }
    this.db = new DatabaseSync(file);
    try {
      this.db.exec(schema);
      // Keep the original idempotency check even after replacing durationMs with measured audio time.
      if (!this.db.prepare("SELECT 1 FROM pragma_table_info('minutes_recordings') WHERE name='declaredDurationMs'").get())
        this.db.exec('ALTER TABLE minutes_recordings ADD COLUMN declaredDurationMs INTEGER');
    } catch (error) { this.db.close(); throw error; }
  }

  close() { this.db.close(); }

  transaction(fn) {
    this.db.exec('BEGIN IMMEDIATE');
    try {
      const result = fn();
      this.db.exec('COMMIT');
      return result;
    } catch (error) {
      this.db.exec('ROLLBACK');
      throw error;
    }
  }

  get(id) { return this.db.prepare('SELECT * FROM minutes_recordings WHERE id=?').get(id); }

  segments(id) {
    return this.db.prepare('SELECT * FROM minutes_segments WHERE recordingId=? ORDER BY partNo').all(id);
  }

  notification(id) {
    return this.db.prepare('SELECT * FROM minutes_notifications WHERE recordingId=?').get(id);
  }

  work(ownerScope) {
    return this.db.prepare(`SELECT id FROM minutes_recordings WHERE ownerScope=? AND
      (status IN ('verifying','processing') OR id IN
        (SELECT recordingId FROM minutes_notifications WHERE state='pending' AND deliveryBinding=?))
      ORDER BY createdAt`).all(ownerScope, ownerScope);
  }

  audioPath(row) {
    if (row.audioFile !== audioName(row.id)) throw new BridgeError('INVALID_AUDIO_FILE');
    return join(this.dir, row.audioFile);
  }

  partPath(row, part) {
    const name = row.segmentCount === 1 ? audioName(row.id) : partFileName(row.id, part.partNo);
    if (part.recordingId !== row.id || part.filePath !== name) throw new BridgeError('INVALID_AUDIO_FILE');
    const path = join(this.dir, name);
    const info = lstatSync(path);
    assertPrivateFile(info);
    if (info.size !== part.byteSize) throw new BridgeError('MINUTES_AUDIO_CHANGED');
    return path;
  }

  setSplitReserve(id, bytes) {
    this.activeSplits.set(id, bytes);
    this.splitBudget.delete(id);
    this.quotaSeq++;
  }

  clearSplitReserve(id) {
    this.activeSplits.delete(id);
    this.splitBudget.delete(id);
  }

  checkSplitPage(id, pageBytes) {
    const cached = this.splitBudget.get(id);
    if (cached && cached.seq === this.quotaSeq && cached.headroom >= pageBytes && cached.sinceCheck < 1024 * 1024) {
      cached.headroom -= pageBytes;
      cached.sinceCheck += pageBytes;
      return;
    }
    const available = this.checkQuota(pageBytes, id);
    this.splitBudget.set(id, { seq: this.quotaSeq, headroom: available - pageBytes, sinceCheck: 0 });
  }

  checkQuota(reserved = 0, splittingId) {
    const copies = new Map();
    let used = directoryBytes(this.dir, copies);
    let needed = 0;
    // Directory size includes sparse holes. Free disk still has to accommodate the missing chunks.
    const pending = this.db.prepare(`SELECT id,audioFile,totalBytes,durationMs,status,
      (SELECT COALESCE(SUM(byteCount),0) FROM minutes_chunks WHERE recordingId=r.id) AS written
      FROM minutes_recordings r WHERE status IN ('uploading','verifying')`);
    for (const row of pending.iterate()) {
      if (row.status === 'uploading') {
        const size = lstatSync(this.audioPath(row), { throwIfNoEntry: false })?.size ?? 0;
        used += Math.max(0, row.totalBytes - size);
        needed += row.totalBytes - row.written;
      }
      if (row.id !== splittingId && row.durationMs > this.config.minutesSegmentMaxSec * 1000) {
        const expectedCopy = Math.max(row.totalBytes, this.activeSplits.get(row.id) ?? 0);
        const outstanding = Math.max(0, expectedCopy - (copies.get(sha256(row.id)) ?? 0));
        used += outstanding;
        needed += outstanding;
      }
    }
    const available = Math.min(this.config.minutesMaxWorkBytes - used,
      this.freeDiskBytes(this.dir) - this.config.minutesMinFreeBytes - needed);
    if (!(available >= reserved)) quota();
    return available;
  }

  begin(ownerScope, deviceId, data) {
    const { id, recorderRef, sourceFileId, recordedAt, durationMs, totalBytes, chunkSize, audioSha256, marks } = data;
    return this.transaction(() => {
      const existing = this.db.prepare(`SELECT * FROM minutes_recordings
        WHERE ownerScope=? AND recorderRef=? AND sourceFileId=?`).get(ownerScope, recorderRef, sourceFileId);
      const byId = this.get(id);
      if (byId && byId.id !== existing?.id) conflict();
      const expired = existing?.status === 'cancelled' && existing.errorCode === 'UPLOAD_EXPIRED' &&
        !this.db.prepare(`SELECT 1 FROM minutes_notifications WHERE recordingId=? AND
          (state<>'pending' OR messageId IS NOT NULL OR lastHash IS NOT NULL)`).get(existing.id) &&
        !this.db.prepare(`SELECT 1 FROM minutes_segments WHERE recordingId=? AND
          (state<>'pending' OR driveFileToken IS NOT NULL OR minuteToken IS NOT NULL OR minuteUrl IS NOT NULL)`).get(existing.id);
      if (existing && !expired) {
        if (existing.audioSha256 !== audioSha256 || existing.totalBytes !== totalBytes ||
            (existing.declaredDurationMs ?? existing.durationMs) !== durationMs) conflict();
        return { row: existing, created: false };
      }
      this.checkQuota(durationMs > this.config.minutesSegmentMaxSec * 1000 ? 2 * totalBytes : totalBytes);
      if (expired) {
        if (existing.audioFile) this.removeFiles(existing);
        this.db.prepare('DELETE FROM minutes_notifications WHERE recordingId=?').run(existing.id);
        this.db.prepare('DELETE FROM minutes_chunks WHERE recordingId=?').run(existing.id);
        this.db.prepare('DELETE FROM minutes_segments WHERE recordingId=?').run(existing.id);
        this.db.prepare('DELETE FROM minutes_recordings WHERE id=?').run(existing.id);
      }
      const now = this.now();
      this.db.prepare(`INSERT INTO minutes_recordings
        (id,ownerScope,deviceId,recorderRef,sourceFileId,recordedAt,durationMs,totalBytes,chunkSize,chunkCount,
         audioSha256,marksJson,status,audioFile,createdAt,updatedAt)
        VALUES (?,?,?,?,?,?,?,?,?,?,?,?,'uploading',?,?,?)`).run(id, ownerScope, deviceId, recorderRef,
        sourceFileId, recordedAt, durationMs, totalBytes, chunkSize, Math.ceil(totalBytes / chunkSize),
        audioSha256, JSON.stringify(marks), audioName(id), now, now);
      this.quotaSeq++;
      return { row: this.get(id), created: true };
    });
  }

  progress({ id, chunkCount }) {
    // Closed, zero-based ranges. Never allocate an array proportional to the declared chunk count.
    const missingRanges = [];
    let next = 0, uploadedChunks = 0;
    const chunks = this.db.prepare('SELECT chunkIndex FROM minutes_chunks WHERE recordingId=? ORDER BY chunkIndex');
    for (const { chunkIndex } of chunks.iterate(id)) {
      if (next < chunkIndex) missingRanges.push([next, chunkIndex - 1]);
      next = chunkIndex + 1;
      uploadedChunks++;
    }
    if (next < chunkCount) missingRanges.push([next, chunkCount - 1]);
    return { uploadedChunks, missingRanges };
  }

  async flushWrites() {
    while (this.writes.size) await Promise.allSettled(this.writes.values());
  }

  async writeChunk(row, index, body, hash) {
    if (row.status !== 'uploading') throw new BridgeError('UPLOAD_NOT_ACTIVE', 409);
    const previous = this.writes.get(row.id);
    const write = Promise.resolve(previous).catch(() => {}).then(() => this.persistChunk(row, index, body, hash));
    this.writes.set(row.id, write);
    try { return await write; }
    finally {
      if (this.writes.get(row.id) === write) {
        this.writes.delete(row.id);
        const current = this.get(row.id);
        if (current.status === 'cancelled' && current.audioFile) this.removeFiles(current);
      }
    }
  }

  async persistChunk(row, index, body, hash) {
    const { id, chunkCount, chunkSize, totalBytes } = row;
    if (!Number.isSafeInteger(index) || index < 0 || index >= chunkCount)
      throw new BridgeError('INVALID_CHUNK_INDEX', 400);
    if (body.length !== Math.min(chunkSize, totalBytes - index * chunkSize))
      throw new BridgeError('INVALID_CHUNK_SIZE', 400);
    if (this.get(id).status !== 'uploading') throw new BridgeError('UPLOAD_NOT_ACTIVE', 409);
    const old = this.db.prepare('SELECT sha256 FROM minutes_chunks WHERE recordingId=? AND chunkIndex=?').get(id, index);
    if (old) {
      if (old.sha256 !== hash) throw new BridgeError('CHUNK_CONFLICT', 409);
      return true;
    }
    try {
      const fh = await open(this.audioPath(row),
        constants.O_WRONLY | constants.O_CREAT | constants.O_NOFOLLOW | constants.O_NONBLOCK, 0o600);
      try {
        assertPrivateFile(await fh.stat());
        for (let offset = 0; offset < body.length;) {
          const { bytesWritten } = await fh.write(body, offset, body.length - offset, index * chunkSize + offset);
          if (!bytesWritten) quota();
          offset += bytesWritten;
        }
        await fh.datasync();
      } finally { await fh.close(); }
    } catch (error) {
      if (['ENOSPC', 'EDQUOT'].includes(error.code)) quota();
      throw error;
    }
    return this.transaction(() => {
      if (this.get(id).status !== 'uploading') throw new BridgeError('UPLOAD_NOT_ACTIVE', 409);
      // The ledger can lag a durable write after a crash, never lead it.
      const now = this.now();
      this.db.prepare('INSERT INTO minutes_chunks VALUES (?,?,?,?,?)').run(id, index, body.length, hash, now);
      this.db.prepare('UPDATE minutes_recordings SET updatedAt=? WHERE id=?').run(now, id);
      return false;
    });
  }

  complete(id) {
    return this.transaction(() => {
      const row = this.get(id);
      if (row.status === 'cancelled') throw new BridgeError('UPLOAD_CANCELLED', 409);
      if (row.status !== 'uploading') return row;
      const { missingRanges } = this.progress(row);
      if (missingRanges.length)
        throw Object.assign(new BridgeError('INCOMPLETE_UPLOAD', 409), { missingRanges });
      this.db.prepare("UPDATE minutes_recordings SET status='verifying',updatedAt=? WHERE id=?").run(this.now(), id);
      return this.get(id);
    });
  }

  recordDuration(row, durationMs) {
    const marks = JSON.parse(row.marksJson).filter(ms => ms <= durationMs);
    this.db.prepare(`UPDATE minutes_recordings SET declaredDurationMs=COALESCE(declaredDurationMs,durationMs),
      durationMs=?,marksJson=? WHERE id=? AND status='verifying'`).run(Math.round(durationMs), JSON.stringify(marks), row.id);
  }

  savePlan(row, parts, localOnly) {
    this.transaction(() => {
      if (this.get(row.id).status !== 'verifying') return;
      const now = this.now();
      const insert = this.db.prepare(`INSERT INTO minutes_segments
        (recordingId,partNo,startSec,endSec,durationMs,byteSize,sha256,fileName,filePath,state,updatedAt)
        VALUES (?,?,?,?,?,?,?,?,?,'pending',?)`);
      for (const p of parts)
        insert.run(row.id, p.partNo, p.startSec, p.endSec, p.durationMs, p.byteSize, p.sha256, p.fileName, p.filePath, now);
      this.db.prepare('UPDATE minutes_recordings SET segmentCount=?,status=?,updatedAt=? WHERE id=?')
        .run(parts.length, localOnly ? 'ready' : 'processing', now, row.id);
    });
  }

  finish(id, status, errorCode = null) {
    this.db.prepare('UPDATE minutes_recordings SET status=?,errorCode=?,updatedAt=? WHERE id=?')
      .run(status, errorCode, this.now(), id);
  }

  transition(part, state, { driveFileToken = part.driveFileToken, minuteToken = part.minuteToken,
    minuteUrl = part.minuteUrl, attempts = part.attempts, nextRetryAt = null, errorCode = null } = {}) {
    const result = this.db.prepare(`UPDATE minutes_segments SET state=?,driveFileToken=?,minuteToken=?,minuteUrl=?,
      attempts=?,nextRetryAt=?,errorCode=?,updatedAt=? WHERE recordingId=? AND partNo=? AND state=?`)
      .run(state, driveFileToken, minuteToken, minuteUrl, attempts, nextRetryAt, errorCode, this.now(),
        part.recordingId, part.partNo, part.state);
    if (!result.changes) throw new BridgeError('MINUTES_STATE_CHANGED');
  }

  // A dirty card keeps its original message ID, even across failed PATCHes and restarts.
  queueCard(row) {
    this.db.prepare(`INSERT INTO minutes_notifications(recordingId,deliveryBinding,state,updatedAt)
      VALUES (?,?,'pending',?) ON CONFLICT(recordingId) DO UPDATE SET state='pending',updatedAt=excluded.updatedAt
      WHERE deliveryBinding=excluded.deliveryBinding AND state='sent'`).run(row.id, row.ownerScope, this.now());
  }

  reserveCard(id, binding) {
    return this.db.prepare(`UPDATE minutes_notifications SET state='sending',updatedAt=?
      WHERE recordingId=? AND deliveryBinding=? AND state='pending' AND messageId IS NULL`)
      .run(this.now(), id, binding).changes === 1;
  }

  cardSent(id, messageId, hash) {
    this.db.prepare(`UPDATE minutes_notifications SET state='sent',messageId=?,lastHash=?,updatedAt=?
      WHERE recordingId=? AND state IN ('sending','pending')`).run(messageId, hash, this.now(), id);
  }

  cardUnknown(id) {
    this.db.prepare(`UPDATE minutes_notifications SET state='unknown',updatedAt=?
      WHERE recordingId=? AND state='sending' AND messageId IS NULL`).run(this.now(), id);
  }

  settle(row) {
    const parts = this.segments(row.id);
    const created = p => p.state === 'minutes_created' || p.state === 'minutes_ready';
    const bad = parts.find(p => p.state === 'unknown' || p.errorCode === 'MINUTES_QUOTA_EXCEEDED') ??
      parts.find(p => p.state === 'failed' && p.errorCode !== 'CANCELLED');
    if (bad) {
      this.finish(row.id, parts.some(created) ? 'partial' : bad.state, bad.errorCode);
    } else if (parts.every(p => created(p) || p.errorCode === 'CANCELLED')) {
      if (parts.every(created) && this.get(row.id).errorCode !== 'CANCELLED') this.finish(row.id, 'ready');
      else this.finish(row.id, parts.some(created) ? 'partial' : 'cancelled', 'CANCELLED');
    }
    this.queueCard(row);
  }

  cancel({ id }) {
    return this.transaction(() => {
      const row = this.get(id);
      if (['uploading', 'verifying'].includes(row.status)) {
        this.finish(id, 'cancelled');
        if (!this.writes.has(id)) this.removeFiles(row);
      } else if (row.status === 'processing') {
        // Persist the intent even if the only part is awaiting a CLI receipt.
        this.finish(id, 'processing', 'CANCELLED');
        this.db.prepare(`UPDATE minutes_segments SET state='failed',errorCode='CANCELLED',nextRetryAt=NULL,updatedAt=?
          WHERE recordingId=? AND state IN ('pending','drive_uploaded')`).run(this.now(), id);
        if (!this.segments(id).some(p => ['drive_uploading', 'minutes_creating'].includes(p.state)))
          this.settle(row);
      }
      return this.get(id);
    });
  }

  recover(currentBinding) {
    this.transaction(() => {
      const now = this.now();
      // If a later part stalled, only refresh a card with an acknowledged message ID.
      this.db.prepare(`UPDATE minutes_notifications SET state='pending',updatedAt=?
        WHERE state='sent' AND messageId IS NOT NULL AND deliveryBinding=? AND recordingId IN
        (SELECT recordingId FROM minutes_segments WHERE state IN ('drive_uploading','minutes_creating'))`)
        .run(now, currentBinding);
      this.db.prepare(`UPDATE minutes_segments SET state='unknown',errorCode='MINUTES_EFFECT_UNKNOWN',
        nextRetryAt=NULL,updatedAt=? WHERE state IN ('drive_uploading','minutes_creating')`).run(now);
      this.db.prepare(`UPDATE minutes_notifications SET state='unknown',updatedAt=? WHERE state='sending'`).run(now);
      this.db.prepare(`UPDATE minutes_recordings SET status='unknown',errorCode='DELIVERY_BINDING_CHANGED',updatedAt=?
        WHERE ownerScope<>? AND status IN ('uploading','verifying','processing')`).run(now, currentBinding);
      this.db.prepare(`UPDATE minutes_recordings SET status='unknown',errorCode='MINUTES_EFFECT_UNKNOWN',updatedAt=?
        WHERE status='processing' AND id IN (SELECT recordingId FROM minutes_segments WHERE state='unknown')`).run(now);
    });
  }

  removeFiles(row) {
    const path = this.audioPath(row);
    const info = lstatSync(path, { throwIfNoEntry: false });
    if (info) {
      assertPrivateFile(info);
      unlinkSync(path);
    }
    removeParts(this.dir, row.id);
    this.db.prepare('UPDATE minutes_segments SET filePath=NULL WHERE recordingId=?').run(row.id);
    this.db.prepare('UPDATE minutes_recordings SET audioFile=NULL WHERE id=?').run(row.id);
  }

  cleanup(activeIds = new Set()) {
    const now = this.now();
    let skipped = 0;
    const rows = this.db.prepare(`SELECT * FROM minutes_recordings WHERE audioFile IS NOT NULL AND
      ((status='ready' AND updatedAt<=?) OR
       (status IN ('failed','unknown','cancelled','partial','uploading') AND updatedAt<=?))`).all(now - DAY, now - 7 * DAY);
    for (const row of rows) {
      if (activeIds.has(row.id) || this.writes.has(row.id)) continue;
      try {
        this.transaction(() => {
          if (row.status === 'uploading') this.finish(row.id, 'cancelled', 'UPLOAD_EXPIRED');
          this.removeFiles(row);
        });
      } catch { skipped++; }
    }
    return { skipped };
  }
}
