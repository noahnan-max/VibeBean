import { test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { lstatSync } from 'node:fs';
import { request } from 'node:http';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { duplexPair } from 'node:stream';
import { sha256 } from '../src/auth.mjs';
import { createBridge } from '../src/server.mjs';
import { audio, command, config, device, fixture, http, now, ownerDM, signed, tempDir, upload, v2 } from './helpers.mjs';

const token = 'synthetic-desktop-only-secret-value';
const local = { 'x-bean-local-token': token };
const ticketPath = '/local/desktop/pairing-ticket';
const feedPath = '/local/desktop/bean-feed';
const exchange = '/v2/pairing/exchange';
const ref = 'cm:commitment_' + '1'.repeat(32);
const denied = /ou_|oc_|om_|cli_|Drucker|Buffett|Linus|Clara|Orson|负责搭档|sk-|ghp_|Bearer|secret|\/Users\/|\/private\/|file:\/\/|RAW_PRIVATE|RAW_FORM|MYCREDENTIAL|approval_tokens|b{64}|x{64}|y{64}/i;
const dirty = '负责搭档 Drucker Buffett Linus Clara Orson ou_hey oc_1 om_msg cli_bot sk-a ghp_f ' +
  'Authorization: Bearer MYCREDENTIAL ' + device.deviceSecret + ' ' + token + ' ' + 'x'.repeat(64) +
  ' ' + 'y'.repeat(64) + ' /Users/demo/a，/private/hi。file:///tmp/demo';
const safe = value => assert.doesNotMatch(JSON.stringify(value), denied);

function item(itemRef = ref, bucket = 'decision', title = '确认交付日期') {
  return { itemRef, kind: itemRef.startsWith('cm:') ? 'commitment' : 'work', title, bucket, origin: 'feishu',
    summary: '等待确认 ' + dirty, nextActor: 'owner', counterparty: '林晨', dueText: '今天到期', overdue: false,
    needsAttention: bucket === 'decision', progressStage: 3, progressLabel: '等你确认',
    statusStages: { audioState: 'none', workState: 'ready', deliveryState: 'succeeded', closureState: 'needs_decision',
      other: 'RAW_PRIVATE' },
    versions: { businessVersion: 12, trackingVersion: 4, contentVersion: 85, viewRevision: 'rev-1', secret: 'RAW_PRIVATE' },
    allowedActions: ['open_feishu', 'complete', 'ignore'], linkedCommandIds: ['RAW_PRIVATE'], authority: 'frank',
    syncState: 'synced', updatedAt: new Date(now).toISOString(), form: 'RAW_FORM' };
}

function projection() {
  return {
    sourceStatus: { commitments: 'fresh', works: 'fresh', escalations: 'fresh', approvals: 'fresh', private: 'RAW_PRIVATE' },
    items: [item(), item('wk:work1', 'active', '进行中'), item('cm:later', 'parked', '暂缓')],
    details: { [ref]: { goal: '最终目标 ' + dirty, latestReply: '回复 ' + dirty,
      milestones: [{ id: 'm1', actor: 'Frank', badge: '同事进展', at: now, title: '联系 ' + dirty,
        detail: dirty, raw: 'RAW_PRIVATE', state: 'done' }],
      linkedEscalation: { code: 'E1', contentVersion: 85, suggestedReply: dirty, callback: 'RAW_PRIVATE' },
      peerFollowup: { replyCount: 2, lastReplySummary: dirty, quote: 'RAW_PRIVATE' } } },
    approvalSummary: { available: true, pendingCount: 2, todayAutoCount: 1, items: [
      { title: '待处理 ' + dirty, formText: 'RAW_FORM', approval_tokens: 'RAW_PRIVATE' }] },
    warnings: ['RAW_PRIVATE'],
  };
}

const get = (bridge, url, auth) => v2(bridge, 'GET', '/v2/' + url, undefined, auth);
const post = (bridge, url, data, auth) => v2(bridge, 'POST', '/v2/' + url, data, auth);
const redeem = (bridge, ticket) => http(bridge, 'POST', exchange, {
  body: JSON.stringify({ ticket, deviceName: 'Synthetic iPhone' }), headers: { 'content-type': 'application/json' },
});

// Simulate the peer address on an in-memory socket. No listener, tunnel or live service required.
function rawRequest(bridge, method, path, { address = '127.0.0.1', headers = local, trailers, chunks = [] } = {}) {
  return new Promise((resolve, reject) => {
    const req = request({
      method, path, headers: { connection: 'close', ...headers },
      createConnection() {
        const [client, peer] = duplexPair();
        Object.defineProperty(peer, 'remoteAddress', { value: address });
        bridge.server.emit('connection', peer);
        return client;
      },
    }, response => {
      const parts = [];
      response.on('data', part => parts.push(part));
      response.on('error', reject);
      response.on('end', () => {
        try {
          assert.equal(response.headers['cache-control'], 'no-store');
          assert.equal(response.headers['content-type'], 'application/json; charset=utf-8');
          resolve({ status: response.statusCode, body: JSON.parse(Buffer.concat(parts)) });
        } catch (error) { reject(error); }
      });
    });
    req.on('error', reject);
    for (const chunk of chunks) req.write(chunk);
    if (trailers) req.addTrailers(trailers);
    req.end();
  });
}

test('V2 and local routes reject Origin including trailers, duplicated headers and payloads beyond 256 KiB', async t => {
  const bridge = fixture(t, { config: { ...config, localDesktopToken: token } });
  for (const path of [exchange, ticketPath, '/v2/sync']) {
    for (const origin of ['', 'null', 'https://example.invalid']) {
      const response = await rawRequest(bridge, 'POST', path, { headers: { ...local, origin } });
      assert.deepEqual(response, { status: 403, body: { error: 'BROWSER_ORIGIN_NOT_ALLOWED' } });
    }
    const trailer = await rawRequest(bridge, 'POST', path, { headers: { ...local, trailer: 'Origin',
      'transfer-encoding': 'chunked' }, chunks: ['{}'], trailers: { Origin: 'null' } });
    assert.equal(trailer.body.error, 'BROWSER_ORIGIN_NOT_ALLOWED');
    for (const name of ['x-bean-device-id', 'x-bean-local-token', 'content-type']) {
      const response = await rawRequest(bridge, 'POST', path, { headers: { ...local, [name]: ['a', 'b'] } });
      assert.deepEqual(response, { status: 400, body: { error: 'DUPLICATE_HEADER' } });
    }
  }
  const exact = '{}'.padEnd(256 * 1024);
  for (const options of [{ chunks: [exact, ' '] }, { headers: { 'content-length': exact.length + 1 } }]) {
    const result = await rawRequest(bridge, 'POST', exchange, options);
    assert.equal(result.status, 413);
  }
  assert.equal((await rawRequest(bridge, 'POST', exchange, { chunks: [exact] })).body.error, 'PAIRING_TICKET_INVALID');
  assert.equal((await rawRequest(bridge, 'POST', exchange, { chunks: ['{bad'] })).status, 400);
  assert.equal((await http(bridge, 'GET', '/v2/home')).status, 401);
});

test('desktop endpoints require configured independent token and real loopback, reject forwarded clients', async t => {
  const disabled = fixture(t);
  const bridge = fixture(t, { config: { ...config, localDesktopToken: token } });
  for (const [method, url] of [['GET', feedPath], ['POST', ticketPath]]) {
    assert.equal((await rawRequest(disabled, method, url)).status, 401);
    assert.equal((await rawRequest(bridge, method, url, { address: '192.0.2.10' })).status, 403);
    assert.equal((await rawRequest(bridge, method, url, { headers: { ...local, 'x-forwarded-for': '127.0.0.1' } })).status, 403);
    for (const headers of [{}, { 'x-bean-local-token': device.deviceSecret }])
      assert.equal((await rawRequest(bridge, method, url, { headers })).status, 401);
    assert.equal((await rawRequest(bridge, method, url, { headers: { ...local, Origin: '' } })).status, 403);
  }
  assert.equal(bridge.store.db.prepare('SELECT count(*) n FROM pairing_tickets').get().n, 0);
});

test('five-minute single-use exchange is atomic, independent, persistent, revocable and compatible with V1 audio', async t => {
  const dir = tempDir(t);
  let clock = now;
  const open = () => createBridge({ dir, config: { ...config, localDesktopToken: token }, now: () => clock,
    probe: async () => 2500, transcribe: async () => ({ text: '转写', speechMs: 500 }) });
  let bridge = open();
  const issue = async () => (await rawRequest(bridge, 'POST', ticketPath)).body;
  let paired;
  try {
    assert.deepEqual(await redeem(bridge, 'a'.repeat(64)), { status: 401, body: { error: 'PAIRING_TICKET_INVALID' } });
    const { ticket, expiresAt } = await issue();
    assert.match(ticket, /^[0-9a-f]{64}$/);
    assert.equal(Date.parse(expiresAt), now + 300000);
    const row = bridge.store.db.prepare('SELECT * FROM pairing_tickets').get();
    assert.equal(row.ticketHash, sha256(ticket));
    assert.ok(!JSON.stringify(row).includes(ticket));
    const results = await Promise.all(Array.from({ length: 20 }, () => redeem(bridge, ticket)));
    assert.equal(results.filter(r => r.status === 200).length, 1);
    assert.equal(results.filter(r => r.status === 409 && r.body.error === 'PAIRING_TICKET_USED').length, 19);
    paired = results.find(r => r.status === 200).body;
    assert.deepEqual(Object.keys(paired).sort(), ['deviceId', 'deviceSecret', 'issuedAt', 'ok', 'scopes']);
    assert.match(paired.deviceId, /^ios-[a-f0-9]{12}$/);
    assert.match(paired.deviceSecret, /^[a-f0-9]{64}$/);
    assert.notEqual(paired.deviceSecret, device.deviceSecret);
    assert.deepEqual(paired.scopes, ['read_work', 'dispatch_voice', 'operate_tasks']);
    assert.equal(lstatSync(join(dir, 'pairing.key')).mode & 0o777, 0o600);
    assert.ok(!JSON.stringify(bridge.store.db.prepare('SELECT * FROM device_grants').all()).includes(paired.deviceSecret));
    assert.equal((await get(bridge, 'home', paired)).status, 200);
    assert.equal((await upload(bridge, command, { auth: paired })).status, 202);
    await bridge.worker.idle();
    assert.equal((await get(bridge, 'commands/' + command, paired)).body.command.transcriptFull, '转写');
    assert.equal((await get(bridge, 'commands/' + command)).status, 404);
    const expired = await issue();
    clock += 300000;
    assert.deepEqual(await redeem(bridge, expired.ticket), { status: 410, body: { error: 'PAIRING_TICKET_EXPIRED' } });
  } finally { await bridge.close(); }
  bridge = open();
  try {
    assert.equal((await get(bridge, 'capabilities', paired)).status, 200);
    bridge.store.db.prepare('UPDATE device_grants SET revokedAt=? WHERE deviceId=?').run(clock, paired.deviceId);
    assert.equal((await get(bridge, 'capabilities', paired)).status, 401);
    assert.equal((await signed(bridge, 'GET', '/v1/commands/' + command, { auth: paired })).status, 401);
  } finally { await bridge.close(); }
});

test('pairing rolls ticket consumption back if grant insertion fails, with no private log data', async t => {
  const logs = [];
  const bridge = fixture(t, { config: { ...config, localDesktopToken: token }, log: code => logs.push(code) });
  const { ticket } = (await rawRequest(bridge, 'POST', ticketPath)).body;
  bridge.store.db.exec("CREATE TRIGGER no_grant BEFORE INSERT ON device_grants BEGIN SELECT RAISE(FAIL, 'RAW_PRIVATE'); END");
  assert.deepEqual(await redeem(bridge, ticket), { status: 500, body: { error: 'INTERNAL_ERROR' } });
  assert.deepEqual(logs, ['INTERNAL_ERROR']);
  bridge.store.db.exec('DROP TRIGGER no_grant');
  assert.equal((await redeem(bridge, ticket)).status, 200);
});

test('unconfigured workbench keeps home, search and detail read-only with separate state/version values', async t => {
  const bridge = fixture(t, { config: { ...config, localDesktopToken: token }, projector: projection,
    voice: { transportSecret: 'x'.repeat(64), voiceBridgeSecret: 'y'.repeat(64) } });
  const caps = await get(bridge, 'capabilities');
  assert.deepEqual(caps.body, { ok: true, service: 'frank-bean-bridge', adapter: 'dry_run', apiVersion: 'v2',
    scopes: ['read_work', 'dispatch_voice', 'operate_tasks'], deviceId: device.deviceId, serverTime: new Date(now).toISOString(),
    features: { unifiedRead: true, taskActions: false, quickDispatch: false, desktopFeed: true, feishuMinutes: true } });
  const { body: home } = await get(bridge, 'home');
  safe(home);
  assert.deepEqual(home.counts, { decision: 1, active: 1, waiting: 0, parked: 1, completed: 0, needsCheckCommands: 0 });
  assert.equal(home.cursor, '3');
  assert.equal(home.decisionItems[0].itemRef, ref);
  assert.equal(home.activeItems[0].itemRef, 'wk:work1');
  assert.deepEqual(Object.keys(home.approvalSummary.items[0]), ['title']);
  assert.deepEqual(Object.values(home.sourceStatus), Array(5).fill('fresh'));
  assert.deepEqual(home.warnings, []);
  const { body: page } = await post(bridge, 'items/search', { origin: 'feishu', limit: 1, offset: 1 });
  safe(page);
  assert.equal(page.total, 3);
  assert.equal(page.items.length, 1);
  assert.equal(page.hasMore, true);
  assert.equal((await post(bridge, 'items/search', { query: '最终目标' })).body.total, 1);
  assert.equal((await post(bridge, 'items/search', { bucket: 'parked' })).body.items[0].itemRef, 'cm:later');
  const { body: detail } = await get(bridge, 'items/' + encodeURIComponent(ref));
  safe(detail);
  assert.deepEqual(detail.item, home.decisionItems[0]);
  assert.deepEqual(detail.item.allowedActions, ['open_feishu']);
  assert.deepEqual(detail.item.statusStages, { audioState: 'none', workState: 'ready',
    deliveryState: 'succeeded', closureState: 'needs_decision' });
  assert.equal(detail.item.versions.businessVersion, 12);
  assert.equal(detail.item.versions.trackingVersion, 4);
  assert.equal(detail.item.versions.contentVersion, 85);
  assert.match(detail.item.versions.viewRevision, /^[a-f0-9]{16}$/);
  assert.equal(detail.milestones[0].actor, 'Frank');
  assert.equal(detail.linkedEscalation.contentVersion, 85);
  assert.equal(detail.peerFollowup.replyCount, 2);
  assert.equal((await get(bridge, 'items/cm:missing')).status, 404);
  assert.deepEqual(await post(bridge, 'items/' + ref + '/actions', { action: 'complete', expectedVersion: 12,
    idempotencyKey: randomUUID() }), { status: 503, body: { error: 'WORKBENCH_UNCONFIGURED' } });
  for (const [route, data] of [['items/search', { bucket: 'wrong' }], ['items/search', { limit: -1 }],
    ['items/search', { offset: true }], ['commands/search', { mode: 'wrong' }], ['commands/search', { filter: 3 }],
    ['sync', { collections: ['private'] }], ['sync', { limit: 0 }]])
    assert.equal((await post(bridge, route, data)).status, 400);
});

test('projector faults, unauthorized or partial data do not invent zeros or leak errors', async t => {
  const logs = [];
  let raw = projection();
  const bridge = fixture(t, { log: code => logs.push(code), projector: () => {
    if (raw === null) throw new Error(dirty);
    return raw;
  } });
  raw.sourceStatus.works = 'unavailable';
  raw.sourceStatus.approvals = 'unauthorized';
  const partial = (await get(bridge, 'home')).body;
  assert.equal(partial.counts.active, null);
  assert.equal(partial.counts.parked, null);
  assert.equal(partial.activeItems.length, 0);
  assert.equal(partial.decisionItems.length, 1);
  assert.equal(partial.approvalSummary.pendingCount, null);
  assert.equal(partial.approvalSummary.available, false);
  assert.equal((await get(bridge, 'items/wk:work1')).status, 404);
  for (raw of [null, {}, { sourceStatus: { commitments: 'fresh', works: 'fresh' } }]) {
    const { body } = await get(bridge, 'home');
    safe(body);
    assert.equal(body.sourceStatus.commands, 'fresh');
    assert.equal(body.sourceStatus.commitments, 'unavailable');
    assert.equal(body.sourceStatus.works, 'unavailable');
    assert.deepEqual(body.counts, { decision: null, active: null, waiting: null, parked: null,
      completed: null, needsCheckCommands: 0 });
    assert.equal(body.approvalSummary.todayAutoCount, null);
    assert.equal((await post(bridge, 'items/search', {})).body.total, null);
  }
  assert.deepEqual(logs, []);
});

test('V1 command and note yield searchable redacted V2 full text, verified links both ways and private feed summaries', async t => {
  const other = { deviceId: 'test-other', deviceSecret: 'd'.repeat(64) };
  const note = randomUUID(), extra = randomUUID();
  const text = ['正文'.repeat(180) + '全文末尾 ' + dirty, '普通归档 ' + dirty, '另一台设备'];
  const bridge = fixture(t, { config: { ...config, devices: [device, other], localDesktopToken: token },
    projector: projection, voice: { transportSecret: 'x'.repeat(64), voiceBridgeSecret: 'y'.repeat(64) },
    transcribe: async () => ({ text: text.shift(), speechMs: 1000 }) });
  for (const [id, options] of [[command, {}], [note, { headers: { 'x-bean-mode': 'note' } }], [command, { auth: other }]]) {
    assert.equal((await upload(bridge, id, options)).status, 202);
    await bridge.worker.idle();
  }
  await upload(bridge, extra, { headers: { 'x-bean-recorded-at': new Date(now - 86400000).toISOString() } });
  const link = { deviceId: device.deviceId, commandId: command, targetRef: ref, verified: true };
  bridge.store.linkCommand(link);
  bridge.store.linkCommand(link);
  bridge.store.linkCommand({ ...link, commandId: note });
  bridge.store.linkCommand({ ...link, targetRef: 'wk:work1' });
  bridge.store.linkCommand({ ...link, targetRef: 'cm:later', verified: false });
  const v1 = await signed(bridge, 'GET', '/v1/commands/' + command);
  assert.equal(Array.from(v1.body.transcriptPreview).length, 200);
  assert.equal('transcriptFull' in v1.body, false);
  const { body: search } = await post(bridge, 'commands/search', { query: '全文末尾' });
  assert.equal(search.total, 1);
  assert.equal(search.commands[0].transcriptFull, null);
  assert.doesNotMatch(JSON.stringify(search), /全文末尾/);
  const { body: detail } = await get(bridge, 'commands/' + command);
  assert.match(detail.command.transcriptFull, /全文末尾/);
  assert.equal(detail.command.audioAvailable, true);
  assert.deepEqual(new Set(detail.command.linkedItemRefs), new Set([ref, 'wk:work1']));
  assert.equal(detail.linkedItems.length, 2);
  const { body: linked } = await get(bridge, 'items/' + ref);
  assert.equal(linked.item.origin, 'bean');
  assert.equal(linked.item.statusStages.audioState, 'received');
  assert.equal(linked.item.statusStages.closureState, 'needs_decision');
  assert.equal(linked.linkedCommands.length, 2);
  assert.ok(linked.linkedCommands.every(c => c.transcriptFull === null));
  assert.equal((await post(bridge, 'items/search', { origin: 'bean' })).body.total, 2);
  const { body: noteResult } = await get(bridge, 'commands/' + note);
  assert.match(noteResult.command.transcriptFull, /^普通归档/);
  assert.equal((await post(bridge, 'commands/search', { mode: 'note' })).body.total, 1);
  assert.equal((await post(bridge, 'commands/search', { filter: 'needs_check' })).body.total, 1);
  assert.equal((await post(bridge, 'commands/search', { filter: 'completed' })).body.total, 2);
  assert.equal((await post(bridge, 'commands/search', { filter: 'active' })).body.total, 0);
  assert.equal((await post(bridge, 'commands/search', { limit: 2 })).body.hasMore, true);
  const otherDetail = (await get(bridge, 'commands/' + command, other)).body;
  assert.deepEqual(otherDetail.linkedItems, []);
  assert.equal(otherDetail.command.transcriptFull, '另一台设备');
  assert.equal((await get(bridge, 'commands/' + note, other)).status, 404);
  const { body: feed } = await rawRequest(bridge, 'GET', feedPath);
  assert.equal(feed.todayCount, 3);
  assert.equal(feed.needsCheckCount, 1);
  assert.equal(feed.commandLinks.length, 3);
  assert.ok(feed.recentCommands.every(c => c.transcriptFull === null));
  assert.doesNotMatch(JSON.stringify(feed), /deviceId|audioSha256|audioName|全文末尾|RAW_PRIVATE/);
  const home = (await get(bridge, 'home')).body;
  assert.equal(home.counts.needsCheckCommands, 1);
  assert.equal(home.recentCommands.length, 3);
  for (const result of [noteResult, detail, linked, feed, search, home, (await post(bridge, 'sync', {})).body]) safe(result);
  const row = bridge.store.get({ ...device, commandId: command });
  bridge.store.removeAudio(row.audioName);
  assert.equal((await get(bridge, 'commands/' + command)).body.command.audioAvailable, false);
  assert.equal((await get(bridge, 'items/' + ref)).body.item.statusStages.audioState, 'received');
  bridge.store.db.prepare('UPDATE commands SET transcriptFull=NULL WHERE commandId=?').run(command);
  assert.equal((await get(bridge, 'commands/' + command)).body.command.transcriptFull, null);
});

test('sync uses durable monotonic seq across pages, edits within a millisecond, removals, outages and restarts', async t => {
  const dir = tempDir(t);
  const raw = projection();
  const open = () => createBridge({ dir, config, projector: () => raw, now: () => now,
    probe: async () => 2500, transcribe: async () => ({ text: '语音', speechMs: 800 }) });
  let bridge = open();
  const sync = async (cursor, options) => (await post(bridge, 'sync', { cursor, ...options })).body;
  let cursor;
  try {
    const a = await sync('', { limit: 2 });
    assert.equal(a.hasMore, true);
    assert.deepEqual(a.changes.map(e => e.seq), [1, 2]);
    const b = await sync(a.nextCursor, { limit: 2 });
    assert.equal(b.hasMore, false);
    assert.deepEqual(b.changes.map(e => e.seq), [3]);
    assert.deepEqual((await sync(b.nextCursor)).changes, []);
    raw.items[0].title = '同毫秒新标题';
    raw.items.pop();
    const edit = await sync(b.nextCursor);
    assert.deepEqual(edit.changes.map(e => e.seq), [4, 5]);
    assert.equal(edit.changes[0].item.title, '同毫秒新标题');
    assert.deepEqual(edit.removedRefs, ['cm:later']);
    assert.equal((await sync('0')).changes.length, 2);
    raw.sourceStatus.commitments = 'unavailable';
    const outage = await sync(edit.nextCursor);
    assert.deepEqual(outage.removedRefs, []);
    raw.sourceStatus.commitments = 'fresh';
    const back = await sync(outage.nextCursor);
    assert.equal(back.changes[0].ref, ref);
    assert.equal((await upload(bridge, command, { body: audio })).status, 202);
    await bridge.worker.idle();
    const voice = await sync(back.nextCursor, { collections: ['commands'] });
    assert.equal(voice.changes.length, 1);
    assert.equal(voice.changes[0].command.commandId, command);
    assert.equal(voice.changes[0].command.transcriptFull, null);
    cursor = voice.nextCursor;
    assert.equal((await get(bridge, 'home')).body.cursor, cursor);
    for (const invalid of ['-1', '99999', 'stale', '1.5']) {
      const reset = await sync(invalid);
      assert.equal(reset.cursorResetRequired, true);
      assert.equal(reset.nextCursor, '0');
      assert.deepEqual(reset.changes, []);
    }
    const persisted = JSON.stringify(bridge.store.db.prepare('SELECT * FROM change_events').all());
    assert.doesNotMatch(persisted, /同毫秒新标题|语音|等待确认|RAW_PRIVATE/);
  } finally { await bridge.close(); }
  bridge = open();
  try {
    const restarted = await sync(cursor);
    assert.deepEqual(restarted.changes, []);
    assert.equal(restarted.nextCursor, cursor);
    raw.items[0].versions.trackingVersion++;
    const change = await sync(cursor);
    assert.equal(change.changes.length, 1);
    assert.ok(change.changes[0].seq > Number(cursor));
  } finally { await bridge.close(); }
});

test('real Python subprocess projects authorized synthetic SQLite directly and degrades missing sources independently', async t => {
  const dir = tempDir(t);
  const state = tempDir(t);
  const db = new DatabaseSync(join(state, 'work.sqlite'));
  try {
    db.exec('PRAGMA journal_mode=WAL; CREATE TABLE works(id TEXT,actorId TEXT,audienceId TEXT,goal TEXT,state TEXT,updatedAt INTEGER)');
    db.prepare('INSERT INTO works VALUES(?,?,?,?,?,?)').run('demo', ownerDM.ownerActorId, ownerDM.ownerAudienceId,
      '目标 ' + dirty, 'running', now);
    const bridge = fixture(t, { dir, config: { ...config, ...ownerDM, frankStateDir: state } });
    const { body } = await get(bridge, 'home');
    safe(body);
    assert.equal(body.sourceStatus.works, 'fresh');
    assert.equal(body.sourceStatus.commitments, 'unavailable');
    assert.equal(body.sourceStatus.approvals, 'unavailable');
    assert.equal(body.counts.active, null);
    assert.equal(body.activeItems[0].itemRef, 'wk:demo');
    assert.equal(body.activeItems[0].statusStages.workState, 'running');
    assert.equal((await get(bridge, 'items/wk:demo')).body.item.itemRef, 'wk:demo');
  } finally { db.close(); }
});

test('migration preserves V1 history and is repeatable without fabricating a legacy full transcript', async t => {
  const dir = tempDir(t);
  const open = () => createBridge({ dir, config, now: () => now, probe: async () => 2500,
    transcribe: async () => ({ text: '旧记录', speechMs: 500 }) });
  const seed = open();
  let before;
  try {
    await upload(seed);
    await seed.worker.idle();
    before = await signed(seed, 'GET', '/v1/commands/' + command);
    seed.store.db.exec('ALTER TABLE commands DROP COLUMN transcriptFull; DROP TABLE command_links;' +
      'DROP TABLE pairing_tickets; DROP TABLE device_grants; DROP TABLE change_events; DROP TABLE action_receipts');
  } finally { await seed.close(); }
  for (let i = 0; i < 2; ++i) {
    const bridge = open();
    try {
      assert.deepEqual(await signed(bridge, 'GET', '/v1/commands/' + command), before);
      const result = (await get(bridge, 'commands/' + command)).body.command;
      assert.equal(result.transcriptPreview, '旧记录');
      assert.equal(result.transcriptFull, null);
      assert.equal(bridge.store.db.prepare('SELECT count(*) n FROM device_grants').get().n, 1);
      assert.deepEqual((await get(bridge, 'capabilities')).body.scopes, ['read_work', 'dispatch_voice', 'operate_tasks']);
    } finally { await bridge.close(); }
  }
});

test('a temporary command source error preserves item counts and emits no spurious deletion', async t => {
  const bridge = fixture(t, { projector: projection });
  await upload(bridge);
  await bridge.worker.idle();
  const { cursor } = (await get(bridge, 'home')).body;
  bridge.store.db.exec('ALTER TABLE commands RENAME TO unavailable_commands');
  const unreadable = (await get(bridge, 'home')).body;
  assert.equal(unreadable.sourceStatus.commands, 'unavailable');
  assert.equal(unreadable.counts.needsCheckCommands, null);
  assert.equal(unreadable.counts.decision, 1);
  assert.deepEqual((await post(bridge, 'sync', { cursor })).body.removedRefs, []);
  bridge.store.db.exec('ALTER TABLE unavailable_commands RENAME TO commands');
  const back = (await post(bridge, 'sync', { cursor })).body;
  assert.equal(back.sourceStatus.commands, 'fresh');
  assert.equal(back.changes[0].ref, command);
});

test('grant revoked during an in-flight projection prevents both disclosure and change indexing', async t => {
  const bridge = fixture(t, { projector: async () => {
    bridge.store.db.prepare('UPDATE device_grants SET revokedAt=?').run(now);
    return projection();
  } });
  assert.deepEqual(await get(bridge, 'home'), { status: 401, body: { error: 'UNVERIFIED_DEVICE' } });
  assert.equal(bridge.store.db.prepare('SELECT count(*) n FROM change_events').get().n, 0);
});

test('null updatedAt marks source unavailable and never emits null timestamps across wire', async t => {
  const broken = projection();
  broken.items.push({
    ...broken.items[0],
    itemRef: 'wk:broken', kind: 'work', bucket: 'active', updatedAt: null,
  });
  const bridge = fixture(t, { projector: () => broken });
  const { body } = await get(bridge, 'home');
  assert.equal(body.sourceStatus.works, 'unavailable');
  assert.equal(body.counts.active, null);
  assert.ok(body.activeItems.every(i => typeof i.updatedAt === 'string' && i.updatedAt.length > 0));
  assert.ok(!body.activeItems.some(i => i.itemRef === 'wk:broken'));
});
