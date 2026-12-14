import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createHash, createHmac, randomUUID } from 'node:crypto';
import timers, { setImmediate } from 'node:timers/promises';
import { createCardActions } from '../src/card-actions.mjs';
import { createDelivery } from '../src/feishu-delivery.mjs';
import { deliveryBinding } from '../src/store.mjs';
import { command, device, fixture, http, liveConfig, now, path, signed, tempDir, upload } from './helpers.mjs';

const route = '/internal/card-action';
const transportSecret = 'card-test-secret-'.repeat(3);
const hmac = (key, data) => createHmac('sha256', key).update(data).digest('hex');
const cardKey = hmac(transportSecret, 'frank.bean_card.v1');
const ids = { deviceId: device.deviceId, commandId: command };
const messageId = 'om_card_test';
const event = { ...ids, messageId, eventId: 'click-1', action: 'refresh', tenantKey: liveConfig.expectedTenantKey,
  actorId: liveConfig.ownerActorId, audienceId: liveConfig.ownerAudienceId };
const record = { ...ids, messageId, deliveryBinding: deliveryBinding(liveConfig), kind: 'reply', riskLevel: 'R1',
  transcript: '明天有什么日程', fullReply: '原结果', recordedAt: now };
const taskUrl = 'https://applink.feishu.cn/client/todo/detail?guid=task-1';
const taskReceipt = { ok: true, identity: 'user', data: { guid: 'task-1', url: taskUrl } };
const unknownNote = '待办创建状态尚未确认，请先到飞书任务核对，避免重复创建。';
const windowMs = 14 * 86_400_000;
const bot = { ok: true, identity: 'bot' };
const chat = { ...bot, data: { owner_id: liveConfig.ownerActorId, chat_id: liveConfig.ownerAudienceId,
  tenant_key: liveConfig.expectedTenantKey, external: false, chat_mode: 'p2p' } };
const value = (args, flag) => args[args.indexOf(flag) + 1];
const toast = content => ({ ok: true, toast: { type: 'info', content } });
const buttons = card => card.body.elements.find(el => el.columns?.[0].elements?.[0].tag === 'button')
  .columns.map(column => column.elements[0]);

function actionRequest(fields = {}, { ts = String(now), body = JSON.stringify({ ...event, ...fields }),
  signature = hmac(cardKey, ['POST', route, ts, body].join('\n')), headers } = {}) {
  return { body, headers: {
    'content-type': 'application/json', 'x-bean-card-timestamp': ts, 'x-bean-card-signature': signature, ...headers,
  } };
}

function post(bridge, fields, options) {
  return http(bridge, 'POST', route, actionRequest(fields, options));
}

function setup(t, { query = () => '新结果', lookup = () => chat, create = () => taskReceipt,
  patch = () => bot, ...options } = {}) {
  const queries = [], lookups = [], tasks = [], patches = [], sent = [], logs = [];
  const session = { sessionId: 'test', audienceTier: 'owner_private_voice', audienceRevision: 1, revocationEpoch: 1 };
  const fetchImpl = async (url, { body, signal }) => {
    const { meetingId, query: text } = JSON.parse(body);
    const result = (data, status = 200) => Response.json({ ok: true, ...data }, { status });
    const expiresAt = (options.now?.() ?? now) + 300_000;
    switch (new URL(url).pathname) {
      case '/api/voice/owner-grant': return result({ meetingId, expiresAt, grantToken: 'test' });
      case '/api/voice/sessions': return result({ meetingId, expiresAt, ...session });
      case '/api/voice/research':
        queries.push(text);
        return result({ ...session, status: 'queued', jobId: 'test-job' }, 202);
      case '/api/voice/research/status': {
        const reply = await query(signal);
        if (reply instanceof Response) return reply;
        return result({ ...session, status: 'ready', jobId: 'test-job', allowedChannels: ['owner_dm'], detailText: reply });
      }
      default: throw new Error('unexpected voice request');
    }
  };
  const runLark = async (file, args, { signal } = {}) => {
    assert.equal(file, 'lark-cli');
    if (args[2] === 'api') {
      lookups.push(args);
      return lookup(signal);
    }
    if (args[3] === '+messages-send') {
      sent.push(JSON.parse(value(args, '--content')));
      return { ...bot, data: { message_id: messageId, chat_id: liveConfig.ownerAudienceId } };
    }
    if (args[2] === 'task') {
      tasks.push(args);
      return create(signal);
    }
    const data = JSON.parse(value(args, '--data'));
    patches.push({ args, card: JSON.parse(data.content) });
    return patch(signal);
  };
  const bridge = fixture(t, { config: liveConfig, runLark, voice: { transportSecret, fetchImpl },
    transcribe: async () => ({ text: record.transcript, speechMs: 1000 }), log: code => logs.push(code), ...options });
  return { bridge, queries, lookups, tasks, patches, sent, logs };
}

test('local callback rejects browser and proxy headers before mode or authentication checks', async t => {
  const dry = fixture(t);
  assert.equal((await post(dry)).status, 404);
  const disabled = createCardActions({ config: liveConfig, transportSecret: 'x'.repeat(39) });
  assert.throws(() => disabled.checkHeaders({}), { status: 503 });
  const { bridge } = setup(t);
  for (const name of ['Origin', 'X-Forwarded-For', 'X-Real-IP', 'Forwarded', 'Via']) {
    for (const target of [dry, bridge]) {
      const request = await post(target, {}, { headers: { [name]: '' }, signature: 'bad' });
      assert.deepEqual(request, { status: 403, body: { error: 'BROWSER_OR_PROXY_FORBIDDEN' } });
    }
  }
  assert.equal((await http(bridge, 'GET', route)).status, 404);
  assert.equal((await http(bridge, 'POST', route, { headers: { 'content-length': '8193' } })).status, 413);
  assert.equal((await http(bridge, 'POST', route, { chunks: [Buffer.alloc(8192), Buffer.from('x')] })).status, 413);
  assert.equal((await http(bridge, 'POST', route)).status, 401);
});

test('HMAC covers exact bytes and path, enforces both time boundaries and claims only accepted events', async t => {
  const { bridge, queries } = setup(t);
  bridge.store.saveCardRecord(record);
  const raw = JSON.stringify({ ...event, eventId: '事件一' }, null, 2);
  const body = raw + ' '.repeat(8192 - Buffer.byteLength(raw));
  for (const ts of [now - 60001, now + 60001, '123', '123456789012a'])
    assert.equal((await post(bridge, {}, { ts: String(ts), body })).status, 401);
  for (const signature of ['zz', '0'.repeat(64), hmac(transportSecret, ['POST', route, now, body].join('\n')),
    hmac(cardKey, ['POST', route, now, raw].join('\n')), hmac(cardKey, ['POST', '/', now, body].join('\n'))])
    assert.equal((await post(bridge, {}, { signature, body })).status, 401);
  assert.equal((await post(bridge, {}, { body: body + 'x' })).status, 413);
  assert.equal((await post(bridge, {}, { body: 'invalid' })).status, 400);
  assert.equal((await post(bridge, {}, { headers: { 'x-bean-card-timestamp': [String(now), String(now)] } })).status, 400);
  assert.equal((await post(bridge, {}, { body, ts: String(now - 60000) })).body.card.type, 'raw');
  await bridge.cardActions.idle();
  assert.deepEqual(await post(bridge, {}, { body, ts: String(now + 60000) }),
    { status: 200, body: toast('已收到本次点击，无需重复操作。') });
  assert.equal(queries.length, 1);
});

