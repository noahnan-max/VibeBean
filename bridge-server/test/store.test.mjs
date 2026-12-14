import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { chmodSync, existsSync, lstatSync, readdirSync, readFileSync, symlinkSync, unlinkSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { sha256 } from '../src/auth.mjs';
import { errorCode, pairingConfig, privateDirectory, readPrivateFile, validateConfig, writePrivateFile } from '../src/config.mjs';
import { deliveryBinding, Store } from '../src/store.mjs';
import { createBridge } from '../src/server.mjs';
import { audio, command, config, device, fixture, liveConfig, now, ownerDM, tempDir, upload } from './helpers.mjs';

const day = 86400000;
const dryBinding = sha256(JSON.stringify(['dry_run', '', '', '', '']));
const meta = i => ({
  deviceId: device.deviceId, commandId: String(i).padStart(16, '0'), audioSha256: sha256(audio),
  recordingId: String(i), recordedAt: now, reportedMs: 1200, serialHash: null, mode: 'command', deliveryBinding: dryBinding,
});

test('no host/port override, no weak devices, pairing generated in memory, private files only', t => {
  const { pairing, config: generated } = pairingConfig('iphone-test', ownerDM);
  assert.match(pairing.deviceSecret, /^[a-f0-9]{64}$/);
  assert.equal(generated.devices[0].deviceSecret, pairing.deviceSecret);
  assert.notEqual(pairingConfig('iphone-test', ownerDM).pairing.deviceSecret, pairing.deviceSecret);
  assert.equal(generated.adapter, 'voice_bridge');
  assert.equal(generated.feishuUserDmEnabled, false);
  assert.equal(generated.maxCommandAgeSeconds, 7200);
  for (const overrides of [{ host: '0.0.0.0' }, { port: 0 }, { devices: [device, device] },
    { devices: [{ ...device, deviceSecret: 'not-valid' }] }, { maxCommandAgeSeconds: 0 },
    { adapter: 'feishu_user_dm' }]) {
    assert.throws(() => validateConfig({ ...config, ...overrides }));
  }
  const dir = tempDir(t);
  const path = join(dir, 'synthetic.txt');
  writePrivateFile(path, 'no sensitive information');
  assert.equal(lstatSync(path).mode & 0o777, 0o600);
  assert.equal(lstatSync(dir).mode & 0o777, 0o700);
  assert.throws(() => writePrivateFile(path, 'new'));
  chmodSync(path, 0o644);
  assert.throws(() => readPrivateFile(path), /PRIVATE_FILE_REQUIRED/);
  chmodSync(dir, 0o755);
  assert.throws(() => privateDirectory(dir), /PRIVATE_DIRECTORY_REQUIRED/);
  assert.equal(errorCode(new Error('do not log this')), 'INTERNAL_ERROR');
});

test('only dry_run allows missing owner DM settings and init-config accepts all four pins', t => {
  assert.equal(validateConfig(config).adapter, 'dry_run');
  for (const adapter of ['voice_bridge', 'feishu_user_dm']) {
    const input = { ...liveConfig, adapter, feishuUserDmEnabled: true };
    assert.equal(validateConfig(input).adapter, adapter);
    for (const invalid of [{ profile: '' }, { profile: '--user' }, { ownerAudienceId: 'ou_direct' },
      { ownerAudienceId: 'oc_ab' }, { ownerAudienceId: 'oc_' + 'a'.repeat(101) },
      { ownerActorId: undefined }, { ownerActorId: 'oc_chat' }, { ownerActorId: 'ou_a/b' },
      { expectedTenantKey: undefined }, { expectedTenantKey: '   ' }, { expectedTenantKey: 123 }]) {
      assert.throws(() => validateConfig({ ...input, ...invalid }), /OWNER_DM_CONFIG_REQUIRED/);
    }
  }
  const dir = tempDir(t);
  const cli = fileURLToPath(new URL('../src/cli.mjs', import.meta.url));
  const args = [cli, 'init-config', '--dir', dir, '--device-id', 'mock-phone',
    '--profile', ownerDM.profile, '--owner-audience-id', ownerDM.ownerAudienceId];
  const incomplete = spawnSync(process.execPath, args, { encoding: 'utf8' });
  assert.equal(incomplete.status, 1);
  assert.match(incomplete.stderr, /OWNER_DM_CONFIG_REQUIRED/);
  assert.deepEqual(readdirSync(dir), []);
  const child = spawnSync(process.execPath, [...args, '--owner-actor-id', ownerDM.ownerActorId,
    '--expected-tenant-key', ownerDM.expectedTenantKey], { encoding: 'utf8' });
  assert.equal(child.status, 0, child.stderr);
  assert.deepEqual(readdirSync(dir).sort(), ['bridge.json', 'pairing.json']);
});

test('cancel before PUT survives restart, wins over expiry, and unused tombstones expire after 30 days', async t => {
  const dir = tempDir(t);
  let clock = now;
  const seed = new Store(dir, () => clock);
  try {
    for (const row of [meta(1), meta(1), meta(2)]) assert.equal(seed.cancel(row), 'cancelled');
    assert.equal(seed.get(meta(1)), undefined);
  } finally { seed.close(); }
  const store = new Store(dir, () => clock);
  t.after(() => store.close());
  clock += 30 * day - 1;
  store.recover(dryBinding);
  store.cleanup();
  const count = () => store.db.prepare('SELECT count(*) n FROM cancellations').get().n;
  assert.equal(count(), 2);
  const cancelled = await store.receive(meta(1), audio, async () => 1200, 7200000);
  assert.equal(cancelled.status, 'cancelled');
  assert.equal(cancelled.audioName, null);
  assert.deepEqual(readdirSync(store.audioDir), []);
  clock++;
  store.cleanup();
  assert.equal(count(), 0);
  assert.equal(store.get(meta(1)).status, 'cancelled');
  const later = await store.receive({ ...meta(2), recordedAt: clock }, audio, async () => 1200, 7200000);
  assert.equal(later.status, 'queued');
});

test('a dispatching command with a sent or unknown receipt cannot be overwritten by cancellation', async t => {
  const store = new Store(tempDir(t), () => now);
  t.after(() => store.close());
  for (const [i, state] of ['sent', 'unknown'].entries()) {
    await store.receive(meta(i + 1), audio, async () => 1200, 7200000);
    const row = store.claim();
    store.dispatch(row, '请付款', 'R4');
    store.reserveDelivery(row, 'bean-test-' + i, '请确认');
    store.recordDelivery(row, state);
    if (state === 'sent') assert.equal(store.cancel(row), 'dispatching');
    else assert.throws(() => store.cancel(row), { code: 'DELIVERY_IN_PROGRESS', status: 409 });
    assert.equal(store.get(row).status, 'dispatching');
  }
  assert.equal(store.db.prepare('SELECT count(*) n FROM cancellations').get().n, 0);
  store.recover(dryBinding);
  assert.equal(store.get(meta(1)).status, 'needs_confirmation');
  assert.equal(store.get(meta(2)).status, 'failed');
  assert.equal(store.get(meta(2)).errorCode, 'DELIVERY_UNKNOWN');
  // Once settled, neither a delivered confirmation nor an uncertain delivery can be rewritten to cancelled.
  assert.equal(store.cancel(meta(1)), 'needs_confirmation');
  assert.equal(store.cancel(meta(2)), 'failed');
  assert.equal(store.get(meta(2)).status, 'failed');
  assert.equal(store.get(meta(2)).errorCode, 'DELIVERY_UNKNOWN');
  assert.equal(store.db.prepare('SELECT count(*) n FROM cancellations').get().n, 0);
});

test('switching from dry_run to live quarantines queued and interrupted work without replaying it', async t => {
  const dir = tempDir(t);
  const seed = new Store(dir, () => now);
  try {
    for (let i = 1; i <= 5; i++) {
      await seed.receive(meta(i), audio, async () => 1200, 7200000);
      if (i === 5) break;
      const row = seed.claim();
      if (i === 1) seed.finish(row, 'completed');
      if (i === 2) seed.cancel(row);
      if (i === 3) seed.dispatch(row, '已转写', 'R1');
    }
  } finally { seed.close(); }
  const unexpected = t.mock.fn(() => { throw new Error('unexpected work'); });
  const bridge = fixture(t, { dir, config: liveConfig, transcribe: unexpected, runLark: unexpected,
    voice: { transportSecret: 'x'.repeat(64), fetchImpl: unexpected } });
  await bridge.worker.idle();
  assert.equal(bridge.store.get(meta(1)).status, 'completed');
  assert.equal(bridge.store.get(meta(2)).status, 'cancelled');
  for (const i of [3, 4, 5]) {
    const row = bridge.store.get(meta(i));
    assert.equal(row.deliveryBinding, dryBinding);
    assert.equal(row.status, 'expired_manual_review');
    assert.equal(row.errorCode, 'DELIVERY_BINDING_CHANGED');
  }
  assert.equal(unexpected.mock.callCount(), 0);
});

test('legacy migration keeps history and never assigns current permissions to unbound work', async t => {
  const dir = tempDir(t);
  const seed = new Store(dir, () => now);
  try {
    await seed.receive(meta(1), audio, async () => 1200, 7200000);
    seed.finish(seed.claim(), 'completed');
    await seed.receive(meta(2), audio, async () => 1200, 7200000);
    seed.db.exec(`ALTER TABLE commands DROP COLUMN deliveryBinding; DROP TABLE cancellations;
      DROP TABLE card_records; DROP TABLE card_events`);
  } finally { seed.close(); }
  for (let i = 0; i < 2; i++) {
    const upgraded = new Store(dir, () => now);
    try {
      upgraded.recover(dryBinding);
      const column = upgraded.db.prepare('PRAGMA table_info(commands)').all().find(c => c.name === 'deliveryBinding');
      assert.equal(column.notnull, 1);
      for (const name of ['card_records', 'card_events']) {
        assert.equal(upgraded.db.prepare('PRAGMA table_list').all().find(t => t.name === name).strict, 1);
      }
      assert.equal(upgraded.getCardRecord(meta(1)), undefined);
      assert.equal(upgraded.claimCardEvent('test-migration'), i === 0);
      assert.equal(upgraded.get(meta(1)).status, 'completed');
      assert.equal(upgraded.get(meta(1)).audioSha256, sha256(audio));
      assert.equal(upgraded.get(meta(2)).status, 'expired_manual_review');
      assert.equal(upgraded.get(meta(2)).errorCode, 'DELIVERY_BINDING_CHANGED');
      assert.equal(upgraded.claim(), undefined);
      assert.equal(upgraded.cancel(meta(3)), 'cancelled');
    } finally { upgraded.close(); }
  }
});

test('card migration preserves old replies and prevents re-creating legacy todos across upgrades', t => {
  const dir = tempDir(t);
  const url = 'https://applink.feishu.cn/client/todo/detail?guid=old';
  const old = new Store(dir, () => now);
  try {
    old.db.exec(`DROP TABLE card_records;
      CREATE TABLE card_records (
        deviceId TEXT NOT NULL, commandId TEXT NOT NULL, messageId TEXT NOT NULL, deliveryBinding TEXT NOT NULL,
        kind TEXT NOT NULL, riskLevel TEXT NOT NULL, transcript TEXT NOT NULL, fullReply TEXT NOT NULL,
        recordedAt INTEGER NOT NULL, refreshedAt INTEGER, taskGuid TEXT, taskUrl TEXT,
        createdAt INTEGER NOT NULL, updatedAt INTEGER NOT NULL, PRIMARY KEY(deviceId,commandId)
      ) STRICT`);
    for (const [i, guid, link] of [[1, null, null], [2, 'old', url], [3, 'partial', null]]) {
      old.db.prepare(`INSERT INTO card_records VALUES (?,?,?,?,'reply','R1','查日程','旧回复',?,NULL,?,?,?,?)`)
        .run(meta(i).deviceId, meta(i).commandId, 'om_old', dryBinding, now, guid, link, now, now);
    }
  } finally { old.close(); }

  for (let i = 0; i < 2; i++) {
    const store = new Store(dir, () => now);
    try {
      const columns = store.db.prepare('PRAGMA table_info(card_records)').all();
      assert.deepEqual(columns.filter(c => ['todoState', 'patchPending', 'pendingNote'].includes(c.name))
        .map(c => [c.name, c.type, c.notnull, c.dflt_value]), [
        ['todoState', 'TEXT', 1, "'none'"], ['patchPending', 'INTEGER', 1, '0'], ['pendingNote', 'TEXT', 0, null],
      ]);
      assert.equal(store.getCardRecord(meta(1)).fullReply, '旧回复');
      assert.equal(store.getCardRecord(meta(2)).todoState, 'created');
      assert.equal(store.getCardRecord(meta(2)).taskUrl, url);
      assert.equal(store.getCardRecord(meta(3)).todoState, 'unknown');
      for (const key of [meta(2), meta(3)]) assert.equal(store.reserveCardTodo(key), false);
      if (i === 0) {
        const row = store.getCardRecord(meta(1));
        assert.deepEqual([row.todoState, row.patchPending, row.pendingNote], ['none', 0, null]);
        assert.equal(store.reserveCardTodo(row), true);
        assert.equal(store.getCardRecord(row).todoState, 'creating');
        assert.equal(store.getCardRecord(row).patchPending, 1);
        assert.equal(store.reserveCardTodo(row), false);
      } else {
        store.recover(dryBinding);
        const row = store.getCardRecord(meta(1));
        assert.equal(row.todoState, 'unknown');
        assert.equal(row.patchPending, 1);
        assert.equal(store.reserveCardTodo(row), false);
        assert.throws(() => store.db.exec("UPDATE card_records SET todoState='bad'"), /CHECK/);
      }
    } finally { store.close(); }
  }
});

test('card events expire atomically and card expiry uses send time even after refresh and todo creation', async t => {
  let clock = now;
  const store = new Store(tempDir(t), () => clock);
  t.after(() => store.close());
  const card = { ...meta(1), messageId: 'om_test', kind: 'reply', riskLevel: 'R1', transcript: '查日程',
    fullReply: '原回复' };
  await store.receive(meta(1), audio, async () => 1200, 7200000);
  store.finish(store.claim(), 'completed');
  await store.receive(meta(2), audio, async () => 1200, 7200000);
  store.saveCardRecord(card);
  store.saveCardRecord({ ...card, ...meta(2) });
  store.saveCardRecord({ ...card, ...meta(3) });
  assert.equal(store.claimCardEvent('event'), true);
  assert.equal(store.claimCardEvent('event'), false);
  assert.equal(store.claimCardEvent('short', 100), true);
  clock += 99;
  assert.equal(store.claimCardEvent('short', 100), false);
  clock++;
  assert.equal(store.claimCardEvent('short', 100), true);
  clock = now + day;
  store.cleanup();
  assert.equal(store.get(card).audioName, null);
  store.updateCardReply(card, '新回复', '新');
  assert.equal(store.get(card).replyPreview, '新');
  assert.equal(store.getCardRecord(card).refreshedAt, clock);
  assert.equal(store.getCardRecord(card).fullReply, '新回复');
  const task = { taskGuid: 'test', taskUrl: 'https://applink.feishu.cn/client/todo/detail?guid=test' };
  clock = now + 10 * day;
  assert.ok(store.reserveCardTodo(card));
  store.finishCardTodo(card, 'created', task);
  store.saveCardRecord(card);
  clock = now + 14 * day;
  store.cleanup();
  const current = store.getCardRecord(card);
  assert.equal(current.todoState, 'created');
  assert.equal(current.taskGuid, task.taskGuid);
  assert.equal(current.taskUrl, task.taskUrl);
  assert.equal(current.fullReply, '新回复');
  assert.equal(current.createdAt, now);
  assert.equal(current.updatedAt, now + 10 * day);
  clock++;
  store.cleanup();
  assert.equal(store.getCardRecord(card), undefined);
  assert.ok(store.getCardRecord(meta(2)));
  assert.equal(store.getCardRecord(meta(3)), undefined);
  clock = now + 30 * day;
  store.cleanup();
  assert.equal(store.getCardRecord(card), undefined);
  assert.equal(store.get(card).replyPreview, '新');
  assert.ok(store.getCardRecord(meta(2)));
  assert.deepEqual(store.db.prepare('SELECT eventId FROM card_events').all().map(e => e.eventId), ['short']);
  assert.equal(store.claimCardEvent('event'), true);
});

test('admission binds all five settings and the running worker rejects mismatches independently of recovery', async t => {
  const unexpected = t.mock.fn(() => { throw new Error('unexpected external call'); });
  const bridge = fixture(t, { config: liveConfig, runLark: unexpected,
    voice: { transportSecret: 'x'.repeat(64), fetchImpl: unexpected },
    transcribe: async () => ({ text: '', speechMs: 0 }) });
  await upload(bridge);
  await bridge.worker.idle();
  const admitted = bridge.store.get({ ...device, commandId: command });
  assert.equal(admitted.deliveryBinding, sha256(JSON.stringify(
    ['voice_bridge', 'mock-bot', 'oc_testowner', 'ou_testowner', 'tenant-test'])));
  assert.equal(admitted.status, 'ignored_silence');
  const changes = [{ adapter: 'dry_run' }, { profile: 'different' }, { ownerAudienceId: 'oc_else' },
    { ownerActorId: 'ou_else' }, { expectedTenantKey: 'other' }];
  for (const [i, change] of changes.entries()) {
    const row = { ...meta(i + 1), deliveryBinding: deliveryBinding({ ...liveConfig, ...change }) };
    await bridge.store.receive(row, audio, async () => 1200, 7200000);
    bridge.worker.wake();
    await bridge.worker.idle();
    const result = bridge.store.get(row);
    assert.equal(result.status, 'expired_manual_review');
    assert.equal(result.errorCode, 'DELIVERY_BINDING_CHANGED');
  }
  assert.equal(unexpected.mock.callCount(), 0);
});

test('abrupt child exit recovers queued/ASR/dispatch work and never repeats an attempted delivery', async t => {
  const dir = tempDir(t);
  const seed = `
    import { Store } from '${new URL('../src/store.mjs', import.meta.url).href}';
    const store = new Store(process.argv[1], () => ${now});
    const rows = JSON.parse(process.argv[2]);
    for (const [index, row] of rows.entries()) {
      await store.receive(row, Buffer.from('OggS-synthetic-test-audio'), async () => 1200, 7200000);
      if (index === 5) break;
      const claimed = store.claim();
      if (index === 0) continue;
      store.dispatch(claimed, '已转写', index === 4 ? 'R4' : 'R1');
      if (index === 1) continue;
      store.reserveDelivery(claimed, 'bean-test-' + index, '回执测试');
      if (index === 2) store.recordDelivery(claimed, 'sent');
    }
    await store.receive({ ...rows[0], commandId: '1111222233334444' },
      Buffer.from('OggS-synthetic-test-audio'), () => process.exit(0), 7200000);
  `;
  const rows = Array.from({ length: 6 }, (_, i) => meta(i + 1));
  const child = spawnSync(process.execPath, ['--input-type=module', '-e', seed, dir, JSON.stringify(rows)],
    { encoding: 'utf8', timeout: 10000 });
  assert.equal(child.status, 0, child.stderr);
  assert.equal(readdirSync(join(dir, 'audio')).length, 7);
  let transcripts = 0;
  const bridge = createBridge({ dir, config, now: () => now + 1000, transcribe: async () => {
    transcripts++;
    return { text: '恢复后查询', speechMs: 900 };
  } });
  try {
    bridge.start();
    await bridge.worker.idle();
    assert.equal(readdirSync(bridge.store.audioDir).length, 6);
    const restored = rows.map(row => bridge.store.get(row));
    assert.deepEqual(restored.map(row => row.status),
      ['completed', 'completed', 'completed', 'failed', 'failed', 'completed']);
    assert.equal(transcripts, 3);
    assert.equal(bridge.store.delivery(rows[2]), 'sent');
    for (const n of [3, 4]) {
      assert.equal(bridge.store.delivery(rows[n]), 'unknown');
      assert.equal(restored[n].errorCode, 'DELIVERY_UNKNOWN');
    }
  } finally { await bridge.close(); }
});

test('24h/7d retention removes managed files only, preserving idempotency records, links and active work', async t => {
  const dir = tempDir(t);
  let clock = now;
  const store = new Store(dir, () => clock);
  try {
    const statuses = ['completed', 'ignored_silence', 'failed', 'needs_confirmation',
      'expired_manual_review', 'cancelled', 'completed', 'queued'];
    const files = [];
    for (const [index, status] of statuses.entries()) {
      const row = await store.receive(meta(index + 1), audio, async () => 1200, 7200000);
      const file = store.audioPath(row.audioName);
      assert.equal(lstatSync(file).mode & 0o777, 0o600);
      files.push(file);
      if (status !== 'queued') store.finish(store.claim(), status);
    }
    const unrelated = join(store.audioDir, 'unrelated.ogg');
    writeFileSync(unrelated, 'untouched', { mode: 0o600 });
    unlinkSync(files[6]);
    symlinkSync(unrelated, files[6]);
    assert.throws(() => store.audioPath('../unrelated.ogg'), /INVALID_AUDIO_PATH/);
    clock = now + day - 1;
    assert.equal(store.cleanup().removed, 0);
    clock++;
    assert.deepEqual(store.cleanup(), { removed: 3, skipped: 1 });
    assert.deepEqual(files.map(existsSync), [false, false, true, true, true, false, true, true]);
    assert.equal(store.get(meta(1)).audioSha256, sha256(audio));
    assert.equal(store.get(meta(1)).audioName, null);
    clock = now + 7 * day;
    assert.deepEqual(store.cleanup(), { removed: 3, skipped: 1 });
    assert.deepEqual(files.map(existsSync), [false, false, false, false, false, false, true, true]);
    assert.equal(readFileSync(unrelated, 'utf8'), 'untouched');
    assert.equal(lstatSync(files[6]).isSymbolicLink(), true);
  } finally { store.close(); }
});
