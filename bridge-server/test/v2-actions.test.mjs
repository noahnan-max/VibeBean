import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createHmac, randomBytes, randomUUID } from 'node:crypto';
import { chmodSync, symlinkSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { sha256 } from '../src/auth.mjs';
import { loadConfig, validateConfig, writePrivateFile } from '../src/config.mjs';
import { classifyRisk } from '../src/risk-guard.mjs';
import { createBridge } from '../src/server.mjs';
import { command, config, device, fixture, liveConfig, now, ownerDM, tempDir, upload, v2 } from './helpers.mjs';

const cm = 'cm:commitment_' + '1'.repeat(32);
const wk = 'wk:work_2', esc = 'esc:E002';
const other = { deviceId: 'other-device', deviceSecret: 'c'.repeat(64) };
const privateData = 'Drucker ou_private /Users/demo/path Bearer PRIVATE abc';
const clean = value => assert.doesNotMatch(JSON.stringify(value), /Drucker|ou_private|Users|Bearer|PRIVATE|RAW_|b{64}/);
const get = (bridge, path, auth) => v2(bridge, 'GET', '/v2/' + path, undefined, auth);
const post = (bridge, path, data, auth) => v2(bridge, 'POST', '/v2/' + path, { idempotencyKey: randomUUID(), ...data }, auth);
const act = (bridge, ref, data, auth) => post(bridge, 'items/' + encodeURIComponent(ref) + '/actions', data, auth);
const promote = 'commands/' + command + '/promote';
const complete = { action: 'complete', expectedVersion: 12 };
const supplement = { action: 'supplement', text: '补充资料', expectedVersion: 32 };
const proxy = { origin: 'https://example.invalid', subjectHash: sha256('sample'), key: randomBytes(32).toString('base64url') };
const hmac = (key, message) => createHmac('sha256', key).update(message).digest('hex');

function snapshot() {
  const row = (itemRef, kind, businessVersion, workState, allowedActions) => ({
    itemRef, kind, bucket: 'active', title: '工作 ' + privateData, updatedAt: now, syncState: 'synced',
    versions: { businessVersion, trackingVersion: 4, contentVersion: 73 },
    statusStages: { workState, deliveryState: 'none' }, allowedActions,
  });
  return {
    sourceStatus: { commitments: 'fresh', works: 'fresh', escalations: 'fresh' },
    items: [
      row(cm, 'commitment', 12, 'ready', ['open_feishu', 'complete', 'ignore', 'reopen', 'park', 'resume',
        'supplement', 'retry_work', 'resolve', 'approve', 'RAW_BAD']),
      row(wk, 'work', 8, 'failed', ['supplement', 'cancel_work', 'retry_work', 'complete']),
      row(esc, 'escalation', null, 'none', ['open_feishu', 'resolve', 'cancel_escalation']),
    ],
    details: { [cm]: { linkedWorkId: 'work_1', linkedWorkVersion: 32, private: 'RAW_BAD' } },
  };
}

function setup(t, { devices = [device], respond, projector, ...options } = {}) {
  const raw = snapshot(), calls = [];
  const dir = tempDir(t), workbenchProxyPath = join(dir, 'proxy.json');
  writePrivateFile(workbenchProxyPath, JSON.stringify(proxy));
  const fetchImpl = async (url, req) => {
    calls.push({ url, ...req });
    return respond ? respond(raw, req) : Response.json({ result: { ignored: privateData } });
  };
  const bridge = fixture(t, { dir, config: { ...config, devices, workbenchProxyPath },
    projector: projector ?? (() => raw), workbench: { fetchImpl }, ...options });
  return { bridge, raw, calls, workbenchProxyPath };
}

test('all ten actions sign the exact 3094 path, seven lines and body and forward only the correct lock', async t => {
  const { bridge, raw, calls } = setup(t, { respond(state, req) {
    const body = JSON.parse(req.body);
    if (body.operation === 'settle_commitment' && body.action === 'complete') {
      state.items[0].bucket = 'completed';
      state.items[0].versions.businessVersion = body.expectedVersion + 1;
      return Response.json({ result: { status: 'owner_closed', version: body.expectedVersion + 1, ignored: privateData } });
    }
    return Response.json({ result: { ignored: privateData } });
  } });
  const [task, work] = raw.items;
  const closure = '/closure/commands';
  const commitmentRef = cm.slice(3);
  const nonces = new Set();
  async function verify(ref, data, route, payload) {
    const idempotencyKey = randomUUID();
    const { status, body } = await act(bridge, ref, { ...data, idempotencyKey });
    assert.equal(status, 200, JSON.stringify(body));
    assert.equal(body.ok, true);
    assert.equal(body.duplicate, false);
    assert.equal(body.itemRef, ref);
    assert.equal(body.action, data.action);
    assert.equal(body.item.itemRef, ref);
    if (data.action === 'complete') assert.equal(body.undoAction, 'reopen');
    clean(body);
    const { url, method, headers, redirect, body: bytes } = calls.at(-1);
    const path = '/workbench/api' + route;
    assert.equal(url, 'http://127.0.0.1:3094' + path);
    assert.equal(method, 'POST');
    assert.equal(redirect, 'error');
    const nonce = headers['x-frank-proxy-nonce'];
    assert.match(nonce, /^[a-f0-9]{32}$/);
    assert.ok(!nonces.has(nonce));
    nonces.add(nonce);
    const canonical = [method, path, String(now), nonce, proxy.origin, proxy.subjectHash, '1', bytes].join('\n');
    assert.deepEqual(headers, { 'content-type': 'application/json', 'x-frank-proxy-timestamp': String(now),
      'x-frank-proxy-origin': proxy.origin, 'x-frank-proxy-nonce': nonce, 'x-frank-proxy-csrf': '1',
      'x-frank-proxy-subject': proxy.subjectHash,
      'x-frank-proxy-signature': hmac(Buffer.from(proxy.key, 'base64url'), canonical) });
    assert.deepEqual(JSON.parse(bytes), route.endsWith('/cancel') ? payload : { ...payload, idempotencyKey });
  }
  for (const action of ['complete', 'ignore', 'reopen']) {
    task.versions.businessVersion = 12;
    task.bucket = action === 'reopen' ? 'ignored' : 'active';
    await verify(cm, { action, expectedVersion: 12, note: '核实', expectedTrackingVersion: 98 }, closure,
      { operation: 'settle_commitment', commitmentRef, action, expectedVersion: 12, note: '核实' });
  }
  task.versions.businessVersion = 12;
  task.bucket = 'active';
  await verify(cm, { action: 'park', expectedTrackingVersion: 4, reason: '等下周' }, closure,
    { operation: 'park', commitmentRef, expectedTrackingVersion: 4, reason: '等下周' });
  task.bucket = 'parked';
  await verify(cm, { action: 'resume', expectedTrackingVersion: 4 }, closure,
    { operation: 'resume', commitmentRef, expectedTrackingVersion: 4 });
  for (const action of ['resolve', 'cancel_escalation'])
    await verify(esc, { action, expectedContentVersion: 73, note: '已知悉' }, closure,
      { operation: 'resolve_escalation', code: 'E002', action: action === 'resolve' ? action : 'cancel',
        expectedVersion: 73, note: '已知悉' });
  await verify(cm, supplement, '/works/work_1/supplement', { text: supplement.text, expectedVersion: 32 });
  await verify(wk, { ...supplement, expectedVersion: 8 }, '/works/work_2/supplement',
    { text: supplement.text, expectedVersion: 8 });
  await verify(wk, { action: 'retry_work', expectedVersion: 8 }, '/works/work_2/resume', { expectedVersion: 8 });
  work.statusStages.workState = 'running';
  await verify(wk, { action: 'cancel_work', expectedVersion: 8 }, '/works/work_2/cancel', { expectedVersion: 8 });
  assert.equal(calls.length, 11);
  clean(bridge.store.db.prepare('SELECT * FROM action_receipts').all());
});

test('work state policy restricts both the displayed actions and actual requests, including linked supplements', async t => {
  const { bridge, calls, raw } = setup(t);
  const [task, work] = raw.items;
  for (const [state, allowed] of Object.entries({ ready: ['supplement'], failed: ['supplement', 'retry_work'],
    blocked: ['supplement', 'retry_work'], waiting_input: ['supplement'], cancelled: ['supplement'],
    queued: ['cancel_work'], running: ['cancel_work'], none: [] })) {
    work.statusStages.workState = task.statusStages.workState = state;
    const detail = (await get(bridge, 'items/' + wk)).body;
    assert.deepEqual(detail.item.allowedActions, allowed, state);
    if (state === 'blocked') assert.equal(detail.item.statusStages.workState, 'waiting_input');
    for (const action of ['supplement', 'retry_work', 'cancel_work']) {
      const before = calls.length;
      const result = await act(bridge, wk, { action, expectedVersion: 8, ...(action === 'supplement' && { text: '补' }) });
      assert.equal(result.status, allowed.includes(action) ? 200 : 409, state + action);
      assert.equal(calls.length - before, Number(allowed.includes(action)));
    }
    const link = (await get(bridge, 'items/' + cm)).body;
    assert.equal(link.linkedWorkId, 'work_1');
    assert.equal(link.linkedWorkVersion, 32);
    assert.equal(link.item.allowedActions.includes('supplement'), allowed.includes('supplement'));
    assert.equal((await act(bridge, cm, supplement)).status, allowed.includes('supplement') ? 200 : 409);
  }
  work.statusStages = { workState: 'blocked', deliveryState: 'unknown' };
  const before = calls.length;
  const blocked = await act(bridge, wk, { action: 'retry_work', expectedVersion: 8 });
  assert.equal(blocked.status, 409);
  assert.equal(blocked.body.error, 'DELIVERY_UNKNOWN_RETRY_BLOCKED');
  assert.deepEqual(blocked.body.item.allowedActions, ['supplement']);
  assert.equal(calls.length, before);
});

test('stale versions, incorrect lock families, forbidden actions and invalid text never reach 3094', async t => {
  const { bridge, raw, calls } = setup(t);
  for (const [ref, data] of [[cm, { ...complete, expectedVersion: 4 }], [cm, { ...supplement, expectedVersion: 12 }],
    [cm, { action: 'park', expectedTrackingVersion: 12 }], [esc, { action: 'resolve', expectedContentVersion: 12 }]]) {
    const { status, body } = await act(bridge, ref, data);
    assert.equal(status, 409);
    assert.equal(body.error, 'VERSION_CONFLICT');
    assert.equal(body.ok, false);
    assert.equal(body.item.itemRef, ref);
    clean(body);
  }
  for (const [ref, data] of [[cm, { action: 'complete', expectedTrackingVersion: 12 }],
    [cm, { action: 'park', expectedVersion: 4 }], [esc, { action: 'resolve', expectedVersion: 73 }],
    [cm, { ...complete, expectedVersion: '12' }], [wk, complete], [esc, complete],
    [cm, { ...supplement, text: ' ' }], [cm, { ...supplement, text: '文'.repeat(2001) }],
    [cm, { ...complete, note: '文'.repeat(401) }], [cm, { ...complete, sourceCommandId: command }],
    [cm, { action: 'park', expectedTrackingVersion: 4, reason: '文'.repeat(201) }], [cm, { ...complete, idempotencyKey: '' }],
    [cm, { ...complete, operation: 'run_sweep' }]]) {
    assert.equal((await act(bridge, ref, data)).status, 400, JSON.stringify(data).slice(0, 120));
  }
  assert.deepEqual(await act(bridge, 'ap:abc', complete), { status: 403, body: { error: 'APPROVAL_ACTION_FORBIDDEN' } });
  assert.equal((await act(bridge, 'wk:absent', supplement)).status, 404);
  raw.details[cm].linkedWorkId = '../unsafe';
  assert.equal((await get(bridge, 'items/' + cm)).body.linkedWorkVersion, null);
  assert.equal((await act(bridge, cm, supplement)).status, 409);
  raw.sourceStatus.commitments = 'stale';
  assert.deepEqual((await get(bridge, 'items/' + cm)).body.item.allowedActions, ['open_feishu']);
  assert.equal((await act(bridge, cm, complete)).status, 503);
  assert.equal(calls.length, 0);
});

test('3094 conflicts reproject the latest version or null and never relay upstream bodies', async t => {
  const { bridge, calls } = setup(t, { respond(raw) {
    raw.items[0].versions.businessVersion++;
    if (raw.items[0].versions.businessVersion === 14) raw.items = [];
    return Response.json({ error: { code: 'COMMITMENT_VERSION_CONFLICT', message: privateData }, item: 'RAW_ITEM' },
      { status: 409 });
  } });
  const first = await act(bridge, cm, complete);
  assert.equal(first.status, 409);
  assert.equal(first.body.error, 'VERSION_CONFLICT');
  assert.equal(first.body.item.versions.businessVersion, 13);
  clean(first);
  assert.deepEqual(await act(bridge, cm, { ...complete, expectedVersion: 13 }),
    { status: 409, body: { ok: false, error: 'VERSION_CONFLICT', item: null } });
  assert.equal(calls.length, 2);
});

test('100 simultaneous same-key requests forward once, replay after version change and refuse a changed payload', async t => {
  const started = Promise.withResolvers(), release = Promise.withResolvers();
  const { bridge, calls } = setup(t, { async respond(raw) {
    started.resolve();
    await release.promise;
    raw.items[0].versions.businessVersion++;
    raw.items[0].bucket = 'completed';
    return Response.json({ operation: 'settle_commitment', result: { status: 'owner_closed' } });
  } });
  const idempotencyKey = randomUUID(), data = { ...complete, idempotencyKey, note: '不应落库的备注' };
  const first = act(bridge, cm, data);
  await started.promise;
  try {
    const others = await Promise.all(Array.from({ length: 99 }, () => act(bridge, cm, data)));
    assert.ok(others.every(r => r.status === 409 && r.body.error === 'ACTION_IN_PROGRESS'));
    assert.equal((await act(bridge, cm, { ...data, note: '其它' })).body.error, 'IDEMPOTENCY_CONFLICT');
  } finally { release.resolve(); }
  const response = await first;
  assert.equal(response.status, 200);
  assert.equal(response.body.item.versions.businessVersion, 13);
  assert.deepEqual(response.body.item.allowedActions, ['open_feishu', 'reopen']);
  const replay = await act(bridge, cm, { note: data.note, idempotencyKey, ...complete });
  assert.deepEqual(replay.body, { ...response.body, duplicate: true });
  assert.deepEqual(await get(bridge, 'receipts/' + idempotencyKey), replay);
  assert.equal((await post(bridge, 'dispatch', { text: '其它', idempotencyKey })).body.error, 'IDEMPOTENCY_CONFLICT');
  assert.equal(calls.length, 1);
  const rows = bridge.store.db.prepare('SELECT * FROM action_receipts').all();
  assert.equal(rows.length, 1);
  assert.ok(!JSON.stringify(rows).includes(data.note));
});

test('proxy configuration is optional, absolute, private, rechecked and never serialized', async t => {
  const { bridge, workbenchProxyPath, calls } = setup(t);
  const dir = tempDir(t);
  const envKey = 'FRANK_BEAN_WORKBENCH_PROXY_PATH', previous = process.env[envKey];
  try {
    process.env[envKey] = workbenchProxyPath;
    writePrivateFile(join(dir, 'bridge.json'), JSON.stringify(config));
    assert.equal(loadConfig(dir).workbenchProxyPath, workbenchProxyPath);
  } finally {
    if (previous === undefined) delete process.env[envKey];
    else process.env[envKey] = previous;
  }
  assert.throws(() => validateConfig({ ...config, workbenchProxyPath: './proxy.json' }), /INVALID_CONFIG/);
  const caps = async () => (await get(bridge, 'capabilities')).body;
  assert.equal((await caps()).features.taskActions, true);
  assert.ok(!JSON.stringify(await caps()).includes(proxy.key));
  chmodSync(workbenchProxyPath, 0o644);
  assert.equal((await caps()).features.taskActions, false);
  assert.deepEqual((await get(bridge, 'items/' + cm)).body.item.allowedActions, ['open_feishu']);
  assert.equal((await act(bridge, cm, complete)).body.error, 'WORKBENCH_UNCONFIGURED');
  chmodSync(workbenchProxyPath, 0o600);
  writeFileSync(workbenchProxyPath, JSON.stringify({ ...proxy, key: 'bad' }));
  assert.equal((await caps()).features.taskActions, false);
  writeFileSync(workbenchProxyPath, JSON.stringify(proxy));
  const link = join(dir, 'link');
  symlinkSync(workbenchProxyPath, link);
  const linked = fixture(t, { config: { ...config, workbenchProxyPath: link }, projector: snapshot });
  assert.equal((await get(linked, 'capabilities')).body.features.taskActions, false);
  assert.equal(calls.length, 0);
});

test('explicit grants restrict every view and write independently, including revocation during projection', async t => {
  const read = { ...device, scopes: ['read_work'] };
  const voice = { ...other, scopes: ['dispatch_voice'] };
  const { bridge, calls } = setup(t, { devices: [read, voice] });
  const caps = (await get(bridge, 'capabilities')).body;
  assert.deepEqual(caps.scopes, read.scopes);
  assert.equal(caps.features.taskActions, false);
  assert.equal(caps.features.quickDispatch, false);
  for (const item of [(await get(bridge, 'items/' + cm)).body.item,
    (await get(bridge, 'home')).body.activeItems.find(i => i.itemRef === cm),
    (await post(bridge, 'items/search', {})).body.items.find(i => i.itemRef === cm),
    (await post(bridge, 'sync', {})).body.changes.find(c => c.ref === cm).item])
    assert.deepEqual(item.allowedActions, ['open_feishu']);
  assert.equal((await act(bridge, cm, complete)).status, 403);
  assert.equal((await post(bridge, 'dispatch', { text: '查询' })).status, 403);
  assert.equal((await post(bridge, promote, {})).status, 403);
  assert.equal((await post(bridge, 'dispatch', { text: '提醒我明天开会' }, voice)).body.outcome, 'dry_run');
  assert.equal((await get(bridge, 'home', voice)).status, 403);
  assert.equal(calls.length, 0);

  const revoked = setup(t, { projector() {
    revoked.bridge.store.db.exec("UPDATE device_grants SET status='revoked'");
    return snapshot();
  } });
  assert.equal((await act(revoked.bridge, cm, complete)).status, 401);
  assert.equal(revoked.calls.length, 0);
});

test('supplement links the owned recording only after the workbench accepts it', async t => {
  const { bridge, calls } = setup(t, { devices: [device, other] });
  await upload(bridge, command, { headers: { 'x-bean-mode': 'note' } });
  await bridge.worker.idle();
  const data = { ...supplement, sourceCommandId: command };
  assert.equal((await act(bridge, cm, data, other)).status, 404);
  assert.equal((await act(bridge, cm, { ...data, expectedVersion: 12 })).status, 409);
  assert.equal(bridge.store.commandLinks(device.deviceId, []).length, 0);
  const result = await act(bridge, cm, data);
  assert.equal(result.status, 200);
  assert.deepEqual(result.body.item.linkedCommandIds, [command]);
  assert.equal(calls.length, 1);
  assert.ok(!calls[0].body.includes(command));
  assert.deepEqual((await get(bridge, 'commands/' + command)).body.command.linkedItemRefs, [cm]);
  assert.equal(bridge.store.commandLinks(device.deviceId, [])[0].verified, true);
});

test('unknown workbench outcome stays quarantined on restart, successful responses remain replayable for 30 days', async t => {
  const dir = tempDir(t), workbenchProxyPath = join(dir, 'proxy.json');
  writePrivateFile(workbenchProxyPath, JSON.stringify(proxy));
  let count = 0, clock = now;
  const open = () => createBridge({ dir, config: { ...config, workbenchProxyPath }, now: () => clock,
    projector: snapshot, workbench: { async fetchImpl() {
      if (++count > 1) throw Error(privateData);
      return Response.json({ ok: true });
    } } });
  const first = { ...complete, idempotencyKey: randomUUID() };
  const second = { ...complete, idempotencyKey: randomUUID() };
  let bridge = open();
  try {
    assert.equal((await act(bridge, cm, first)).status, 200);
    assert.deepEqual(await act(bridge, cm, second), { status: 503, body: { error: 'WORKBENCH_UNREACHABLE' } });
  } finally { await bridge.close(); }
  bridge = open();
  try {
    bridge.start();
    assert.equal((await act(bridge, cm, first)).body.duplicate, true);
    assert.equal((await act(bridge, cm, second)).body.error, 'ACTION_OUTCOME_UNKNOWN');
    assert.equal(count, 2);
    clock += 30 * 86400_000;
    bridge.store.cleanup();
    assert.equal(bridge.store.db.prepare('SELECT count(*) n FROM action_receipts').get().n, 0);
  } finally { await bridge.close(); }
});

function voiceFixture(t, { publishStatus = 'card_message_readback_verified', finalize, ...options } = {}) {
  const calls = [], sessions = new Map();
  const transportSecret = 'test-transport-'.repeat(4), voiceBridgeSecret = 'test-voice-'.repeat(5);
  const fetchImpl = async (url, { method, redirect, headers, body }) => {
    const path = new URL(url).pathname;
    const data = JSON.parse(body), route = path.slice('/api/voice/'.length);
    calls.push({ route, data });
    assert.equal(url, 'http://127.0.0.1:3094/api/voice/' + route);
    assert.equal(method, 'POST');
    assert.equal(redirect, 'error');
    const grant = route === 'owner-grant';
    assert.equal(headers[grant ? 'x-frank-signature' : 'x-frank-voice-signature'],
      hmac(grant ? transportSecret : voiceBridgeSecret, [method, path, now, body].join('\n')));
    const ok = (data, status = 200) => Response.json({ ok: true, ...data }, { status });
    const { sessionId, meetingId } = data;
    const audience = { audienceTier: 'owner_private_voice', audienceRevision: 1, revocationEpoch: 0 };
    if (grant) return ok({ meetingId, grantToken: 'grant-' + meetingId, expiresAt: now + 30000 });
    if (route === 'sessions') {
      assert.equal(data.ownerGrantToken, 'grant-' + meetingId);
      assert.equal(data.requestedTier, audience.audienceTier);
      assert.equal(data.participantCount, 1);
      const id = randomUUID();
      sessions.set(id, meetingId);
      return ok({ sessionId: id, meetingId, ...audience, expiresAt: now + 60000 });
    }
    assert.ok(sessions.has(sessionId));
    if (route === 'meetings/finalize') {
      assert.equal(meetingId, sessions.get(sessionId));
      sessions.delete(sessionId);
      if (finalize) return finalize(data);
      return ok({ finalizationId: 'final-1', reviewPackageId: 'review-1', candidateCount: 1, publishStatus,
        duplicate: false, raw: privateData });
    }
    const job = { sessionId, ...audience, jobId: 'job-' + sessionId };
    if (route === 'research') return ok({ ...job, status: 'ready' }, 202);
    assert.equal(route, 'research/status');
    return ok({ ...job, status: 'ready', allowedChannels: ['owner_dm'], detailText: '核对结果 ' + privateData });
  };
  const bridge = fixture(t, { config: liveConfig, voice: { transportSecret, voiceBridgeSecret, fetchImpl }, ...options });
  return { bridge, calls, sessions };
}

test('candidate uses a separate one-shot session, preserves 500 characters, and never ends a shared query session', async t => {
  const { bridge, calls, sessions } = voiceFixture(t);
  assert.equal((await get(bridge, 'capabilities')).body.features.quickDispatch, true);
  const query = await post(bridge, 'dispatch', { mode: 'auto', text: '今天有哪些待办？' });
  assert.equal(query.body.outcome, 'answered');
  assert.match(query.body.reply, /核对结果/);
  clean(query.body);
  const text = '提醒我明天整理会议纪要。第二句\n后续内容'.padEnd(500, '事');
  const data = { mode: 'auto', text, dueDate: '2026-12-18', idempotencyKey: randomUUID() };
  assert.equal(classifyRisk(text).riskLevel, 'R3');
  const card = await post(bridge, 'dispatch', data);
  assert.equal(card.status, 200);
  assert.equal(card.body.outcome, 'candidate_card_sent');
  assert.equal(card.body.finalizationId, 'final-1');
  assert.equal(card.body.reviewPackageId, 'review-1');
  assert.equal(card.body.publishStatus, 'card_message_readback_verified');
  assert.equal(card.body.duplicate, false);
  clean(card);
  const request = calls.at(-1);
  assert.equal(request.route, 'meetings/finalize');
  assert.equal(request.data.idempotencyKey, data.idempotencyKey);
  assert.equal(request.data.actionCandidates.length, 1);
  const [candidate] = request.data.actionCandidates;
  assert.equal(candidate.title, '提醒我明天整理会议纪要');
  assert.equal(candidate.kind, 'owner_todo');
  assert.equal(candidate.dueDate, data.dueDate);
  assert.equal(candidate.action, text);
  assert.equal(candidate.quote, text);
  assert.equal(candidate.ownerOpenId, undefined);
  const replay = await post(bridge, 'dispatch', data);
  assert.deepEqual(replay.body, { ...card.body, duplicate: true });
  assert.equal((await post(bridge, 'dispatch', { ...data, mode: 'query' })).body.error, 'IDEMPOTENCY_CONFLICT');
  const draft = await post(bridge, 'dispatch', { text: '起草一份周会通知', mode: 'auto' });
  assert.equal(draft.body.outcome, 'answered');
  assert.equal(draft.body.riskLevel, 'R2');
  assert.deepEqual(calls.map(c => c.route), ['owner-grant', 'sessions', 'research', 'research/status',
    'owner-grant', 'sessions', 'meetings/finalize', 'research', 'research/status']);
  assert.notEqual(calls[2].data.sessionId, request.data.sessionId);
  assert.equal(calls[2].data.sessionId, calls[7].data.sessionId);
  assert.deepEqual([...sessions.keys()], [calls[2].data.sessionId]);
  const rows = bridge.store.db.prepare('SELECT * FROM action_receipts').all();
  clean(rows);
  assert.ok(!JSON.stringify(rows).includes(text));
});

test('personal intent is narrowly recognized, each new candidate opens a new session, dry runs never call Frank', async t => {
  const { bridge, calls } = voiceFixture(t, { publishStatus: 'sent' });
  const examples = ['帮我记一下，周五前核对样品进度', '帮我记个任务周五前跟进林晨的 Roadmap', '明天提醒我核对合同',
    '给我建一个待办，整理会议纪要', '添加个人待办，读书', '为我设置一个提醒', '个人待办：核对明天的日历',
    '提醒我跟进林晨的新品计划', '提醒：核对进度', '请提醒我明天跟进合同', '给我设置一个提醒明天核对合同',
    '提醒一下我周一带电脑', '给我设一个明早的提醒'];
  for (const text of examples)
    assert.equal((await post(bridge, 'dispatch', { text })).body.outcome, 'candidate_card_sent', text);
  const finalize = calls.filter(c => c.route === 'meetings/finalize');
  assert.equal(finalize.length, examples.length);
  assert.equal(new Set(finalize.map(c => c.data.sessionId)).size, examples.length);
  assert.equal((await post(bridge, 'dispatch', { text: '明天提醒我核对合同', mode: 'query' })).body.outcome, 'needs_confirmation');
  for (const text of ['查看我的待办', '列一下我的待办', '帮我查一下提醒事项', '起草一份催办文案', '起草通知邮件',
    '起草一份给客户的回复草稿'])
    assert.equal((await post(bridge, 'dispatch', { text })).body.outcome, 'answered', text);
  const dry = fixture(t, { voice: { fetchImpl: () => assert.fail('unexpected voice request') } });
  for (const text of examples) {
    const { body } = await post(dry, 'dispatch', { text });
    assert.equal(body.outcome, 'dry_run');
    assert.equal(body.finalizationId, null);
    assert.equal(body.publishStatus, null);
  }
});

test('R4, external contact, non-owner writes and negations cannot be laundered through any V2 mode', async t => {
  const { bridge, calls } = voiceFixture(t);
  for (const [level, phrases] of Object.entries({
    R4: ['同意', '批准', '驳回', '通过', '确认', '审批报销', '请打款', '转账', '记一下，转 账给同事',
      '提醒我删除数据', '生产发布', '改权限', '不要给客户支付定金', '记个任务，清空记录', '帮我记一下，批准',
      '给林晨转100元', '帮我记一下，转给李四200块'],
    R3: ['帮我记一下，给林晨发消息', '提醒我联系同事', '提醒张三明天交付', '提醒我老板开会',
      '提醒我和林晨开会', '通知同事开会', '起草后联系负责人', '转告销售部', '记个任务，群发到飞书',
      '提醒我转发这条消息', '发给客户', '发送到群里', '告诉王总', '群发通知', '邀请同事参会',
      '给林晨建个任务', '记一下，建群讨论', '记一下，发布新品', '记一下，修改日期', '帮我取消订单',
      '提醒我明天预订机票', '请取消刚才那个', '提醒我，执行脚本', '记一下，安排一场会议', '提醒我，提交报告',
      '给小王记一下明天开会', '帮同事加个待办', '帮我发一份材料给林晨', '请林晨明天开会', '帮我问问张三进度',
      '新建一个待办给林晨', '拉一个群讨论', '给林晨打个电话', '提醒我在群里说一声'],
  })) {
    for (const text of phrases) for (const mode of ['auto', 'todo', 'query']) {
      const result = await post(bridge, 'dispatch', { text, mode });
      assert.equal(result.body.outcome, 'needs_confirmation', mode + text);
      assert.equal(result.body.riskLevel, level, mode + text);
      assert.equal(result.body.finalizationId, null);
    }
  }
  for (const text of ['别提醒我开会', '不用记这个待办', '先别记一下这个任务'])
    assert.equal((await post(bridge, 'dispatch', { text, mode: 'todo' })).body.outcome, 'needs_confirmation');
  assert.equal(calls.length, 0);
});

test('invalid dates, modes and text fail before opening a grant, with distinct todo and query length limits', async t => {
  const { bridge, calls } = voiceFixture(t);
  for (const mode of ['auto', 'todo']) {
    const tooLong = await post(bridge, 'dispatch', { mode, text: '记一下'.padEnd(501, '文') });
    assert.deepEqual(tooLong, { status: 400, body: { error: 'TEXT_TOO_LONG_FOR_TODO' } });
  }
  for (const data of [{ mode: 'query', text: '查'.repeat(2001) }, { mode: 'todo', text: '文' },
    { text: '   ' }, { text: 1234 }, { text: '日历', mode: 'other' }, { text: '日历', dueDate: '2026-02-29' },
    { text: '日历', dueDate: 'not-a-date' }, { text: '日历', idempotencyKey: '' }])
    assert.equal((await post(bridge, 'dispatch', data)).status, 400);
  assert.equal(calls.length, 0);
  const query = '核'.repeat(2000);
  assert.equal((await post(bridge, 'dispatch', { mode: 'query', text: query })).body.outcome, 'answered');
  assert.equal(calls.find(c => c.route === 'research').data.query, query);
  for (const text of ['核对', '首行\n详情', '评'.repeat(500)]) {
    assert.equal((await post(bridge, 'dispatch', { mode: 'todo', text })).body.outcome, 'candidate_card_sent');
    const candidate = calls.at(-1).data.actionCandidates[0];
    assert.equal(candidate.action, text);
    assert.equal(candidate.quote, text);
    assert.equal(candidate.title, text.split('\n')[0].slice(0, 64));
  }
});

test('promote rechecks device, binding, full archived note, length, risk and idempotency without mutating it', async t => {
  const { bridge, calls } = voiceFixture(t, { config: { ...liveConfig, devices: [device, other] },
    transcribe: async () => ({ text: '记一下核对合同'.padEnd(500, '字'), speechMs: 600 }) });
  const key = { deviceId: device.deviceId, commandId: command };
  await upload(bridge, command, { headers: { 'x-bean-mode': 'note' } });
  await bridge.worker.idle();
  const note = bridge.store.get(key);
  assert.equal(note.note.length, 500);
  assert.equal((await post(bridge, promote, {}, other)).status, 404);
  assert.equal((await post(bridge, promote, { text: '替换原文' })).status, 400);
  assert.equal(calls.length, 0);
  const request = { idempotencyKey: randomUUID(), mode: 'auto', dueDate: null };
  const first = await post(bridge, promote, request);
  assert.equal(first.body.outcome, 'candidate_card_sent');
  assert.equal(first.body.sourceCommandId, command);
  assert.equal(calls.at(-1).data.actionCandidates[0].quote, note.note);
  assert.deepEqual((await post(bridge, promote, request)).body, { ...first.body, duplicate: true });
  assert.equal((await get(bridge, 'receipts/' + request.idempotencyKey, other)).status, 404);
  assert.deepEqual(bridge.store.get(key), note);
  const update = text => bridge.store.db.prepare('UPDATE commands SET note=?').run(text);
  update(note.note + '字');
  assert.deepEqual(await post(bridge, promote, {}), { status: 400, body: { error: 'TEXT_TOO_LONG_FOR_TODO' } });
  update('记一下'.padEnd(400, '字') + '联系客户');
  assert.equal((await post(bridge, promote, { mode: 'todo' })).body.outcome, 'needs_confirmation');
  update('请打款');
  assert.equal((await post(bridge, promote, { mode: 'query' })).body.riskLevel, 'R4');
  update('');
  assert.equal((await post(bridge, promote, {})).body.error, 'TRANSCRIPT_REQUIRED');
  assert.equal(calls.length, 3);
  update('查看日程'.padEnd(2000, '文'));
  assert.equal((await post(bridge, promote, { mode: 'query' })).body.outcome, 'answered');
  assert.equal(calls.find(c => c.route === 'research').data.query.length, 2000);
  bridge.store.db.exec("UPDATE commands SET deliveryBinding='different'");
  assert.equal((await post(bridge, promote, {})).status, 404);
});

test('prepared-only and unknown publication never claim delivery, lost responses never trigger another finalize', async t => {
  for (const publishStatus of ['prepared_only', 'unknown']) {
    const { bridge } = voiceFixture(t, { publishStatus });
    const result = await post(bridge, 'dispatch', { text: '记一下复盘' });
    assert.equal(result.body.outcome, 'needs_confirmation');
    assert.equal(result.body.publishStatus, publishStatus);
  }
  const { bridge, calls } = voiceFixture(t, { finalize() { throw Error(privateData); } });
  const data = { text: '提醒我复盘', idempotencyKey: randomUUID() };
  assert.deepEqual(await post(bridge, 'dispatch', data), { status: 503, body: { error: 'VOICE_REQUEST_FAILED' } });
  assert.equal((await post(bridge, 'dispatch', data)).body.error, 'ACTION_OUTCOME_UNKNOWN');
  assert.equal(calls.filter(c => c.route === 'meetings/finalize').length, 1);
});

test('real projector, HTTP router and workbench agree on blocked versus waiting_input and current delivery state', async t => {
  const dir = tempDir(t), frankStateDir = tempDir(t), workbenchProxyPath = join(dir, 'proxy.json');
  writePrivateFile(workbenchProxyPath, JSON.stringify(proxy));
  const db = new DatabaseSync(join(frankStateDir, 'work.sqlite'));
  let calls = 0;
  try {
    db.exec('PRAGMA journal_mode=WAL; CREATE TABLE works(id TEXT,actorId TEXT,audienceId TEXT,goal TEXT,state TEXT,' +
      'updatedAt INTEGER,version INTEGER,inputRevision INTEGER); CREATE TABLE actions(workId TEXT,inputRevision INTEGER,state TEXT)');
    db.prepare('INSERT INTO works VALUES (?,?,?,?,?,?,?,?)')
      .run('work_2', ownerDM.ownerActorId, ownerDM.ownerAudienceId, '核对合同', 'waiting_input', now, 8, 3);
    const bridge = fixture(t, { dir, config: { ...config, ...ownerDM, frankStateDir, workbenchProxyPath },
      workbench: { async fetchImpl(url) {
        calls++;
        assert.equal(url, 'http://127.0.0.1:3094/workbench/api/works/work_2/resume');
        db.exec("UPDATE works SET version=9,state='queued'");
        return Response.json({ work: { id: 'work_2', version: 9 } });
      } } });
    const retry = () => act(bridge, wk, { action: 'retry_work', expectedVersion: 8 });
    const waiting = await retry();
    assert.equal(waiting.status, 409);
    assert.deepEqual(waiting.body.item.allowedActions, ['supplement']);
    db.exec("UPDATE works SET state='blocked'; INSERT INTO actions VALUES ('work_2',3,'unknown')");
    assert.equal((await retry()).body.error, 'DELIVERY_UNKNOWN_RETRY_BLOCKED');
    db.exec('UPDATE actions SET inputRevision=2');
    const detail = (await get(bridge, 'items/' + wk)).body;
    assert.equal(detail.item.statusStages.workState, 'waiting_input');
    assert.deepEqual(detail.item.allowedActions, ['supplement', 'retry_work']);
    const resumed = await retry();
    assert.equal(resumed.status, 200);
    assert.equal(resumed.body.item.versions.businessVersion, 9);
    assert.deepEqual(resumed.body.item.allowedActions, ['cancel_work']);
    assert.equal(calls, 1);
  } finally { db.close(); }
});

test('revocation after a successful workbench write prevents disclosure and never frees the submitted key', async t => {
  const { bridge, calls } = setup(t, { respond() {
    bridge.store.db.exec("UPDATE device_grants SET status='revoked'");
    return Response.json({ ok: true });
  } });
  const data = { ...complete, idempotencyKey: randomUUID() };
  assert.deepEqual(await act(bridge, cm, data), { status: 401, body: { error: 'UNVERIFIED_DEVICE' } });
  bridge.store.db.exec("UPDATE device_grants SET status='active'");
  const replay = await act(bridge, cm, data);
  assert.equal(replay.body.duplicate, true);
  assert.equal(replay.body.item, null);
  assert.equal(calls.length, 1);
});

test('an existing P1 database gains receipt ownership on restart and interrupted requests cannot run twice', async t => {
  const dir = tempDir(t);
  const open = () => createBridge({ dir, config, now: () => now });
  const seed = open();
  try { seed.store.db.exec('ALTER TABLE action_receipts DROP COLUMN deviceId'); }
  finally { await seed.close(); }
  const bridge = open();
  try {
    const fields = bridge.store.db.prepare('PRAGMA table_info(action_receipts)').all().map(row => row.name);
    assert.ok(fields.includes('deviceId'));
    const data = { text: '记一下复盘', idempotencyKey: randomUUID() };
    assert.equal((await post(bridge, 'dispatch', data)).body.outcome, 'dry_run');
    bridge.store.db.exec("UPDATE action_receipts SET state='in_progress',resultJson=NULL");
    bridge.start();
    assert.equal((await post(bridge, 'dispatch', data)).body.error, 'ACTION_OUTCOME_UNKNOWN');
  } finally { await bridge.close(); }
});

test('B01 payment, callback, file sharing and account provisioning are blocked across all dispatch and promote modes', async t => {
  const { bridge, calls } = voiceFixture(t);
  await upload(bridge, command, { headers: { 'x-bean-mode': 'note' } });
  await bridge.worker.idle();
  const cases = [
    ['给供应商付尾款', 'R4'],
    ['给客户回个电话', 'R3'],
    ['把这份文件共享给项目组', 'R3'],
    ['给小王开个账号', 'R4'],
  ];
  for (const [text, expectedLevel] of cases) {
    bridge.store.db.prepare('UPDATE commands SET note=?').run(text);
    for (const mode of ['auto', 'todo', 'query']) {
      const dispatched = await post(bridge, 'dispatch', { text, mode });
      assert.equal(dispatched.status, 200, mode + text);
      assert.equal(dispatched.body.outcome, 'needs_confirmation', mode + text);
      assert.equal(dispatched.body.riskLevel, expectedLevel, mode + text);
      assert.equal(dispatched.body.finalizationId, null);
      const promoted = await post(bridge, promote, { mode });
      assert.equal(promoted.status, 200, 'promote:' + mode + text);
      assert.equal(promoted.body.outcome, 'needs_confirmation', 'promote:' + mode + text);
      assert.equal(promoted.body.riskLevel, expectedLevel, 'promote:' + mode + text);
      assert.equal(promoted.body.finalizationId, null);
    }
  }
  assert.equal(calls.length, 0);
});

test('B02 mid-flight device revocation during voice handshake aborts before sessions, research or finalize', async t => {
  for (const [revokeOn, data, forbiddenRoutes] of [
    ['owner-grant', { text: '记一下核对明天的合同', mode: 'todo' }, ['sessions', 'meetings/finalize']],
    ['sessions', { text: '记一下核对明天的合同', mode: 'todo' }, ['meetings/finalize']],
    ['owner-grant', { text: '今天有哪些待办？', mode: 'query' }, ['sessions', 'research', 'research/status']],
  ]) {
    const calls = [];
    const transportSecret = 'test-transport-'.repeat(4), voiceBridgeSecret = 'test-voice-'.repeat(5);
    let bridge;
    const fetchImpl = async (url, { body }) => {
      const route = new URL(url).pathname.slice('/api/voice/'.length);
      const payload = JSON.parse(body);
      calls.push(route);
      if (route === revokeOn) bridge.store.db.exec("UPDATE device_grants SET status='revoked'");
      const audience = { audienceTier: 'owner_private_voice', audienceRevision: 1, revocationEpoch: 0 };
      if (route === 'owner-grant')
        return Response.json({ ok: true, meetingId: payload.meetingId, grantToken: 'grant-1', expiresAt: now + 30000 });
      if (route === 'sessions')
        return Response.json({ ok: true, sessionId: randomUUID(), meetingId: payload.meetingId, ...audience, expiresAt: now + 60000 });
      assert.fail('unexpected upstream route after revocation: ' + route);
    };
    bridge = fixture(t, { config: liveConfig, voice: { transportSecret, voiceBridgeSecret, fetchImpl } });
    const res = await post(bridge, 'dispatch', data);
    assert.equal(res.status, 401, revokeOn + ':' + data.mode);
    assert.equal(res.body.error, 'UNVERIFIED_DEVICE');
    for (const forbidden of forbiddenRoutes) assert.ok(!calls.includes(forbidden), forbidden);
  }
});

test('B04 undoAction is suppressed when re-projected state or version no longer matches our mutation', async t => {
  const { bridge, raw } = setup(t, { respond(state, req) {
    const body = JSON.parse(req.body);
    if (body.operation === 'settle_commitment' && body.action === 'complete') {
      // Simulate complete 12 -> 13 immediately followed by a desktop mutation to ignored v15 before re-projection.
      state.items[0].bucket = 'ignored';
      state.items[0].versions.businessVersion = 15;
      return Response.json({ result: { status: 'owner_closed', version: 13 } });
    }
    if (body.operation === 'park') {
      state.items[0].bucket = 'parked';
      state.items[0].versions.trackingVersion = 6;
      return Response.json({ result: { followState: 'parked', trackingVersion: 5 } });
    }
    return Response.json({ ok: true });
  } });
  const racedComplete = await act(bridge, cm, complete);
  assert.equal(racedComplete.status, 200);
  assert.equal(racedComplete.body.undoAction, null);
  raw.items[0].bucket = 'active';
  raw.items[0].versions.trackingVersion = 4;
  const racedPark = await act(bridge, cm, { action: 'park', expectedTrackingVersion: 4 });
  assert.equal(racedPark.status, 200);
  assert.equal(racedPark.body.undoAction, null);

  // When 3094 omits an authoritative version/trackingVersion, never guess expectedVersion + 1 for undoAction.
  const noVersion = setup(t, { respond(state, req) {
    const body = JSON.parse(req.body);
    if (body.operation === 'settle_commitment' && body.action === 'complete') {
      state.items[0].bucket = 'completed';
      state.items[0].versions.businessVersion = 13;
    }
    if (body.operation === 'park') {
      state.items[0].bucket = 'parked';
      state.items[0].versions.trackingVersion = 5;
    }
    return Response.json({ ok: true });
  } });
  const completeNoVer = await act(noVersion.bridge, cm, complete);
  assert.equal(completeNoVer.status, 200);
  assert.equal(completeNoVer.body.undoAction, null);
  noVersion.raw.items[0].bucket = 'active';
  noVersion.raw.items[0].versions.trackingVersion = 4;
  const parkNoVer = await act(noVersion.bridge, cm, { action: 'park', expectedTrackingVersion: 4 });
  assert.equal(parkNoVer.status, 200);
  assert.equal(parkNoVer.body.undoAction, null);
});