test('invalid identities, mismatched records and high-risk transcripts cannot consume events or trigger work', async t => {
  const { bridge, queries, lookups, patches, tasks } = setup(t);
  const { store } = bridge;
  for (const fields of [{ eventId: '  ' }, { eventId: 'x'.repeat(129) }, { eventId: 1 }, { messageId: 'om_x' },
    { messageId: 'om_abc/' }, { commandId: [] }, { commandId: 'invalid' }, { deviceId: null }, { action: 'approve' }])
    assert.equal((await post(bridge, fields)).status, 400);
  for (const fields of [{}, { deliveryBinding: 'stale' }, { kind: 'confirmation' }, { riskLevel: 'R3' },
    { riskLevel: 'R4' }, { transcript: '同意付款' }]) {
    const commandId = randomUUID();
    if (Object.keys(fields).length) store.saveCardRecord({ ...record, ...fields, commandId });
    for (const action of ['refresh', 'create_todo'])
      assert.equal((await post(bridge, { commandId, action })).status, 403);
  }
  store.saveCardRecord(record);
  for (const fields of [{ tenantKey: 'different' }, { actorId: 'ou_other' }, { audienceId: 'oc_else' },
    { messageId: 'om_else' }, { deviceId: 'other-device' }, { commandId: randomUUID() }])
    assert.equal((await post(bridge, fields)).status, 403);
  await bridge.cardActions.idle();
  assert.equal(store.db.prepare('SELECT count(*) n FROM card_events').get().n, 0);
  assert.deepEqual([queries, lookups, patches, tasks], [[], [], [], []]);
});

test('loading callbacks persist recovery state synchronously, before any asynchronous work', async t => {
  const dir = tempDir(t);
  const { bridge, queries, lookups, tasks, patches } = setup(t, { dir });
  const todo = { ...record, commandId: randomUUID(), messageId: 'om_todo' };
  for (const [key, action, index] of [[record, 'refresh', 0], [todo, 'create_todo', 1]]) {
    bridge.store.saveCardRecord(key);
    const { headers, body } = actionRequest({ action, commandId: key.commandId, messageId: key.messageId,
      eventId: randomUUID() });
    const response = bridge.cardActions.handle(headers, Buffer.from(body));
    const saved = bridge.store.getCardRecord(key);
    assert.ok(buttons(response.card.data)[index].disabled);
    assert.equal(saved.patchPending, 1);
    assert.equal(saved.todoState, action === 'refresh' ? 'none' : 'creating');
  }
  await bridge.close();
  assert.deepEqual([queries, lookups, tasks, patches], [[], [], [], []]);

  const next = setup(t, { dir });
  await next.bridge.cardActions.idle();
  assert.equal(next.patches.length, 2);
  assert.equal(next.bridge.store.getCardRecord(todo).todoState, 'unknown');
  for (const { card } of next.patches) assert.doesNotMatch(JSON.stringify(card), /刷新中|创建待办中/);
  assert.deepEqual([next.queries, next.lookups, next.tasks], [[], [], []]);
});

test('upload pins a sanitized message, refresh returns immediately, coalesces clicks and patches the same card', async t => {
  const started = Promise.withResolvers();
  const reply = Promise.withResolvers();
  let initial = true;
  const { bridge, queries, sent, patches, logs } = setup(t, {
    transcribe: async () => ({ text: '查一下日程 token=private', speechMs: 900 }),
    query: () => {
      if (initial) return '原结果 /Users/example/private';
      started.resolve();
      return reply.promise;
    },
  });
  await upload(bridge);
  await bridge.worker.idle();
  initial = false;
  const saved = bridge.store.getCardRecord(ids);
  assert.equal(saved.messageId, messageId);
  assert.equal(saved.deliveryBinding, deliveryBinding(liveConfig));
  assert.equal(saved.transcript, '查一下日程 〔已隐藏〕');
  assert.equal(saved.fullReply, '原结果 〔本地位置〕');
  assert.equal(saved.riskLevel, 'R1');
  assert.equal(saved.recordedAt, now);
  assert.equal(saved.refreshedAt, null);
  assert.equal(saved.patchPending, 0);
  assert.equal(sent[0].header.text_tag_list[0].text.content, '查询中');
  assert.doesNotMatch(JSON.stringify(sent[0]), /button|原结果|private/);
  assert.equal(patches.length, 1);
  assert.equal(value(patches[0].args, '--message-id'), saved.messageId);
  assert.deepEqual(buttons(patches[0].card)[0].behaviors[0].value, { namespace: 'frank_bean_card', action: 'refresh',
    device_id: ids.deviceId, command_id: ids.commandId });

  const { status, body } = await post(bridge);
  assert.equal(status, 200);
  assert.deepEqual(body.toast, toast('正在重新查询最新数据，完成后自动更新卡片…').toast);
  assert.equal(body.card.type, 'raw');
  assert.ok(buttons(body.card.data)[0].disabled);
  assert.equal(body.card.data.header.text_tag_list[0].text.content, '刷新中');
  await started.promise;
  assert.deepEqual((await post(bridge, { eventId: 'click-2' })).body, toast('正在刷新最新数据，请稍候…'));
  assert.deepEqual((await post(bridge)).body, toast('已收到本次点击，无需重复操作。'));
  assert.equal(patches.length, 1);
  assert.equal(bridge.store.getCardRecord(ids).fullReply, saved.fullReply);
  assert.equal(bridge.store.getCardRecord(ids).patchPending, 1);
  reply.resolve('## 新结果\nClara 整理 token=private /Users/example/private ' + transportSecret + '内容'.repeat(200));
  await bridge.cardActions.idle();
  assert.equal(queries.length, 2);
  assert.equal(queries[1], saved.transcript);
  const updated = bridge.store.getCardRecord(ids);
  assert.equal(updated.patchPending, 0);
  assert.equal(updated.pendingNote, null);
  assert.equal(updated.refreshedAt, now);
  assert.match(updated.fullReply, /^\*\*新结果\*\*/);
  assert.doesNotMatch(updated.fullReply, /Clara|private|card-test-secret|\/Users/);
  assert.equal((await signed(bridge, 'GET', path)).body.replyPreview, updated.fullReply.slice(0, 199) + '…');
  assert.equal(sent.length, 1);
  assert.equal(patches.length, 2);
  const { args, card } = patches[1];
  assert.deepEqual(args, ['--profile', liveConfig.profile, 'im', 'messages', 'patch', '--as', 'bot',
    '--message-id', messageId, '--data', JSON.stringify({ content: JSON.stringify(card) }), '--format', 'json']);
  assert.equal(buttons(card)[0].text.content, '重新查最新');
  assert.doesNotMatch(JSON.stringify(card), /刷新中|原结果|private|Clara|card-test-secret/);
  assert.match(JSON.stringify(card), /新结果/);
  assert.deepEqual(logs, []);
});

test('busy refresh rolls back to the previous reply and existing todo without leaking upstream errors', async t => {
  const { bridge, patches } = setup(t, { query: () => new Response('private', { status: 429 }) });
  bridge.store.saveCardRecord({ ...record, taskGuid: 'task-1', taskUrl });
  const before = bridge.store.getCardRecord(ids);
  assert.equal((await post(bridge)).status, 200);
  await bridge.cardActions.idle();
  assert.deepEqual(bridge.store.getCardRecord(ids), before);
  const { card } = patches[0];
  assert.match(JSON.stringify(card), /原结果/);
  assert.doesNotMatch(JSON.stringify(card), /private|刷新中/);
  assert.equal(card.body.elements.at(-2).text.content, '本次刷新超时或繁忙，已保留上次结果，可稍后重试。');
  assert.equal(buttons(card)[0].text.content, '重新查最新');
  assert.equal(buttons(card)[1].behaviors[0].default_url, taskUrl);
});

