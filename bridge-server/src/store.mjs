import { DatabaseSync } from 'node:sqlite';
import { createHmac, randomBytes, randomUUID } from 'node:crypto';
import { lstatSync, unlinkSync } from 'node:fs';
import { join } from 'node:path';
import { sha256 } from './auth.mjs';
import { assertPrivateFile, BridgeError, DEFAULT_SCOPES, DEVICE_SCOPES, privateDirectory, readPrivateFile,
  writePrivateFile } from './config.mjs';
import { CANCELLED_NOTE, hasTaskReceipt, TODO_CREATED_NOTE, TODO_UNKNOWN_NOTE } from './feishu-card.mjs';
import { iso, itemSources, kinds, redact, validCommandId, validRef } from './redact.mjs';

const DAY = 86_400_000;
export const CARD_WINDOW_MS = 14 * DAY;
export const needsCheck = command =>
  ['failed', 'expired_manual_review', 'needs_confirmation'].includes(command.status);
const active = command => ['queued', 'transcribing', 'dispatching'].includes(command.status);
const cardStateColumns = {
  todoState: "TEXT NOT NULL DEFAULT 'none' CHECK(todoState IN ('none','creating','created','unknown'))",
  patchPending: 'INTEGER NOT NULL DEFAULT 0 CHECK(patchPending IN (0,1))',
  pendingNote: 'TEXT',
};
const managed = /^bean-[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\.ogg$/;
const schema = `
  PRAGMA journal_mode=WAL;
  PRAGMA synchronous=FULL;
  PRAGMA foreign_keys=ON;
  PRAGMA busy_timeout=5000;
  PRAGMA temp_store=MEMORY;
  CREATE TABLE IF NOT EXISTS nonces (
    deviceId TEXT NOT NULL, nonce TEXT NOT NULL, expiresAt INTEGER NOT NULL,
    PRIMARY KEY(deviceId,nonce)
  ) STRICT;
  CREATE INDEX IF NOT EXISTS nonce_expiry ON nonces(expiresAt);
  CREATE TABLE IF NOT EXISTS staged_audio (audioName TEXT PRIMARY KEY) STRICT;
  CREATE TABLE IF NOT EXISTS cancellations (
    deviceId TEXT NOT NULL, commandId TEXT NOT NULL, cancelledAt INTEGER NOT NULL,
    PRIMARY KEY(deviceId,commandId)
  ) STRICT;
  CREATE INDEX IF NOT EXISTS cancellation_expiry ON cancellations(cancelledAt);
  CREATE TABLE IF NOT EXISTS commands (
    deviceId TEXT NOT NULL, commandId TEXT NOT NULL, audioSha256 TEXT NOT NULL,
    deliveryBinding TEXT NOT NULL,
    audioName TEXT UNIQUE, recordingId TEXT NOT NULL, serialHash TEXT, recordedAt INTEGER NOT NULL,
    reportedMs INTEGER NOT NULL, durationMs INTEGER NOT NULL, mode TEXT NOT NULL CHECK(mode IN ('command','note')),
    status TEXT NOT NULL CHECK(status IN ('queued','transcribing','dispatching','completed','failed',
      'expired_manual_review','ignored_silence','needs_confirmation','cancelled')),
    transcriptPreview TEXT NOT NULL DEFAULT '', replyPreview TEXT NOT NULL DEFAULT '', note TEXT,
    riskLevel TEXT CHECK(riskLevel IN ('R0','R1','R2','R3','R4')), errorCode TEXT,
    createdAt INTEGER NOT NULL, updatedAt INTEGER NOT NULL,
    PRIMARY KEY(deviceId,commandId)
  ) STRICT;
  CREATE INDEX IF NOT EXISTS queue ON commands(status,createdAt);
  CREATE TABLE IF NOT EXISTS deliveries (
    deviceId TEXT NOT NULL, commandId TEXT NOT NULL, idempotencyKey TEXT NOT NULL UNIQUE,
    state TEXT NOT NULL CHECK(state IN ('sending','sent','unknown')), updatedAt INTEGER NOT NULL,
    PRIMARY KEY(deviceId,commandId), FOREIGN KEY(deviceId,commandId) REFERENCES commands(deviceId,commandId)
  ) STRICT;
  CREATE TABLE IF NOT EXISTS device_grants (
    deviceId TEXT PRIMARY KEY, keyHash TEXT NOT NULL, scopesJson TEXT NOT NULL, status TEXT NOT NULL,
    issuedAt INTEGER NOT NULL, revokedAt INTEGER, lastSeenAt INTEGER,
    ownerScope TEXT NOT NULL, keySeed TEXT
  ) STRICT;
  CREATE TABLE IF NOT EXISTS pairing_tickets (
    ticketHash TEXT PRIMARY KEY, expiresAt INTEGER NOT NULL, consumedAt INTEGER, issuedBy TEXT NOT NULL,
    ownerScope TEXT NOT NULL
  ) STRICT;
  CREATE TABLE IF NOT EXISTS command_links (
    linkId TEXT PRIMARY KEY, deviceId TEXT NOT NULL, commandId TEXT NOT NULL, intentId TEXT,
    targetKind TEXT NOT NULL, targetRef TEXT NOT NULL, relation TEXT NOT NULL,
    verified INTEGER NOT NULL DEFAULT 0 CHECK(verified IN (0,1)), createdAt INTEGER NOT NULL,
    FOREIGN KEY(deviceId,commandId) REFERENCES commands(deviceId,commandId),
    UNIQUE(deviceId,commandId,targetRef,relation)
  ) STRICT;
  CREATE TABLE IF NOT EXISTS action_receipts (
    ownerScope TEXT NOT NULL, idempotencyKey TEXT NOT NULL, requestHash TEXT NOT NULL,
    targetKind TEXT NOT NULL, targetRef TEXT NOT NULL, action TEXT NOT NULL, state TEXT NOT NULL,
    resultJson TEXT, createdAt INTEGER NOT NULL, updatedAt INTEGER NOT NULL, deviceId TEXT,
    PRIMARY KEY(ownerScope,idempotencyKey)
  ) STRICT;
  CREATE TABLE IF NOT EXISTS change_events (
    seq INTEGER PRIMARY KEY AUTOINCREMENT, ownerScope TEXT NOT NULL, collection TEXT NOT NULL,
    ref TEXT NOT NULL, eventType TEXT NOT NULL, payloadJson TEXT, createdAt INTEGER NOT NULL
  ) STRICT;
  CREATE INDEX IF NOT EXISTS change_ref ON change_events(ownerScope,collection,ref,seq);
  CREATE TABLE IF NOT EXISTS card_records (
    deviceId TEXT NOT NULL, commandId TEXT NOT NULL, messageId TEXT NOT NULL, deliveryBinding TEXT NOT NULL,
    kind TEXT NOT NULL, riskLevel TEXT NOT NULL, transcript TEXT NOT NULL, fullReply TEXT NOT NULL,
    recordedAt INTEGER NOT NULL, refreshedAt INTEGER, taskGuid TEXT, taskUrl TEXT,
    createdAt INTEGER NOT NULL, updatedAt INTEGER NOT NULL,
    ${Object.entries(cardStateColumns).map(([name, type]) => `${name} ${type}`).join(', ')},
    PRIMARY KEY(deviceId,commandId)
  ) STRICT;
  CREATE INDEX IF NOT EXISTS card_expiry ON card_records(createdAt);
  CREATE TABLE IF NOT EXISTS card_events (
    eventId TEXT PRIMARY KEY, createdAt INTEGER NOT NULL
  ) STRICT;
  CREATE INDEX IF NOT EXISTS card_event_expiry ON card_events(createdAt);
`;

export function deliveryBinding({ adapter, profile, ownerAudienceId, ownerActorId, expectedTenantKey }) {
  return sha256(JSON.stringify([adapter, profile, ownerAudienceId, ownerActorId, expectedTenantKey]));
}

function initialTodoState(taskGuid, taskUrl) {
  if (taskGuid === null && taskUrl === null) return 'none';
  return hasTaskReceipt({ taskGuid, taskUrl }) ? 'created' : 'unknown';
}

export class Store {
  constructor(dir, now = Date.now) {
    this.now = now;
    this.dir = privateDirectory(dir);
    this.audioDir = privateDirectory(join(dir, 'audio'));
    const file = join(dir, 'queue.sqlite');
    if (!lstatSync(file, { throwIfNoEntry: false })) writePrivateFile(file, '');
    for (const suffix of ['', '-wal', '-shm', '-journal']) {
      const info = lstatSync(file + suffix, { throwIfNoEntry: false });
      if (info) assertPrivateFile(info);
    }
    this.db = new DatabaseSync(file);
    this.db.exec(schema);
    this.transaction(() => {
      // Legacy commands have no provable destination. Never adopt the current one on upgrade.
      const columns = this.db.prepare('PRAGMA table_info(commands)').all().map(c => c.name);
      if (!columns.includes('deliveryBinding'))
        this.db.exec("ALTER TABLE commands ADD COLUMN deliveryBinding TEXT NOT NULL DEFAULT ''");
      if (!columns.includes('transcriptFull'))
        this.db.exec('ALTER TABLE commands ADD COLUMN transcriptFull TEXT');
      if (!this.db.prepare('PRAGMA table_info(action_receipts)').all().some(c => c.name === 'deviceId'))
        this.db.exec('ALTER TABLE action_receipts ADD COLUMN deviceId TEXT');
      const cardColumns = new Set(this.db.prepare('PRAGMA table_info(card_records)').all().map(c => c.name));
      for (const [name, type] of Object.entries(cardStateColumns)) {
        if (!cardColumns.has(name)) this.db.exec(`ALTER TABLE card_records ADD COLUMN ${name} ${type}`);
      }
      if (!cardColumns.has('todoState')) {
        // A partial legacy receipt is still evidence that creation may have happened.
        const update = this.db.prepare('UPDATE card_records SET todoState=? WHERE deviceId=? AND commandId=?');
        const legacy = this.db.prepare(`SELECT deviceId,commandId,taskGuid,taskUrl FROM card_records
          WHERE taskGuid IS NOT NULL OR taskUrl IS NOT NULL`).all();
        for (const row of legacy)
          update.run(initialTodoState(row.taskGuid, row.taskUrl), row.deviceId, row.commandId);
      }
    });
  }

  close() { this.db.close(); }

  transaction(fn) {
    this.db.exec('BEGIN IMMEDIATE');
    try {
      const value = fn();
      this.db.exec('COMMIT');
      return value;
    } catch (error) {
      this.db.exec('ROLLBACK');
      throw error;
    }
  }

  syncDevices(devices, ownerScope) {
    this.ownerScope = ownerScope;
    this.transaction(() => {
      const save = this.db.prepare(`INSERT INTO device_grants
        (deviceId,keyHash,scopesJson,status,issuedAt,ownerScope) VALUES (?,?,?,'active',?,?)
        ON CONFLICT(deviceId) DO UPDATE SET keyHash=excluded.keyHash,ownerScope=excluded.ownerScope,
          scopesJson=CASE WHEN ? THEN excluded.scopesJson ELSE device_grants.scopesJson END
        WHERE device_grants.keySeed IS NULL`);
      for (const device of devices) {
        const scopes = [...new Set(device.scopes ?? DEFAULT_SCOPES)];
        if (!save.run(device.deviceId, sha256(device.deviceSecret), JSON.stringify(scopes), this.now(),
          ownerScope, Number(device.scopes !== undefined)).changes) throw new BridgeError('DEVICE_ID_CONFLICT');
      }
    });
  }

  // A private, independent server key and one random seed per pairing allow HMAC verification
  // after restart. Neither the ticket nor the usable device secret is stored in SQLite.
  pairedKey(seed, create = false) {
    const path = join(this.dir, 'pairing.key');
    if (create && !lstatSync(path, { throwIfNoEntry: false })) writePrivateFile(path, randomBytes(32));
    const key = readPrivateFile(path);
    if (key.length !== 32) throw new BridgeError('PAIRING_KEY_INVALID');
    return createHmac('sha256', key).update('bean-device-v2:' + seed).digest('hex');
  }

  deviceGrant(deviceId, devices) {
    const row = this.db.prepare(`SELECT keyHash,keySeed,scopesJson FROM device_grants
      WHERE deviceId=? AND ownerScope=? AND status='active' AND revokedAt IS NULL`).get(deviceId, this.ownerScope);
    if (!row) return null;
    try {
      const deviceSecret = row.keySeed ? this.pairedKey(row.keySeed) : devices.get(deviceId);
      const scopes = JSON.parse(row.scopesJson);
      if (!deviceSecret || sha256(deviceSecret) !== row.keyHash || !Array.isArray(scopes) ||
          scopes.some(s => !DEVICE_SCOPES.includes(s))) return null;
      return { deviceSecret, scopes };
    } catch { return null; }
  }

  touchGrant(deviceId, now) {
    this.db.prepare('UPDATE device_grants SET lastSeenAt=? WHERE deviceId=?').run(now, deviceId);
  }

  issuePairingTicket() {
    const ticket = randomBytes(32).toString('hex');
    const expiresAt = this.now() + 300_000;
    this.db.prepare(`INSERT INTO pairing_tickets(ticketHash,expiresAt,issuedBy,ownerScope)
      VALUES (?,?,'local_desktop',?)`).run(sha256(ticket), expiresAt, this.ownerScope);
    return { ok: true, ticket, expiresAt: iso(expiresAt) };
  }

  exchangePairingTicket(ticket) {
    if (typeof ticket !== 'string' || !/^[A-Za-z0-9_-]{43,128}$/.test(ticket))
      throw new BridgeError('PAIRING_TICKET_INVALID', 401);
    return this.transaction(() => {
      const hash = sha256(ticket);
      const now = this.now();
      const row = this.db.prepare('SELECT expiresAt,consumedAt FROM pairing_tickets WHERE ticketHash=? AND ownerScope=?')
        .get(hash, this.ownerScope);
      if (!row) throw new BridgeError('PAIRING_TICKET_INVALID', 401);
      if (row.consumedAt !== null) throw new BridgeError('PAIRING_TICKET_USED', 409);
      if (row.expiresAt <= now) throw new BridgeError('PAIRING_TICKET_EXPIRED', 410);
      this.db.prepare('UPDATE pairing_tickets SET consumedAt=? WHERE ticketHash=?').run(now, hash);
      const deviceId = 'ios-' + randomBytes(6).toString('hex');
      const keySeed = randomBytes(32).toString('hex');
      const deviceSecret = this.pairedKey(keySeed, true);
      this.db.prepare(`INSERT INTO device_grants(deviceId,keyHash,scopesJson,status,issuedAt,ownerScope,keySeed)
        VALUES (?,?,?,'active',?,?,?)`)
        .run(deviceId, sha256(deviceSecret), JSON.stringify(DEFAULT_SCOPES), now, this.ownerScope, keySeed);
      return { ok: true, deviceId, deviceSecret, scopes: DEFAULT_SCOPES, issuedAt: iso(now) };
    });
  }

  linkCommand({ deviceId, commandId, targetRef, relation = 'created', verified = false, intentId = null }) {
    if (!validRef(targetRef) || !validCommandId(commandId)) throw new BridgeError('INVALID_COMMAND_LINK', 400);
    const kind = kinds[targetRef.split(':')[0]];
    this.db.prepare(`INSERT INTO command_links
      (linkId,deviceId,commandId,intentId,targetKind,targetRef,relation,verified,createdAt) VALUES (?,?,?,?,?,?,?,?,?)
      ON CONFLICT(deviceId,commandId,targetRef,relation) DO UPDATE SET verified=excluded.verified`)
      .run(randomUUID(), deviceId, commandId, intentId, kind, targetRef, relation, Number(verified), this.now());
  }

  ownedCommand(deviceId, commandId) {
    const row = validCommandId(commandId) && this.get({ deviceId, commandId });
    if (!row || row.deliveryBinding !== this.ownerScope) throw new BridgeError('COMMAND_NOT_FOUND', 404);
    return row;
  }

  actionReceipt(deviceId, key) {
    const row = this.db.prepare(`SELECT state,resultJson FROM action_receipts
      WHERE ownerScope=? AND deviceId=? AND idempotencyKey=?`).get(this.ownerScope, deviceId, key);
    if (!row) throw new BridgeError('RECEIPT_NOT_FOUND', 404);
    if (row.state === 'in_progress') throw new BridgeError('ACTION_IN_PROGRESS', 409);
    if (row.state !== 'completed') throw new BridgeError('ACTION_OUTCOME_UNKNOWN', 409);
    return { ...JSON.parse(row.resultJson), duplicate: true };
  }

  // Claim before the first await. Never hold a SQLite transaction across a projection or HTTP call.
  async runAction({ deviceId, targetKind, targetRef, action, data }, perform) {
    const key = data.idempotencyKey;
    if (typeof key !== 'string' || !/^[A-Za-z0-9_-]{8,100}$/.test(key))
      throw new BridgeError('INVALID_IDEMPOTENCY_KEY', 400);
    const fields = Object.keys(data).sort().map(k => [k, data[k]]);
    const hash = sha256(JSON.stringify([deviceId, targetKind, targetRef, action, fields]));
    const owner = this.ownerScope;
    const prior = this.transaction(() => {
      const now = this.now();
      const claimed = this.db.prepare(`INSERT OR IGNORE INTO action_receipts
        (ownerScope,idempotencyKey,requestHash,deviceId,targetKind,targetRef,action,state,createdAt,updatedAt)
        VALUES (?,?,?,?,?,?,?,'in_progress',?,?)`).run(owner, key, hash, deviceId, targetKind, targetRef, action, now, now);
      if (claimed.changes) return null;
      const row = this.db.prepare('SELECT requestHash FROM action_receipts WHERE ownerScope=? AND idempotencyKey=?')
        .get(owner, key);
      if (row.requestHash !== hash) throw new BridgeError('IDEMPOTENCY_CONFLICT', 409);
      return this.actionReceipt(deviceId, key);
    });
    if (prior) return prior;

    let attempted = false;
    try {
      const result = await perform(() => { attempted = true; });
      this.db.prepare(`UPDATE action_receipts SET state='completed',resultJson=?,updatedAt=?
        WHERE ownerScope=? AND idempotencyKey=?`).run(JSON.stringify(result), this.now(), owner, key);
      return result;
    } catch (error) {
      // A lost response may hide a successful write. Only a definite rejection releases the key.
      if (attempted && (!(error instanceof BridgeError) || error.status >= 500))
        this.db.prepare("UPDATE action_receipts SET state='unknown',updatedAt=? WHERE ownerScope=? AND idempotencyKey=?")
          .run(this.now(), owner, key);
      else this.db.prepare('DELETE FROM action_receipts WHERE ownerScope=? AND idempotencyKey=?').run(owner, key);
      throw error;
    }
  }

  commandLinks(deviceId, secrets, commandId = null) {
    const rows = this.db.prepare(`SELECT l.deviceId,l.commandId,l.targetKind,l.targetRef,l.relation,l.createdAt
      FROM command_links l JOIN commands c USING(deviceId,commandId)
      WHERE verified=1 AND c.deliveryBinding=? AND (? IS NULL OR c.deviceId=?)
        AND (? IS NULL OR l.commandId=?)
      ORDER BY l.createdAt DESC,l.linkId`).all(this.ownerScope, deviceId, deviceId, commandId, commandId);
    return rows.filter(r => validCommandId(r.commandId) && validRef(r.targetRef, secrets) &&
      r.targetKind === kinds[r.targetRef.split(':')[0]]).map(r => ({
        deviceId: r.deviceId, commandId: r.commandId, targetKind: r.targetKind, targetRef: r.targetRef,
        relation: redact(r.relation, secrets, 48), verified: true, createdAt: iso(r.createdAt),
      }));
  }

  audioAvailable(name) {
    if (!managed.test(name)) return false;
    try {
      const info = lstatSync(join(this.audioDir, name));
      assertPrivateFile(info);
      return info.size > 0;
    } catch { return false; }
  }

  // Keep the device as part of the key until both sides of every verified link have been matched.
  commandHistory(deviceId, secrets, { commandId = null, query = '', mode = 'all', filter = 'all' } = {}) {
    const links = this.commandLinks(deviceId, secrets, commandId);
    const targets = new Map();
    for (const link of links) {
      const key = link.deviceId + ':' + link.commandId;
      if (!targets.has(key)) targets.set(key, new Set());
      targets.get(key).add(link.targetRef);
    }
    const rows = this.db.prepare(`SELECT c.deviceId,c.commandId,c.mode,c.status,c.riskLevel,c.durationMs,c.recordedAt,
        c.createdAt,c.updatedAt,c.transcriptPreview,c.replyPreview,c.errorCode,c.audioName,d.state AS delivery,
        CASE WHEN ? THEN CASE WHEN c.mode='note' THEN c.note ELSE c.transcriptFull END END AS full
      FROM commands c LEFT JOIN deliveries d USING(deviceId,commandId)
      WHERE c.deliveryBinding=? AND (? IS NULL OR c.deviceId=?) AND (? IS NULL OR c.commandId=?)
        AND (?='all' OR c.mode=?) ORDER BY c.createdAt DESC,c.rowid DESC`)
      .iterate(Number(Boolean(commandId || query)), this.ownerScope, deviceId, deviceId, commandId, commandId, mode, mode);
    const commands = [];
    const deliveryStates = new Map();
    const needle = query.toLowerCase();
    for (const row of rows) {
      if (!validCommandId(row.commandId) || (filter === 'active' && !active(row)) ||
          (filter === 'needs_check' && !needsCheck(row)) || (filter === 'completed' && row.status !== 'completed')) continue;
      const transcriptPreview = redact(row.transcriptPreview, secrets, 200);
      const replyPreview = redact(row.replyPreview, secrets, 200);
      const full = redact(row.full, secrets);
      if (needle && ![transcriptPreview, replyPreview, full].some(value => value.toLowerCase().includes(needle))) continue;
      const refs = targets.get(row.deviceId + ':' + row.commandId);
      deliveryStates.set(row.commandId, row.delivery === 'sent' ? 'succeeded' : row.delivery ?? 'none');
      commands.push({
        commandId: row.commandId, mode: row.mode, status: row.status, riskLevel: row.riskLevel,
        durationMs: row.durationMs, recordedAt: iso(row.recordedAt), createdAt: iso(row.createdAt), updatedAt: iso(row.updatedAt),
        transcriptPreview, transcriptFull: commandId && full ? full : null, replyPreview,
        errorCode: redact(row.errorCode, secrets, 80) || null, audioAvailable: this.audioAvailable(row.audioName),
        linkedItemRefs: refs ? [...refs] : [],
      });
    }
    return { commands, deliveryStates, links: links.map(({ deviceId: _, ...link }) => link) };
  }

  searchCommands(deviceId, secrets, options) {
    const { offset, limit } = options;
    const { commands } = this.commandHistory(deviceId, secrets, options);
    return { commands: commands.slice(offset, offset + limit), total: commands.length, hasMore: offset + limit < commands.length };
  }

  // Only revisions and references are durable. Hydrate from this request's authorized, sanitized
  // view so an old event can never return content from an unavailable or revoked source.
  syncView(deviceId, { items, commands, sourceStatus }, request) {
    const owner = sha256(JSON.stringify([this.ownerScope, deviceId]));
    return this.transaction(() => {
      const latest = this.db.prepare(`SELECT seq,collection,ref,eventType,payloadJson FROM change_events
        WHERE seq IN (SELECT max(seq) FROM change_events WHERE ownerScope=? GROUP BY collection,ref)`).all(owner);
      const previous = new Map(latest.map(row => [row.collection + ':' + row.ref, row]));
      const insert = this.db.prepare(`INSERT INTO change_events(ownerScope,collection,ref,eventType,payloadJson,createdAt)
        VALUES (?,?,?,?,?,?)`);
      const now = this.now();
      const page = [];
      let high = 0;
      for (const row of latest) high = Math.max(high, row.seq);
      const cursor = request?.cursor || '0';
      if (request && (typeof cursor !== 'string' || !/^(0|[1-9]\d*)$/.test(cursor) || Number(cursor) > high ||
          (cursor !== '0' && !this.db.prepare('SELECT 1 FROM change_events WHERE ownerScope=? AND seq=?')
            .get(owner, Number(cursor)))))
        return { cursorResetRequired: true, nextCursor: '0', hasMore: false, changes: [], removedRefs: [] };

      const collect = (collection, ref, value, old) => {
        const eventType = value ? 'upsert' : 'delete';
        const payload = value ? JSON.stringify({ revision: sha256(JSON.stringify(value)) }) : null;
        let seq = old?.seq;
        if (old?.eventType !== eventType || old?.payloadJson !== payload) {
          seq = insert.run(owner, collection, ref, eventType, payload, now).lastInsertRowid;
          high = seq;
        }
        if (request && seq > Number(cursor) && request.collections.includes(collection) && (value || cursor !== '0')) {
          const event = { seq, collection, ref, eventType };
          if (value) event[collection === 'items' ? 'item' : 'command'] = value;
          page.push(event);
        }
      };
      for (const [collection, values] of Object.entries({ items, commands })) {
        for (const value of values) {
          const ref = collection === 'items' ? value.itemRef : value.commandId;
          const key = collection + ':' + ref;
          collect(collection, ref, value, previous.get(key));
          previous.delete(key);
        }
      }
      for (const old of previous.values()) {
        if (old.collection === 'commands' ? !validCommandId(old.ref) : old.collection !== 'items' || !validRef(old.ref))
          continue;
        const source = old.collection === 'commands' ? 'commands' : itemSources[old.ref.split(':')[0]];
        if (sourceStatus[source] === 'fresh') collect(old.collection, old.ref, null, old);
        else if (old.eventType === 'upsert' && old.payloadJson !== null) {
          // Force a new upsert on recovery even if a client advanced past this seq during an outage.
          this.db.prepare('UPDATE change_events SET payloadJson=NULL WHERE seq=?').run(old.seq);
        }
      }
      if (!request) return String(high);
      page.sort((a, b) => a.seq - b.seq);
      const hasMore = page.length > request.limit;
      const changes = page.slice(0, request.limit);
      return { nextCursor: String(hasMore ? changes.at(-1).seq : high), cursorResetRequired: false, hasMore,
        changes, removedRefs: changes.filter(e => e.eventType === 'delete').map(e => e.ref) };
    });
  }

  useNonce(deviceId, nonce, now) {
    this.db.prepare('DELETE FROM nonces WHERE expiresAt <= ?').run(now);
    return this.db.prepare('INSERT OR IGNORE INTO nonces VALUES (?, ?, ?)')
      .run(deviceId, nonce, now + 600_000).changes === 1;
  }

  claimCardEvent(eventId, ttlMs = 30 * DAY) {
    const now = this.now();
    return this.db.prepare(`INSERT INTO card_events(eventId,createdAt) VALUES (?,?)
      ON CONFLICT(eventId) DO UPDATE SET createdAt=excluded.createdAt WHERE card_events.createdAt<=?`)
      .run(eventId, now, now - ttlMs).changes === 1;
  }

  saveCardRecord({ deviceId, commandId, messageId, deliveryBinding, kind, riskLevel, transcript, fullReply,
    recordedAt, taskGuid = null, taskUrl = null, patchPending = 0, pendingNote = null }) {
    const now = this.now();
    this.db.prepare(`INSERT INTO card_records(deviceId,commandId,messageId,deliveryBinding,kind,riskLevel,
      transcript,fullReply,recordedAt,taskGuid,taskUrl,createdAt,updatedAt,todoState,patchPending,pendingNote)
      VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
      ON CONFLICT(deviceId,commandId) DO NOTHING`)
      .run(deviceId, commandId, messageId, deliveryBinding, kind, riskLevel, transcript, fullReply,
        recordedAt, taskGuid, taskUrl, now, now, initialTodoState(taskGuid, taskUrl), patchPending, pendingNote);
  }

  getCardRecord({ deviceId, commandId }) {
    return this.db.prepare('SELECT * FROM card_records WHERE deviceId=? AND commandId=?')
      .get(deviceId, commandId);
  }

  hasExpiredReply({ deviceId, commandId }, binding) {
    // After cleanup only the delivery receipt remains. Its timestamp is fixed at send time.
    return !!this.db.prepare(`SELECT 1 FROM deliveries d JOIN commands c USING (deviceId,commandId)
      WHERE d.deviceId=? AND d.commandId=? AND d.state='sent' AND d.updatedAt<?
        AND c.deliveryBinding=? AND c.status IN ('completed','failed') AND c.riskLevel IN ('R0','R1','R2')
        AND c.errorCode IS NOT 'CARD_STATE_UNVERIFIED'`)
      .get(deviceId, commandId, this.now() - CARD_WINDOW_MS, binding);
  }

  // Do not touch fullReply here. This write must also work after a rolled-back reply update.
  settleProgress({ deviceId, commandId, messageId, deliveryBinding }, kind, note = null) {
    const result = this.db.prepare(`UPDATE card_records SET kind=?,patchPending=?,pendingNote=?,updatedAt=?
      WHERE deviceId=? AND commandId=? AND messageId=? AND deliveryBinding=?
        AND kind='reply' AND fullReply='' AND patchPending=1`)
      .run(kind, note ? 1 : 0, note, this.now(), deviceId, commandId, messageId, deliveryBinding);
    if (!result.changes) throw new BridgeError('DELIVERY_IN_PROGRESS', 409);
  }

  // Isolate any card whose acknowledged PATCH could not be persisted locally.
  markCardUnverified({ deviceId, commandId, messageId, deliveryBinding }) {
    this.db.prepare(`UPDATE card_records SET kind='unverified',patchPending=0,pendingNote=NULL,updatedAt=?
      WHERE deviceId=? AND commandId=? AND messageId=? AND deliveryBinding=?`)
      .run(this.now(), deviceId, commandId, messageId, deliveryBinding);
  }

  updateCardReply(key, fullReply, replyPreview, clearPending = false) {
    const { deviceId, commandId } = key;
    this.transaction(() => {
      const now = this.now();
      const initial = this.get(key)?.status === 'dispatching';
      const result = this.db.prepare(`UPDATE card_records SET fullReply=?,refreshedAt=?,updatedAt=?
        WHERE deviceId=? AND commandId=?`).run(fullReply, initial ? null : now, now, deviceId, commandId);
      if (!result.changes) throw new BridgeError('CARD_NOT_FOUND', 404);
      // Commit the first display and queue completion together. Later clicks only change
      // the preview, preserving the upload outcome and its audio retention deadline.
      if (initial) this.finish(key, 'completed', { replyPreview });
      else this.db.prepare('UPDATE commands SET replyPreview=? WHERE deviceId=? AND commandId=?')
        .run(replyPreview, deviceId, commandId);
      if (clearPending) this.clearCardPatch(key);
    });
  }

  reserveCardTodo({ deviceId, commandId }) {
    return this.db.prepare(`UPDATE card_records SET todoState='creating',patchPending=1,updatedAt=?
      WHERE deviceId=? AND commandId=? AND todoState='none' AND taskGuid IS NULL AND taskUrl IS NULL`)
      .run(this.now(), deviceId, commandId).changes === 1;
  }

  releaseCardTodo({ deviceId, commandId }) {
    this.db.prepare(`UPDATE card_records SET todoState='none',patchPending=0,pendingNote=NULL,updatedAt=?
      WHERE deviceId=? AND commandId=? AND todoState='creating'`).run(this.now(), deviceId, commandId);
  }

  finishCardTodo({ deviceId, commandId }, state, task = {}) {
    if (state !== 'unknown' && (state !== 'created' || !hasTaskReceipt(task)))
      throw new BridgeError('INVALID_TODO_RECEIPT');
    const created = state === 'created';
    const result = this.db.prepare(`UPDATE card_records SET todoState=?,taskGuid=?,taskUrl=?,
      patchPending=1,pendingNote=?,updatedAt=? WHERE deviceId=? AND commandId=? AND todoState='creating'`)
      .run(state, created ? task.taskGuid : null, created ? task.taskUrl : null,
        created ? TODO_CREATED_NOTE : TODO_UNKNOWN_NOTE, this.now(), deviceId, commandId);
    if (!result.changes) throw new BridgeError('TODO_NOT_RESERVED');
  }

  markCardPatchPending({ deviceId, commandId }, note) {
    const result = this.db.prepare(`UPDATE card_records SET patchPending=1,pendingNote=?
      WHERE deviceId=? AND commandId=?`).run(note, deviceId, commandId);
    if (!result.changes) throw new BridgeError('CARD_NOT_FOUND', 404);
  }

  clearCardPatch({ deviceId, commandId }) {
    this.db.prepare(`UPDATE card_records SET patchPending=0,pendingNote=NULL
      WHERE deviceId=? AND commandId=? AND todoState<>'creating'`).run(deviceId, commandId);
  }

  pendingCardPatches(binding) {
    return this.db.prepare(`SELECT deviceId,commandId,messageId,kind FROM card_records
      WHERE patchPending=1 AND createdAt>=? AND deliveryBinding=? AND kind IN ('reply','cancelled','expired')
      ORDER BY createdAt`)
      .all(this.now() - CARD_WINDOW_MS, binding);
  }

  get({ deviceId, commandId }) {
    return this.db.prepare('SELECT * FROM commands WHERE deviceId=? AND commandId=?')
      .get(deviceId, commandId);
  }

  counts() {
    const queue = { queued: 0, processing: 0, completed: 0, failed: 0 };
    for (const { status, n } of this.db.prepare('SELECT status,count(*) n FROM commands GROUP BY status').all()) {
      if (status === 'transcribing' || status === 'dispatching') queue.processing += n;
      else if (Object.hasOwn(queue, status)) queue[status] = n;
    }
    return queue;
  }

  audioPath(name) {
    if (!managed.test(name)) throw new BridgeError('INVALID_AUDIO_PATH');
    privateDirectory(this.dir);
    privateDirectory(this.audioDir);
    return join(this.audioDir, name);
  }

  verifyAudio({ audioName, audioSha256 }) {
    const path = this.audioPath(audioName);
    if (sha256(readPrivateFile(path)) !== audioSha256) throw new BridgeError('AUDIO_CHANGED');
    return path;
  }

  async receive(meta, bytes, probe, maxAgeMs) {
    const audioName = `bean-${randomUUID()}.ogg`;
    const file = this.audioPath(audioName);
    // Record ownership before writing. A crash during ffprobe must not strand private audio.
    this.db.prepare('INSERT INTO staged_audio VALUES (?)').run(audioName);
    try {
      writePrivateFile(file, bytes);
      const audio = { audioName, audioSha256: meta.audioSha256 };
      const durationMs = await probe(this.verifyAudio(audio));
      if (!Number.isSafeInteger(durationMs) || durationMs <= 0) throw new BridgeError('INVALID_DURATION', 422);
      // Allow coarse device timestamps and encoder padding, but reject large gaps.
      if (Math.abs(durationMs - meta.reportedMs) > Math.max(1000, meta.reportedMs * 0.05))
        throw new BridgeError('AUDIO_DURATION_MISMATCH', 422);
      this.verifyAudio(audio);
      this.transaction(() => {
        const now = this.now();
        const cancelled = this.db.prepare('SELECT 1 FROM cancellations WHERE deviceId=? AND commandId=?')
          .get(meta.deviceId, meta.commandId);
        const status = cancelled ? 'cancelled' :
          now - meta.recordedAt > maxAgeMs ? 'expired_manual_review' : 'queued';
        this.db.prepare(`INSERT INTO commands(deviceId,commandId,audioSha256,audioName,recordingId,
          serialHash,recordedAt,reportedMs,durationMs,mode,status,createdAt,updatedAt,deliveryBinding)
          VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)`).run(meta.deviceId, meta.commandId, meta.audioSha256,
          cancelled ? null : audioName, meta.recordingId, meta.serialHash, meta.recordedAt, meta.reportedMs,
          durationMs, meta.mode, status, now, now, meta.deliveryBinding);
        if (cancelled) this.removeAudio(audioName);
        this.db.prepare('DELETE FROM staged_audio WHERE audioName=?').run(audioName);
      });
    } catch (error) {
      if (error.code !== 'EEXIST') this.removeAudio(audioName);
      this.db.prepare('DELETE FROM staged_audio WHERE audioName=?').run(audioName);
      throw error;
    }
    return this.get(meta);
  }

  removeAudio(name) {
    const path = this.audioPath(name);
    const info = lstatSync(path, { throwIfNoEntry: false });
    if (!info) return;
    assertPrivateFile(info);
    unlinkSync(path);
  }

  cleanup(activeCardKeys = []) {
    const now = this.now();
    this.db.prepare('DELETE FROM pairing_tickets WHERE expiresAt<=?').run(now - DAY);
    this.db.prepare('DELETE FROM nonces WHERE expiresAt<=?').run(now);
    this.db.prepare('DELETE FROM cancellations WHERE cancelledAt<=?').run(now - 30 * DAY);
    this.db.prepare("DELETE FROM action_receipts WHERE state<>'in_progress' AND updatedAt<=?").run(now - 30 * DAY);
    this.db.prepare('DELETE FROM card_events WHERE createdAt<=?').run(now - 30 * DAY);
    const old = this.db.prepare(`SELECT audioName FROM commands WHERE audioName IS NOT NULL AND
      ((status IN ('completed','ignored_silence','cancelled') AND updatedAt<=?) OR
       (status IN ('failed','needs_confirmation','expired_manual_review') AND updatedAt<=?))`)
      .all(now - DAY, now - 7 * DAY);
    let removed = 0;
    for (const { audioName } of old) {
      try {
        this.removeAudio(audioName);
        this.db.prepare('UPDATE commands SET audioName=NULL WHERE audioName=?').run(audioName);
        removed++;
      } catch {
        // Never follow replaced files. Report the count and retry on the next pass.
      }
    }
    this.db.prepare(`DELETE FROM card_records AS r WHERE r.createdAt<?
      AND (r.deviceId || ':' || r.commandId) NOT IN (SELECT value FROM json_each(?))
      AND NOT EXISTS (SELECT 1 FROM commands AS c WHERE c.deviceId=r.deviceId AND c.commandId=r.commandId
        AND (c.audioName IS NOT NULL OR c.status IN ('queued','transcribing','dispatching')))`)
      .run(now - CARD_WINDOW_MS, JSON.stringify(activeCardKeys));
    return { removed, skipped: old.length - removed };
  }

  recover(currentBinding) {
    // Call after acquiring the listener. An interrupted send cannot safely be retried.
    for (const { audioName } of this.db.prepare('SELECT audioName FROM staged_audio').all()) {
      this.removeAudio(audioName);
      this.db.prepare('DELETE FROM staged_audio WHERE audioName=?').run(audioName);
    }
    this.transaction(() => {
      const now = this.now();
      this.db.prepare("UPDATE action_receipts SET state='unknown',updatedAt=? WHERE state='in_progress'").run(now);
      this.db.prepare("UPDATE deliveries SET state='unknown', updatedAt=? WHERE state='sending'").run(now);
      this.db.prepare(`UPDATE card_records SET todoState='unknown',patchPending=1,pendingNote=?,updatedAt=?
        WHERE todoState='creating'`).run(TODO_UNKNOWN_NOTE, now);
      this.db.prepare(`UPDATE commands SET status='expired_manual_review',errorCode='DELIVERY_BINDING_CHANGED',
        updatedAt=? WHERE status IN ('queued','transcribing','dispatching') AND deliveryBinding<>?`)
        .run(now, currentBinding);
      // A progress receipt proves delivery of the question only. Recover the card, never the query.
      this.db.prepare(`UPDATE commands AS c SET status='failed',errorCode='QUERY_INTERRUPTED',updatedAt=?
        FROM deliveries AS d JOIN card_records AS r USING (deviceId,commandId)
        WHERE c.deviceId=d.deviceId AND c.commandId=d.commandId AND c.status='dispatching'
          AND d.state='sent' AND r.kind='reply' AND r.fullReply='' AND r.patchPending=1`).run(now);
      this.db.prepare(`UPDATE commands AS c SET updatedAt=?,
        status=CASE WHEN d.state<>'sent' THEN 'failed'
                    WHEN c.riskLevel IN ('R3','R4') THEN 'needs_confirmation' ELSE 'completed' END,
        errorCode=CASE WHEN d.state='sent' THEN NULL ELSE 'DELIVERY_UNKNOWN' END
        FROM deliveries AS d WHERE c.deviceId=d.deviceId AND c.commandId=d.commandId
        AND c.status='dispatching'`).run(now);
      this.db.prepare(`UPDATE commands SET status='queued',updatedAt=?
        WHERE status IN ('transcribing','dispatching')`).run(now);
    });
  }

  claim() {
    return this.db.prepare(`UPDATE commands SET status='transcribing', updatedAt=?
      WHERE rowid=(SELECT rowid FROM commands WHERE status='queued' ORDER BY createdAt,rowid LIMIT 1)
      RETURNING *`).get(this.now());
  }

  cancel(key, progress) {
    return this.transaction(() => {
      const row = this.get(key);
      if (row) {
        if (row.status === 'completed' || row.status === 'cancelled') return row.status;
        const delivery = this.delivery(key);
        if (delivery === 'sent') {
          if (row.status !== 'dispatching' || !progress) return row.status;
          if (row.deliveryBinding !== progress.deliveryBinding) throw new BridgeError('DELIVERY_IN_PROGRESS', 409);
          this.settleProgress(progress, 'cancelled', CANCELLED_NOTE);
        } else if (row.status === 'dispatching' && delivery) throw new BridgeError('DELIVERY_IN_PROGRESS', 409);
        if (delivery === 'unknown') return row.status;
      }
      const now = this.now();
      this.db.prepare(`INSERT INTO cancellations(deviceId,commandId,cancelledAt) VALUES (?,?,?)
        ON CONFLICT(deviceId,commandId) DO UPDATE SET cancelledAt=excluded.cancelledAt`)
        .run(key.deviceId, key.commandId, now);
      if (row) this.db.prepare("UPDATE commands SET status='cancelled', updatedAt=? WHERE deviceId=? AND commandId=?")
        .run(now, key.deviceId, key.commandId);
      return 'cancelled';
    });
  }

  dispatch(key, transcriptPreview, riskLevel) {
    // Only commit the staged text after the worker has rechecked audio identity, binding and cancellation.
    const full = this.stagedTranscript?.audioName === key.audioName ? this.stagedTranscript?.text : null;
    this.stagedTranscript = null;
    return this.db.prepare(`UPDATE commands SET status='dispatching', transcriptPreview=?, transcriptFull=?, riskLevel=?, updatedAt=?
      WHERE deviceId=? AND commandId=? AND status='transcribing'`)
      .run(transcriptPreview, full ?? null, riskLevel, this.now(), key.deviceId, key.commandId).changes === 1;
  }

  finish(key, status, { transcriptPreview = null, replyPreview = null, note = null, errorCode = null } = {}) {
    if (this.stagedTranscript?.audioName === key.audioName) this.stagedTranscript = null;
    this.db.prepare(`UPDATE commands SET status=?, transcriptPreview=coalesce(?,transcriptPreview),
      replyPreview=coalesce(?,replyPreview), note=?, errorCode=?, updatedAt=?
      WHERE deviceId=? AND commandId=? AND status IN ('transcribing','dispatching')`)
      .run(status, transcriptPreview, replyPreview, note, errorCode, this.now(), key.deviceId, key.commandId);
  }

  delivery({ deviceId, commandId }) {
    return this.db.prepare('SELECT state FROM deliveries WHERE deviceId=? AND commandId=?')
      .get(deviceId, commandId)?.state;
  }

  reserveDelivery(key, idempotencyKey, replyPreview) {
    return this.transaction(() => {
      const state = this.delivery(key);
      if (state === 'sent') return false;
      if (state) throw new BridgeError('DELIVERY_UNKNOWN');
      if (this.get(key)?.status !== 'dispatching') throw new BridgeError('NOT_DISPATCHING');
      const now = this.now();
      this.db.prepare("INSERT INTO deliveries VALUES (?,?,?,'sending',?)")
        .run(key.deviceId, key.commandId, idempotencyKey, now);
      this.db.prepare('UPDATE commands SET replyPreview=?,updatedAt=? WHERE deviceId=? AND commandId=?')
        .run(replyPreview, now, key.deviceId, key.commandId);
      return true;
    });
  }

  recordDelivery({ deviceId, commandId }, state) {
    this.db.prepare("UPDATE deliveries SET state=?,updatedAt=? WHERE deviceId=? AND commandId=? AND state='sending'")
      .run(state, this.now(), deviceId, commandId);
  }
}