test('a failed first query remains retryable through a todo and a failed refresh, then updates the same card', async t => {
  let busy = true;
  const { bridge, queries, tasks, sent, patches } = setup(t, {
    query: () => busy ? new Response('token=private /Users/example/job', { status: 429 }) : '最新日程 /Users/example/result',
  });
  await upload(bridge);
  await bridge.worker.idle();
  const row = bridge.store.get(ids);
  assert.equal(row.status, 'failed');
  assert.equal(row.errorCode, 'VOICE_RESEARCH_BUSY');
  assert.equal(row.replyPreview, '');
  assert.equal(bridge.store.getCardRecord(ids).fullReply, '');
  assert.equal(bridge.store.getCardRecord(ids).patchPending, 0);
  assert.equal(patches[0].card.header.template, 'orange');
  assert.match(patches[0].card.body.elements[1].content, /忙/);
  assert.equal(buttons(patches[0].card)[0].text.content, '重新查最新');

  const todo = await post(bridge, { action: 'create_todo', eventId: 'todo' });
  assert.ok(buttons(todo.body.card.data)[1].disabled);
  await bridge.cardActions.idle();
  assert.equal(tasks.length, 1);
  assert.equal(value(tasks[0], '--description'), record.transcript);
  assert.equal(patches[1].card.header.template, 'orange');
  assert.equal(buttons(patches[1].card)[1].behaviors[0].default_url, taskUrl);

  const failed = await post(bridge);
  assert.ok(buttons(failed.body.card.data)[0].disabled);
  await bridge.cardActions.idle();
  assert.equal(patches[2].card.header.template, 'orange');
  assert.doesNotMatch(JSON.stringify(patches[2].card), /已保留上次结果/);
  assert.equal(bridge.store.get(ids).replyPreview, '');
  busy = false;
  assert.equal((await post(bridge, { eventId: 'success' })).status, 200);
  await bridge.cardActions.idle();
  assert.equal(queries.length, 3);
  assert.equal(sent.length, 1);
  assert.equal(patches.length, 4);
  for (const { args, card } of patches) {
    assert.equal(value(args, '--message-id'), messageId);
    assert.doesNotMatch(JSON.stringify(card), /private|\/Users|VOICE_RESEARCH_BUSY/);
  }
  assert.equal(patches[3].card.header.template, 'grey');
  assert.equal(buttons(patches[3].card)[1].behaviors[0].default_url, taskUrl);
  const latest = '最新日程 〔本地位置〕';
  assert.equal(patches[3].card.body.elements[1].content, latest);
  assert.equal(bridge.store.getCardRecord(ids).fullReply, latest);
  assert.equal(bridge.store.getCardRecord(ids).patchPending, 0);
  assert.equal((await signed(bridge, 'GET', path)).body.replyPreview, latest);
});

test('cancel aborts the active query and only patches the verified card to a non-interactive cancellation', async t => {
  const started = Promise.withResolvers();
  const reply = Promise.withResolvers();
  let patchSignal;
  const { bridge, queries, sent, patches, tasks } = setup(t, {
    query: signal => { started.resolve(signal); return reply.promise; },
    patch: signal => { patchSignal = signal; return bot; },
  });
  await upload(bridge);
  const querySignal = await started.promise;
  const result = await signed(bridge, 'POST', path + '/cancel');
  reply.resolve('不应展示的迟到答案');
  assert.deepEqual(result, { status: 200, body: { ok: true, commandId: command, status: 'cancelled', cancelled: true } });
  assert.ok(querySignal.aborted);
  await bridge.worker.idle();
  await bridge.cardActions.idle();
  assert.equal(bridge.store.get(ids).status, 'cancelled');
  assert.equal(bridge.store.db.prepare('SELECT count(*) n FROM cancellations').get().n, 1);
  const saved = bridge.store.getCardRecord(ids);
  assert.deepEqual([saved.kind, saved.fullReply, saved.patchPending, saved.pendingNote], ['cancelled', '', 0, null]);
  assert.equal(patchSignal.aborted, false);
  assert.equal(value(patches[0].args, '--message-id'), messageId);
  assert.equal(patches[0].card.header.title.content, '本次查询已取消');
  assert.equal(patches[0].card.body.elements[1].content, '你已取消这次语音查询。');
  assert.doesNotMatch(JSON.stringify(patches), /迟到答案|button|callback|open_url/);
  for (const action of ['refresh', 'create_todo']) assert.equal((await post(bridge, { action })).status, 403);
  assert.equal((await signed(bridge, 'POST', path + '/cancel')).body.cancelled, true);
  assert.deepEqual([queries.length, sent.length, patches.length, tasks.length], [1, 1, 1, 0]);
});

test('a failed cancellation PATCH recovers only the cancellation, including after restart', async t => {
  const dir = tempDir(t);
  const started = Promise.withResolvers();
  const { bridge, patches } = setup(t, { dir, retryDelaysMs: [], patch: () => ({ ok: false }),
    query: signal => new Promise((_, reject) => {
      signal.addEventListener('abort', () => reject(signal.reason), { once: true });
      started.resolve();
    }) });
  await upload(bridge);
  await started.promise;
  assert.equal((await signed(bridge, 'POST', path + '/cancel')).body.status, 'cancelled');
  await bridge.worker.idle();
  await bridge.cardActions.idle();
  const saved = bridge.store.getCardRecord(ids);
  assert.deepEqual([saved.kind, saved.patchPending, saved.pendingNote], ['cancelled', 1, '你已取消这次语音查询。']);
  assert.equal(patches.length, 1);
  await bridge.close();

  const next = setup(t, { dir });
  await next.bridge.cardActions.idle();
  assert.deepEqual(next.patches, patches);
  assert.equal(next.bridge.store.getCardRecord(ids).patchPending, 0);
  assert.equal((await post(next.bridge, { action: 'create_todo' })).status, 403);
  assert.deepEqual([next.queries, next.sent, next.tasks, next.lookups], [[], [], [], []]);
});

test('cancel during the pre-PATCH settle delay aborts before any answer PATCH', async t => {
  const waiting = Promise.withResolvers();
  const realSetTimeout = timers.setTimeout.bind(timers);
  t.mock.method(timers, 'setTimeout', (ms, value, options) => {
    if (ms === 350) waiting.resolve();
    return realSetTimeout(ms, value, options);
  });
  const { bridge, patches, queries } = setup(t, { settleMs: 350, retryDelaysMs: [] });
  await upload(bridge);
  await waiting.promise;
  const result = await signed(bridge, 'POST', path + '/cancel');
  assert.deepEqual(result, { status: 200, body: { ok: true, commandId: command, status: 'cancelled', cancelled: true } });
  await bridge.worker.idle();
  await bridge.cardActions.idle();
  assert.equal(queries.length, 1);
  assert.equal(patches.length, 1);
  assert.equal(patches[0].card.header.title.content, '本次查询已取消');
  assert.doesNotMatch(JSON.stringify(patches), /新结果|button|callback/);
  assert.equal(bridge.store.get(ids).status, 'cancelled');
  assert.equal(bridge.store.getCardRecord(ids).kind, 'cancelled');
});

test('cancel during the final PATCH returns 409 and preserves the acknowledged result', async t => {
  const started = Promise.withResolvers();
  const receipt = Promise.withResolvers();
  const { bridge, patches } = setup(t, { patch: signal => { started.resolve(signal); return receipt.promise; } });
  await upload(bridge);
  const signal = await started.promise;
  const response = await signed(bridge, 'POST', path + '/cancel');
  receipt.resolve(bot);
  await bridge.worker.idle();
  assert.deepEqual(response, { status: 409, body: { error: 'DELIVERY_IN_PROGRESS' } });
  assert.equal(signal.aborted, false);
  assert.equal(bridge.store.db.prepare('SELECT count(*) n FROM cancellations').get().n, 0);
  assert.equal(bridge.store.get(ids).status, 'completed');
  assert.equal(bridge.store.getCardRecord(ids).fullReply, '新结果');
  assert.equal(bridge.store.getCardRecord(ids).patchPending, 0);
  assert.equal(patches.length, 1);
});

test('stopping during a progress query recovers a retry card without replaying the query or send', async t => {
  const dir = tempDir(t);
  const started = Promise.withResolvers();
  const { bridge, sent, queries, patches } = setup(t, { dir, query: signal => new Promise((_, reject) => {
    signal.addEventListener('abort', () => reject(signal.reason), { once: true });
    started.resolve();
  }) });
  await upload(bridge);
  await started.promise;
  assert.equal(bridge.store.get(ids).status, 'dispatching');
  assert.equal(bridge.store.getCardRecord(ids).patchPending, 1);
  assert.equal((await post(bridge)).status, 403);
  await bridge.close();
  assert.deepEqual([sent.length, queries.length, patches.length], [1, 1, 0]);

  const next = setup(t, { dir });
  await next.bridge.cardActions.idle();
  await next.bridge.worker.idle();
  assert.deepEqual([next.queries, next.sent, next.tasks, next.lookups], [[], [], [], []]);
  assert.equal(next.patches.length, 1);
  const { card, args } = next.patches[0];
  assert.equal(value(args, '--message-id'), messageId);
  assert.equal(card.header.template, 'orange');
  assert.equal(card.body.elements[1].content, '服务刚重启，上次查询已中断，点「重新查最新」可重新查询。');
  assert.equal(buttons(card)[0].text.content, '重新查最新');
  assert.equal(next.bridge.store.get(ids).status, 'failed');
  assert.equal(next.bridge.store.get(ids).replyPreview, '');
  assert.equal(next.bridge.store.getCardRecord(ids).fullReply, '');
  assert.equal(next.bridge.store.getCardRecord(ids).patchPending, 0);
  assert.equal((await post(next.bridge)).status, 200);
  await next.bridge.cardActions.idle();
  assert.equal(next.bridge.store.get(ids).replyPreview, '新结果');
  assert.equal(next.patches.at(-1).card.header.template, 'grey');
});

test('an exhausted first PATCH never commits hidden text and recovery only patches the saved failure reason', async t => {
  for (const queryFails of [false, true]) {
    const dir = tempDir(t);
    const { bridge, queries, sent, patches } = setup(t, { dir, retryDelaysMs: [0],
      query: () => queryFails ? new Response('private', { status: 429 }) : '尚未展示的回复',
      patch: () => { throw new Error('/Users/example/private'); } });
    await upload(bridge);
    await bridge.worker.idle();
    assert.equal((await upload(bridge)).body.status, 'failed');
    assert.deepEqual([sent.length, queries.length, patches.length], [1, 1, 2]);
    assert.equal(bridge.store.delivery(ids), 'sent');
    assert.equal(bridge.store.get(ids).errorCode, queryFails ? 'VOICE_RESEARCH_BUSY' : 'CARD_PATCH_FAILED');
    assert.equal(bridge.store.get(ids).replyPreview, '');
    const saved = bridge.store.getCardRecord(ids);
    assert.equal(saved.fullReply, '');
    assert.equal(saved.patchPending, 1);
    if (queryFails) assert.match(saved.pendingNote, /忙/);
    else assert.equal(saved.pendingNote, '本次回复未能刷新到卡片，点「重新查最新」可重新获取。');
    await bridge.close();

    const next = setup(t, { dir });
    await next.bridge.cardActions.idle();
    assert.equal(next.patches.length, 1);
    const { card } = next.patches[0];
    assert.equal(card.header.template, 'orange');
    assert.equal(card.body.elements[1].content, saved.pendingNote);
    assert.doesNotMatch(JSON.stringify(card), /尚未展示的回复|private|\/Users/);
    assert.equal(next.bridge.store.getCardRecord(ids).patchPending, 0);
    assert.equal(next.bridge.store.getCardRecord(ids).fullReply, '');
    assert.deepEqual([next.queries, next.sent, next.tasks, next.lookups], [[], [], [], []]);
  }
});

test('after four failed PATCHes the runtime timer repairs the first card without querying again', async t => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  let online = false;
  const { bridge, queries, tasks, sent, patches } = setup(t, { patchRecoveryDelayMs: 125,
    query: () => '未展示的答案', patch: () => online ? bot : { ok: false } });
  await upload(bridge);
  await bridge.worker.idle();
  assert.equal(patches.length, 4);
  assert.equal(bridge.store.getCardRecord(ids).patchPending, 1);
  online = true;
  t.mock.timers.tick(124);
  await bridge.cardActions.idle();
  assert.equal(patches.length, 4);
  t.mock.timers.tick(1);
  await bridge.cardActions.idle();
  assert.equal(patches.length, 5);
  const retry = patches.at(-1);
  assert.equal(value(retry.args, '--message-id'), messageId);
  assert.equal(retry.card.header.text_tag_list[0].text.content, '可重试');
  assert.equal(buttons(retry.card)[0].text.content, '重新查最新');
  assert.doesNotMatch(JSON.stringify(retry.card), /未展示的答案/);
  assert.equal(bridge.store.getCardRecord(ids).patchPending, 0);
  assert.deepEqual([queries.length, tasks.length, sent.length], [1, 0, 1]);
});

test('callback failures share a retry timer, hourly maintenance repairs saved state and close clears both timers', async t => {
  t.mock.timers.enable({ apis: ['setTimeout', 'setInterval'] });
  let online = false;
  const { bridge, queries, tasks, sent, patches } = setup(t, { retryDelaysMs: [],
    patch: () => online ? bot : { ok: false } });
  const recover = t.mock.method(bridge.cardActions, 'recoverPendingPatches');
  const other = { ...record, commandId: randomUUID(), messageId: 'om_other' };
  for (const card of [record, other]) {
    bridge.store.saveCardRecord(card);
    await post(bridge, { commandId: card.commandId, messageId: card.messageId, eventId: randomUUID(), action: 'create_todo' });
  }
  await bridge.cardActions.idle();
  assert.equal(patches.length, 2);
  online = true;
  t.mock.timers.tick(60_000);
  await bridge.cardActions.idle();
  assert.equal(recover.mock.callCount(), 1);
  assert.equal(patches.length, 4);
  for (const card of [record, other]) assert.equal(bridge.store.getCardRecord(card).patchPending, 0);
  bridge.store.markCardPatchPending(record, '已创建飞书待办');
  t.mock.timers.tick(3_600_000 - 60_000);
  await bridge.cardActions.idle();
  assert.equal(recover.mock.callCount(), 2);
  assert.equal(bridge.store.getCardRecord(record).patchPending, 0);
  assert.deepEqual([queries.length, tasks.length, sent.length, patches.length], [0, 2, 0, 5]);
  online = false;
  await post(bridge);
  await bridge.cardActions.idle();
  assert.equal(bridge.store.getCardRecord(record).patchPending, 1);
  await bridge.close();
  t.mock.timers.tick(3_600_000);
  assert.equal(recover.mock.callCount(), 2);
});

test('transient local write errors retry the acknowledged reply without repeating the PATCH', async t => {
  const { bridge, patches, queries } = setup(t);
  t.mock.method(bridge.store, 'updateCardReply', () => { throw new Error('busy'); }, { times: 2 });
  await upload(bridge);
  await bridge.worker.idle();
  const saved = bridge.store.getCardRecord(ids);
  assert.deepEqual([saved.kind, saved.fullReply, saved.patchPending], ['reply', '新结果', 0]);
  assert.equal(bridge.store.get(ids).status, 'completed');
  assert.deepEqual([queries.length, patches.length], [1, 1]);
});

test('a rolled-back local reply after an acknowledged PATCH cannot be overwritten or converted to a todo', async t => {
  const dir = tempDir(t);
  const { bridge, patches, queries, tasks } = setup(t, { dir });
  const update = t.mock.method(bridge.store, 'updateCardReply');
  bridge.store.db.exec(`CREATE TEMP TRIGGER fail_reply AFTER UPDATE OF fullReply ON card_records
    BEGIN SELECT RAISE(ABORT, 'reply write failed'); END`);
  await upload(bridge);
  await bridge.worker.idle();
  assert.equal(update.mock.callCount(), 3);
  assert.equal(patches.length, 1);
  assert.match(JSON.stringify(patches[0].card), /新结果/);
  const row = bridge.store.get(ids);
  assert.deepEqual([row.status, row.errorCode, row.replyPreview], ['failed', 'CARD_STATE_UNVERIFIED', '']);
  const card = bridge.store.getCardRecord(ids);
  assert.deepEqual([card.kind, card.patchPending, card.pendingNote], ['unverified', 0, null]);
  assert.equal((await post(bridge, { action: 'create_todo' })).status, 403);
  assert.deepEqual([queries.length, tasks.length], [1, 0]);
  await bridge.close();

  const next = setup(t, { dir });
  for (const action of ['create_todo', 'refresh']) assert.equal((await post(next.bridge, { action })).status, 403);
  await next.bridge.cardActions.idle();
  assert.deepEqual([next.queries, next.tasks, next.patches, next.sent, next.lookups], [[], [], [], [], []]);
});

test('a rolled-back refresh reply after an acknowledged PATCH cannot be overwritten or converted to a todo', async t => {
  const dir = tempDir(t);
  let busy = true;
  const { bridge, patches, queries, tasks, logs } = setup(t, { dir,
    query: () => busy ? new Response('', { status: 429 }) : '重试拿到的正式答案' });
  await upload(bridge);
  await bridge.worker.idle();
  assert.equal(patches.length, 1);
  assert.equal(patches[0].card.header.template, 'orange');

  busy = false;
  const update = t.mock.method(bridge.store, 'updateCardReply');
  bridge.store.db.exec(`CREATE TEMP TRIGGER fail_refresh_reply AFTER UPDATE OF fullReply ON card_records
    BEGIN SELECT RAISE(ABORT, 'refresh reply write failed'); END`);
  assert.equal((await post(bridge, { action: 'refresh' })).status, 200);
  await bridge.cardActions.idle();
  assert.equal(update.mock.callCount(), 3);
  assert.equal(patches.length, 2);
  assert.match(JSON.stringify(patches[1].card), /重试拿到的正式答案/);
  assert.deepEqual(logs, ['CARD_STATE_UNVERIFIED']);
  const card = bridge.store.getCardRecord(ids);
  assert.deepEqual([card.kind, card.patchPending, card.pendingNote], ['unverified', 0, null]);
  for (const action of ['create_todo', 'refresh']) assert.equal((await post(bridge, { action })).status, 403);
  await bridge.cardActions.recoverPendingPatches();
  assert.equal(patches.length, 2);
  assert.deepEqual([queries.length, tasks.length], [2, 0]);
  await bridge.close();

  const next = setup(t, { dir });
  for (const action of ['create_todo', 'refresh']) assert.equal((await post(next.bridge, { action })).status, 403);
  await next.bridge.cardActions.idle();
  assert.deepEqual([next.queries, next.tasks, next.patches, next.sent, next.lookups], [[], [], [], [], []]);
});

test('the first result is invisible until a bot PATCH succeeds, retries never resubmit the query', async t => {
  const delays = [], snapshots = [];
  t.mock.method(timers, 'setTimeout', async ms => { delays.push(ms); });
  const { bridge, sent, patches, queries } = setup(t, { settleMs: undefined, retryDelaysMs: undefined,
    patch: () => {
      snapshots.push([bridge.store.getCardRecord(ids).fullReply, bridge.store.get(ids).replyPreview,
        bridge.store.getCardRecord(ids).patchPending]);
      return snapshots.length === 4 ? bot : { ok: true, identity: 'user' };
    } });
  await upload(bridge);
  await bridge.worker.idle();
  assert.deepEqual(delays, [350, 400, 1500, 4000]);
  assert.deepEqual(snapshots, Array(4).fill(['', '', 1]));
  assert.equal(queries.length, 1);
  assert.equal(sent.length, 1);
  assert.equal(patches.length, 4);
  for (const attempt of patches) assert.deepEqual(attempt, patches[0]);
  assert.equal(bridge.store.get(ids).status, 'completed');
  assert.equal(bridge.store.get(ids).replyPreview, '新结果');
  assert.equal(bridge.store.getCardRecord(ids).fullReply, '新结果');
  assert.equal(bridge.store.getCardRecord(ids).patchPending, 0);
});

test('expiry during a query only patches a local explanation, including on recovery', async t => {
  for (const fail of [false, true]) {
    let clock = now;
    let online = !fail;
    const { bridge, queries, sent, patches } = setup(t, { now: () => clock, retryDelaysMs: [],
      query: () => { clock += 1001; return '过期的上游答案'; }, patch: () => online ? bot : { ok: false } });
    await upload(bridge, command, { headers: { 'x-bean-recorded-at': new Date(now - 7_199_000).toISOString() } });
    await bridge.worker.idle();
    const row = bridge.store.get(ids);
    assert.deepEqual([row.status, row.replyPreview], ['expired_manual_review', '']);
    const note = '这条语音指令已超过有效处理时间，请重新录音再问。';
    const saved = bridge.store.getCardRecord(ids);
    assert.deepEqual([saved.fullReply, saved.patchPending, saved.pendingNote], ['', Number(fail), fail ? note : null]);
    online = true;
    await bridge.cardActions.recoverPendingPatches();
    assert.deepEqual([sent.length, queries.length, patches.length], [1, 1, fail ? 2 : 1]);
    assert.doesNotMatch(JSON.stringify([sent, patches, saved]), /过期的上游答案/);
    for (const { args, card } of patches) {
      assert.equal(value(args, '--message-id'), messageId);
      assert.equal(card.body.elements[1].content, note);
    }
    assert.equal(bridge.store.getCardRecord(ids).patchPending, 0);
  }
});

test('expiry stops the next PATCH without discarding an already acknowledged display', async t => {
  for (const ok of [false, true]) {
    let clock = now;
    const { bridge, patches } = setup(t, { now: () => clock, patch: () => {
      clock += 7_200_001;
      return { ...bot, ok };
    } });
    await upload(bridge);
    await bridge.worker.idle();
    assert.equal(patches.length, 1);
    assert.equal(bridge.store.get(ids).status, ok ? 'completed' : 'expired_manual_review');
    assert.equal(bridge.store.getCardRecord(ids).fullReply, ok ? '新结果' : '');
    assert.equal(bridge.store.get(ids).replyPreview, ok ? '新结果' : '');
  }
});

test('todo is owner-verified, sanitized, idempotent while running and still opens after restarting', async t => {
  const dir = tempDir(t);
  const started = Promise.withResolvers();
  const receipt = Promise.withResolvers();
  const { bridge, tasks, lookups, patches } = setup(t, { dir, create: () => {
    started.resolve();
    return receipt.promise;
  } });
  bridge.store.saveCardRecord({ ...record, transcript: '查日程 token=private',
    fullReply: 'Clara 整理 原结果 /Users/example/private ' + transportSecret });
  const action = 'create_todo';
  const { status, body } = await post(bridge, { action });
  assert.equal(status, 200);
  assert.deepEqual(body.toast, toast('正在创建飞书待办…').toast);
  assert.equal(body.card.type, 'raw');
  assert.ok(buttons(body.card.data)[1].disabled);
  await started.promise;
  assert.equal(bridge.store.getCardRecord(ids).todoState, 'creating');
  assert.equal(bridge.store.getCardRecord(ids).patchPending, 1);
  assert.deepEqual((await post(bridge, { action, eventId: 'click-2' })).body, toast('正在创建飞书待办，请稍候…'));
  assert.equal(lookups.length, 1);
  assert.equal(tasks.length, 1);
  const id = 'bean-todo-' + createHash('sha256').update(ids.deviceId + ':' + ids.commandId).digest('hex').slice(0, 32);
  assert.deepEqual(tasks[0], ['--profile', liveConfig.profile, 'task', '+create', '--as', 'user',
    '--summary', '录音豆｜查日程 〔已隐藏〕', '--description', '我 原结果 〔本地位置〕 〔已隐藏〕',
    '--assignee', liveConfig.ownerActorId, '--idempotency-key', id, '--format', 'json']);
  receipt.resolve(taskReceipt);
  await bridge.cardActions.idle();
  assert.equal(bridge.store.getCardRecord(ids).taskGuid, 'task-1');
  assert.equal(bridge.store.getCardRecord(ids).taskUrl, taskUrl);
  assert.equal(bridge.store.getCardRecord(ids).todoState, 'created');
  assert.equal(bridge.store.getCardRecord(ids).patchPending, 0);
  assert.equal(patches[0].card.body.elements.at(-2).text.content, '已创建飞书待办');
  assert.deepEqual(buttons(patches[0].card)[1].behaviors, [{ type: 'open_url', default_url: taskUrl }]);
  await bridge.close();

  const next = setup(t, { dir });
  assert.deepEqual((await post(next.bridge, { action })).body, toast('已收到本次点击，无需重复操作。'));
  const again = await post(next.bridge, { action, eventId: 'click-3' });
  assert.equal(again.body.toast.content, '已为你创建过飞书待办，点「查看待办」可直接打开。');
  assert.equal(buttons(again.body.card.data)[1].text.content, '查看待办');
  await next.bridge.cardActions.idle();
  assert.deepEqual([next.lookups, next.tasks, next.patches], [[], [], []]);
});

test('unverified owner, CLI errors and invalid receipts stay unknown even after six minutes', async t => {
  for (const failure of [
    { lookup: () => ({ ...bot, data: { ...chat.data, owner_id: 'ou_other' } }) },
    { create: () => { throw new Error('CLI failed'); } },
    { create: () => { throw new DOMException('timed out', 'TimeoutError'); } },
    { create: () => null },
    { create: () => ({ ...taskReceipt, ok: false }) },
    { create: () => ({ ok: true, data: { url: taskUrl } }) },
    { create: () => ({ ok: true, data: { guid: ' ', url: taskUrl } }) },
    { create: () => ({ ok: true, data: { guid: 'test', url: 'https://applink.feishu.cn.example.org/client/todo/open' } }) },
    { create: () => ({ ok: true, data: { guid: 'test', url: 'https://applink.feishu.cn/client/calendar/open' } }) },
  ]) {
    let clock = now;
    const { bridge, tasks, patches, lookups } = setup(t, { ...failure, now: () => clock });
    bridge.store.saveCardRecord(record);
    const action = 'create_todo';
    assert.equal((await post(bridge, { action })).status, 200);
    await bridge.cardActions.idle();
    const row = bridge.store.getCardRecord(ids);
    assert.deepEqual([row.todoState, row.taskGuid, row.taskUrl, row.patchPending, row.pendingNote],
      ['unknown', null, null, 0, null]);
    const { card } = patches[0];
    assert.equal(card.body.elements.at(-2).text.content, unknownNote);
    assert.equal(buttons(card)[1].text.content, '核对待办');
    clock += 6 * 60_000;
    for (const eventId of [event.eventId, 'new-click']) {
      const again = await post(bridge, { action, eventId }, { ts: String(clock) });
      assert.equal(again.body.toast.content, unknownNote);
      assert.deepEqual(again.body.card.data, card);
    }
    await bridge.cardActions.idle();
    assert.equal(tasks.length, failure.lookup ? 0 : 1);
    assert.equal(lookups.length, 1);
    assert.equal(patches.length, 1);
  }
});

for (const size of [3000, 3001, 5000]) {
  test(`task description respects 3000 Unicode code points for ${size} characters`, async () => {
    const description = '📆'.repeat(size - 1) + '末';
    const suffix = '…（内容较长，完整回复见飞书原卡片）';
    let detail;
    const deliver = createDelivery(liveConfig, null, async (_, args) => {
      if (args[2] === 'api') return chat;
      detail = value(args, '--description');
      return taskReceipt;
    });
    await deliver.createTodo({ summary: '日程', description, idempotencyKey: 'test' });
    assert.equal(Array.from(detail).length, 3000);
    assert.equal(detail, size === 3000 ? description : '📆'.repeat(3000 - Array.from(suffix).length) + suffix);
  });
}

test('two failed bot PATCH attempts are recovered on startup without repeating the todo or query', async t => {
  const dir = tempDir(t);
  const { bridge, tasks, logs, patches } = setup(t, { dir, retryDelaysMs: [0],
    patch: () => ({ ok: true, identity: 'user' }) });
  bridge.store.saveCardRecord(record);
  await post(bridge, { action: 'create_todo' });
  await bridge.cardActions.idle();
  assert.equal(patches.length, 2);
  assert.deepEqual(logs, ['CARD_PATCH_FAILED']);
  const saved = bridge.store.getCardRecord(ids);
  assert.equal(saved.todoState, 'created');
  assert.equal(saved.patchPending, 1);
  assert.equal(saved.pendingNote, '已创建飞书待办');
  const again = await post(bridge, { action: 'create_todo', eventId: 'retry' });
  assert.equal(buttons(again.body.card.data)[1].text.content, '查看待办');
  assert.equal(tasks.length, 1);
  assert.equal(bridge.store.getCardRecord(ids).patchPending, 1);
  await bridge.close();

  const next = setup(t, { dir });
  await next.bridge.cardActions.idle();
  assert.equal(next.patches.length, 1);
  assert.deepEqual(next.patches[0], patches[0]);
  assert.deepEqual([next.lookups, next.tasks, next.queries, next.sent], [[], [], [], []]);
  const fixed = next.bridge.store.getCardRecord(ids);
  assert.equal(fixed.patchPending, 0);
  assert.equal(fixed.pendingNote, null);
  assert.equal(fixed.taskGuid, saved.taskGuid);
  await next.bridge.cardActions.recoverPendingPatches();
  assert.equal(next.patches.length, 1);
});

test('startup converts a crashed reservation to unknown and only repairs eligible cards', async t => {
  const dir = tempDir(t);
  const { bridge } = setup(t, { dir });
  const stale = { ...record, commandId: randomUUID(), deliveryBinding: 'old-binding' };
  const removed = { ...record, commandId: randomUUID(), deviceId: 'removed-device' };
  const expired = { ...record, commandId: randomUUID() };
  for (const item of [record, stale, removed, expired]) {
    bridge.store.saveCardRecord(item);
    assert.ok(bridge.store.reserveCardTodo(item));
  }
  bridge.store.db.prepare('UPDATE card_records SET createdAt=? WHERE commandId=?')
    .run(now - windowMs - 1, expired.commandId);
  await bridge.close();

  const next = setup(t, { dir });
  await next.bridge.cardActions.idle();
  assert.equal(next.patches.length, 1);
  const { card } = next.patches[0];
  assert.equal(buttons(card)[1].text.content, '核对待办');
  assert.equal(card.body.elements.at(-2).text.content, unknownNote);
  const current = next.bridge.store.getCardRecord(record);
  assert.equal(current.todoState, 'unknown');
  assert.equal(current.patchPending, 0);
  const again = await post(next.bridge, { action: 'create_todo' });
  assert.equal(again.body.toast.content, unknownNote);
  await next.bridge.cardActions.idle();
  assert.deepEqual([next.lookups, next.tasks, next.queries, next.sent], [[], [], [], []]);
});

test('a failed recovery stays pending without blocking the remaining cards or replaying actions', async t => {
  const dir = tempDir(t);
  const { bridge } = setup(t, { dir });
  const other = { ...record, commandId: randomUUID(), messageId: 'om_second' };
  for (const item of [record, other]) {
    bridge.store.saveCardRecord(item);
    bridge.store.markCardPatchPending(item, '保留上次结果');
  }
  bridge.store.db.prepare('UPDATE card_records SET createdAt=? WHERE commandId=?')
    .run(now - windowMs, record.commandId);
  await bridge.close();

  let attempts = 0;
  const next = setup(t, { dir, retryDelaysMs: [0], patch: () => ++attempts <= 2 ? { ok: false } : bot });
  await next.bridge.cardActions.idle();
  assert.deepEqual(next.patches.map(p => value(p.args, '--message-id')), [messageId, messageId, other.messageId]);
  assert.deepEqual(next.logs, ['CARD_PATCH_FAILED']);
  assert.equal(next.bridge.store.getCardRecord(record).patchPending, 1);
  assert.equal(next.bridge.store.getCardRecord(record).pendingNote, '保留上次结果');
  assert.equal(next.bridge.store.getCardRecord(other).patchPending, 0);
  assert.equal(next.bridge.store.getCardRecord(other).pendingNote, null);
  assert.deepEqual([next.lookups, next.tasks, next.queries, next.sent], [[], [], [], []]);
});

test('a failed refresh never commits B, and restart and todo creation both use displayed A', async t => {
  const dir = tempDir(t);
  let reply = '原结果 A';
  let fail = false;
  const { bridge, patches, tasks, logs } = setup(t, { dir, query: () => reply, retryDelaysMs: [0],
    patch: () => { if (fail) throw new Error('private'); return bot; } });
  await upload(bridge);
  await bridge.worker.idle();
  assert.equal(patches.length, 1);
  assert.match(JSON.stringify(patches[0].card), /原结果 A/);
  assert.equal(bridge.store.getCardRecord(ids).fullReply, '原结果 A');
  fail = true;
  reply = '新结果 B';
  await post(bridge);
  await bridge.cardActions.idle();
  assert.equal(patches.length, 3);
  for (const { card } of patches.slice(1)) assert.match(JSON.stringify(card), /新结果 B/);
  assert.deepEqual(logs, ['CARD_PATCH_FAILED']);
  const after = bridge.store.getCardRecord(ids);
  assert.equal(after.fullReply, '原结果 A');
  assert.equal(after.refreshedAt, null);
  assert.equal(bridge.store.get(ids).replyPreview, '原结果 A');
  assert.equal(after.patchPending, 1);
  assert.ok(after.pendingNote && !after.pendingNote.includes('private'));
  fail = false;
  await post(bridge, { action: 'create_todo', eventId: 'todo' });
  await bridge.cardActions.idle();
  assert.equal(value(tasks[0], '--description'), '原结果 A');
  assert.doesNotMatch(JSON.stringify(patches.at(-1).card), /新结果 B/);
  assert.equal(bridge.store.getCardRecord(ids).patchPending, 0);

  fail = true;
  await post(bridge, { eventId: 'refresh-again' });
  await bridge.cardActions.idle();
  await bridge.close();
  const next = setup(t, { dir });
  await next.bridge.cardActions.idle();
  assert.equal(next.patches.length, 1);
  const { card } = next.patches[0];
  assert.match(JSON.stringify(card), /原结果 A/);
  assert.doesNotMatch(JSON.stringify(card), /新结果 B|刷新中|private/);
  assert.equal(buttons(card)[0].text.content, '重新查最新');
  assert.equal(buttons(card)[1].behaviors[0].default_url, taskUrl);
  assert.equal(next.bridge.store.getCardRecord(ids).patchPending, 0);
  assert.deepEqual([next.lookups, next.tasks, next.queries], [[], [], []]);
});

test('fast refresh waits for loading and only commits after a successful retry', async t => {
  const attempts = [], delays = [];
  const settled = Promise.withResolvers();
  t.mock.method(timers, 'setTimeout', async ms => {
    delays.push(ms);
    if (delays.length === 1) await settled.promise;
  });
  const { bridge, queries, patches, logs } = setup(t, {
    settleMs: undefined, retryDelaysMs: undefined, patch: () => {
      attempts.push(bridge.store.getCardRecord(ids));
      return attempts.length === 4 ? bot : { ok: false };
    },
  });
  bridge.store.saveCardRecord(record);
  const response = await post(bridge);
  await setImmediate();
  settled.resolve();
  assert.ok(buttons(response.body.card.data)[0].disabled);
  assert.equal(patches.length, 0);
  await bridge.cardActions.idle();
  assert.equal(queries.length, 1);
  assert.deepEqual(delays, [350, 400, 1500, 4000]);
  assert.equal(attempts.length, 4);
  for (const before of attempts) {
    assert.equal(before.fullReply, record.fullReply);
    assert.equal(before.patchPending, 1);
  }
  const after = bridge.store.getCardRecord(ids);
  assert.equal(after.fullReply, '新结果');
  assert.equal(after.patchPending, 0);
  assert.equal(after.pendingNote, null);
  assert.deepEqual(logs, []);
});

test('callbacks accept exactly 14 days and reject older cards regardless of recent activity', async t => {
  let clock = now;
  const { bridge, queries, tasks, lookups, patches } = setup(t, { now: () => clock });
  await upload(bridge);
  await bridge.worker.idle();
  clock += windowMs;
  assert.ok((await post(bridge, {}, { ts: String(clock) })).body.card);
  await bridge.cardActions.idle();
  assert.equal(bridge.store.getCardRecord(ids).refreshedAt, clock);
  clock++;
  for (const cleaned of [false, true]) {
    if (cleaned) {
      bridge.store.cleanup();
      assert.equal(bridge.store.getCardRecord(ids), undefined);
    }
    for (const action of ['refresh', 'create_todo']) {
      const res = await post(bridge, { action, eventId: randomUUID() }, { ts: String(clock) });
      assert.deepEqual(res, { status: 200, body: toast('这张卡片已超过飞书 14 天可更新期限。') });
    }
  }
  await bridge.cardActions.idle();
  assert.equal(queries.length, 2);
  assert.equal(patches.length, 2);
  assert.equal(lookups.length, 1);
  assert.equal(tasks.length, 0);
});

test('a failed upload can be refreshed at 14 days and expires with its original send even after cleanup', async t => {
  let clock = now;
  const { bridge, queries, patches, tasks } = setup(t, { now: () => clock,
    query: () => clock === now ? new Response('', { status: 429 }) : '最新结果' });
  await upload(bridge);
  await bridge.worker.idle();
  assert.equal(bridge.store.get(ids).status, 'failed');
  clock += windowMs;
  assert.equal((await post(bridge, {}, { ts: String(clock) })).status, 200);
  await bridge.cardActions.idle();
  assert.equal(bridge.store.get(ids).replyPreview, '最新结果');
  assert.equal(bridge.store.getCardRecord(ids).createdAt, now);
  clock++;
  bridge.store.cleanup();
  assert.equal(bridge.store.getCardRecord(ids), undefined);
  for (const action of ['refresh', 'create_todo']) {
    const response = await post(bridge, { action, eventId: randomUUID() }, { ts: String(clock) });
    assert.deepEqual(response, { status: 200, body: toast('这张卡片已超过飞书 14 天可更新期限。') });
  }
  await bridge.cardActions.idle();
  assert.deepEqual([queries.length, patches.length, tasks.length], [2, 2, 0]);
});

test('a binding change during owner verification blocks the user write and bot patch', async t => {
  const { bridge, tasks, lookups, patches } = setup(t, { lookup: () => {
    bridge.store.db.prepare('UPDATE card_records SET deliveryBinding=? WHERE commandId=?').run('changed', command);
    return chat;
  } });
  bridge.store.saveCardRecord(record);
  await post(bridge, { action: 'create_todo' });
  await bridge.cardActions.idle();
  assert.equal(lookups.length, 1);
  assert.deepEqual([tasks, patches], [[], []]);
  assert.equal(bridge.store.getCardRecord(ids).taskGuid, null);
});

test('a todo can still be created when owner verification ends exactly at 14 days', async t => {
  let clock = now;
  const { bridge, tasks } = setup(t, { now: () => clock, lookup: () => { clock++; return chat; } });
  bridge.store.saveCardRecord(record);
  clock += windowMs - 1;
  await post(bridge, { action: 'create_todo' }, { ts: String(clock) });
  await bridge.cardActions.idle();
  assert.equal(tasks.length, 1);
  assert.equal(bridge.store.getCardRecord(ids).taskUrl, taskUrl);
});

test('expiry during owner lookup releases the protected reservation without creating a todo', async t => {
  let clock = now;
  const { bridge, tasks, lookups, patches } = setup(t, { now: () => clock, lookup: () => {
    clock++;
    bridge.store.cleanup(bridge.cardActions.activeKeys());
    return chat;
  } });
  bridge.store.saveCardRecord(record);
  clock += windowMs;
  const response = await post(bridge, { action: 'create_todo' }, { ts: String(clock) });
  assert.ok(response.body.card);
  await bridge.cardActions.idle();
  assert.equal(lookups.length, 1);
  assert.deepEqual([tasks, patches], [[], []]);
  const saved = bridge.store.getCardRecord(ids);
  assert.deepEqual([saved.todoState, saved.taskUrl, saved.patchPending, saved.pendingNote], ['none', null, 0, null]);
  assert.deepEqual(bridge.cardActions.activeKeys(), []);
  bridge.store.cleanup();
  assert.equal(bridge.store.getCardRecord(ids), undefined);
});

test('overlapping refresh and todo patches finish in order and preserve both results', async t => {
  const started = Promise.withResolvers();
  const resume = Promise.withResolvers();
  const { bridge, patches, tasks } = setup(t, { patch: () => {
    started.resolve();
    return resume.promise;
  } });
  bridge.store.saveCardRecord(record);
  await post(bridge);
  await started.promise;
  const second = await post(bridge, { eventId: 'click-2', action: 'create_todo' });
  await setImmediate();
  const during = bridge.store.getCardRecord(ids);
  resume.resolve(bot);
  assert.equal(second.body.card.type, 'raw');
  assert.equal(tasks.length, 1);
  assert.equal(patches.length, 1);
  assert.equal(value(tasks[0], '--description'), record.fullReply);
  assert.equal(during.fullReply, record.fullReply);
  await bridge.cardActions.idle();
  assert.equal(patches.length, 2);
  const { card } = patches[1];
  assert.match(JSON.stringify(card), /新结果/);
  assert.equal(buttons(card)[1].behaviors[0].default_url, taskUrl);
  assert.equal(buttons(card)[0].text.content, '重新查最新');
  assert.doesNotMatch(JSON.stringify(card), /刷新中|创建待办中/);
  assert.equal(bridge.store.getCardRecord(ids).patchPending, 0);
});

test('bridge close aborts and joins pending voice, owner lookup, task and patch calls before closing SQLite', async t => {
  for (const stage of ['query', 'lookup', 'create', 'patch']) {
    const started = Promise.withResolvers();
    const aborted = Promise.withResolvers();
    const release = Promise.withResolvers();
    const { bridge, tasks, patches, logs } = setup(t, { [stage]: async signal => {
      started.resolve();
      signal.addEventListener('abort', () => aborted.resolve(), { once: true });
      await release.promise;
      signal.throwIfAborted();
    } });
    bridge.store.saveCardRecord(record);
    const action = ['lookup', 'create'].includes(stage) ? 'create_todo' : 'refresh';
    assert.equal((await post(bridge, { action })).status, 200);
    await started.promise;
    let closed = false;
    const closing = bridge.close().then(() => { closed = true; });
    await aborted.promise;
    await setImmediate();
    assert.equal(closed, false);
    assert.ok(bridge.store.getCardRecord(ids));
    release.resolve();
    await closing;
    await bridge.cardActions.idle();
    assert.equal(tasks.length, stage === 'create' ? 1 : 0);
    assert.equal(patches.length, stage === 'patch' ? 1 : 0);
    assert.deepEqual(logs, []);
  }
});

test('QR-paired devices in device_grants can use card actions and patch recovery until revoked', async t => {
  const { bridge, patches, tasks } = setup(t);
  const { ticket } = bridge.store.issuePairingTicket();
  const paired = bridge.store.exchangePairingTicket(ticket);
  const pairedDevice = { deviceId: paired.deviceId, deviceSecret: paired.deviceSecret };
  await upload(bridge, command, { auth: pairedDevice });
  await bridge.worker.idle();
  assert.equal(patches.length, 1);

  assert.equal((await post(bridge, { eventId: 'paired-refresh', deviceId: paired.deviceId, action: 'refresh' })).status, 200);
  await bridge.cardActions.idle();
  assert.equal(patches.length, 2);

  assert.equal((await post(bridge, { eventId: 'paired-todo', deviceId: paired.deviceId, action: 'create_todo' })).status, 200);
  await bridge.cardActions.idle();
  assert.equal(tasks.length, 1);
  assert.equal(patches.length, 3);

  // Revoking the QR-paired device immediately blocks card actions and recovery.
  bridge.store.db.prepare("UPDATE device_grants SET status='revoked', revokedAt=? WHERE deviceId=?")
    .run(now, paired.deviceId);
  assert.equal((await post(bridge, { eventId: 'paired-revoked', deviceId: paired.deviceId, action: 'refresh' })).status, 403);
});
