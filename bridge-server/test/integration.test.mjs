import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createHmac, randomUUID } from 'node:crypto';
import { sha256 } from '../src/auth.mjs';
import { createAdapter } from '../src/frank-adapter.mjs';
import { createDelivery, sanitize, sanitizeTranscript } from '../src/feishu-delivery.mjs';
import { classifyRisk } from '../src/risk-guard.mjs';
import { command, config, device, fixture, liveConfig, now, path, signed, upload } from './helpers.mjs';

const transportSecret = 'test-transport-'.repeat(4);
const voiceBridgeSecret = 'test-voice-'.repeat(5);
const sign = (key, data) => createHmac('sha256', key).update(data).digest('hex');
const value = (args, flag) => args[args.indexOf(flag) + 1];

function mockVoice({ clock = () => now, derived = false, override = {}, failures = [], expectedScopeHint = 'auto' } = {}) {
  const calls = [];
  let sessions = 0;
  let grants = 0;
  let jobs = 0;
  let checks = 0;
  let meetingId;
  const voiceKey = derived ? sign(transportSecret, 'frank.voice_bridge.v1') : voiceBridgeSecret;
  const fetchImpl = async (url, request) => {
    const { method, headers, body, redirect } = request;
    const route = new URL(url).pathname;
    const grant = route === '/api/voice/owner-grant';
    assert.equal(url, 'http://127.0.0.1:3094' + route);
    assert.equal(redirect, 'error');
    assert.equal(method, 'POST');
    assert.equal(headers['x-frank-timestamp'], String(clock()));
    const signature = sign(grant ? transportSecret : voiceKey, ['POST', route, String(clock()), body].join('\n'));
    assert.deepEqual(headers, { 'x-frank-timestamp': String(clock()), 'content-type': 'application/json',
      [grant ? 'x-frank-signature' : 'x-frank-voice-signature']: signature });
    const payload = JSON.parse(body);
    calls.push({ route, payload });
    const result = (data, status = 200) => Response.json({ ok: true, ...data }, { status });
    const base = () => ({ sessionId: 'session-' + sessions, audienceTier: 'owner_private_voice',
      audienceRevision: 2, revocationEpoch: 1 });
    const expiresAt = new Date(clock() + 60000).toISOString();
    switch (route) {
      case '/api/voice/owner-grant':
        assert.ok(payload.meetingId);
        meetingId = payload.meetingId;
        return result({ meetingId, grantToken: 'grant-' + (++grants), expiresAt });
      case '/api/voice/sessions':
        assert.deepEqual(payload, { meetingId, ownerGrantToken: 'grant-' + grants, platform: 'private_voice',
          requestedTier: 'owner_private_voice', verifiedSoloOwner: true, participantCount: 1 });
        sessions++;
        return result({ ...base(), meetingId, expiresAt, capabilities: [] });
      case '/api/voice/research':
        assert.deepEqual(payload, { sessionId: base().sessionId, expectedAudienceRevision: 2,
          expectedRevocationEpoch: 1, query: payload.query, scopeHint: expectedScopeHint });
        assert.ok(payload.query);
        if (failures.length) return failures.shift();
        checks = 0;
        return result({ ...base(), jobId: 'job-' + (++jobs), status: 'queued' }, 202);
      case '/api/voice/research/status':
        assert.deepEqual(payload, { sessionId: base().sessionId, jobId: 'job-' + jobs });
        if (++checks === 1) return result({ ...base(), jobId: payload.jobId, status: 'running' });
        return result({ ...base(), jobId: payload.jobId, status: 'ready',
          speakableSummary: '这项内容涉及私人资料，明细已为你整理到私聊', detailText: '明天上午十点有周会。',
          classification: 'owner_private', allowedChannels: ['owner_dm'], evidence: [], ...override });
      default: assert.fail('route not in read-only contract');
    }
  };
  return { calls, options: { transportSecret, voiceBridgeSecret: derived ? undefined : voiceBridgeSecret,
    fetchImpl, pollMs: 1, now: clock } };
}

const chatInfo = (overrides = {}) => ({ ok: true, identity: 'bot', data: {
  chat_mode: 'p2p', external: false, owner_id: 'ou_testowner', owner_id_type: 'open_id',
  chat_status: 'normal', tenant_key: 'tenant-test', ...overrides,
} });
const sentReceipt = () => ({ ok: true, identity: 'bot', data: { message_id: 'om_test', chat_id: 'oc_testowner' } });

function mockLark(calls, { getChat = chatInfo, send = sentReceipt, patch = () => ({ ok: true, identity: 'bot' }) } = {}) {
  return async (file, args) => {
    assert.equal(file, 'lark-cli');
    if (args[2] === 'api') {
      assert.deepEqual(args, ['--profile', 'mock-bot', 'api', 'GET', '/open-apis/im/v1/chats/oc_testowner',
        '--as', 'bot', '--format', 'json']);
      return getChat();
    }
    if (args[3] === 'messages') {
      const data = value(args, '--data');
      const text = JSON.parse(data).content;
      const messageId = value(args, '--message-id');
      calls.push({ op: 'patch', messageId, msgType: 'interactive', card: JSON.parse(text), text });
      assert.deepEqual(args, ['--profile', 'mock-bot', 'im', 'messages', 'patch', '--as', 'bot',
        '--message-id', messageId, '--data', JSON.stringify({ content: text }), '--format', 'json']);
      return patch();
    }
    assert.deepEqual(args.slice(0, 8), ['--profile', 'mock-bot', 'im', '+messages-send', '--as', 'bot',
      '--chat-id', 'oc_testowner']);
    assert.equal(args.filter(a => a === '--chat-id').length, 1);
    assert.ok(!args.includes('--user-id'));
    const msgType = value(args, '--msg-type');
    assert.ok(['interactive', 'text'].includes(msgType));
    const id = value(args, '--idempotency-key');
    assert.ok(id.length > 0 && id.length <= 50);
    const raw = value(args, '--content');
    const parsed = JSON.parse(raw);
    const text = msgType === 'text' ? parsed.text : raw;
    calls.push({ op: 'send', id, msgType, card: msgType === 'interactive' ? parsed : null, text });
    return send();
  };
}

function assertExchange(calls, template = 'grey') {
  assert.deepEqual(calls.map(c => c.op), ['send', 'patch']);
  const [progress, result] = calls;
  for (const item of calls) {
    assert.equal(item.msgType, 'interactive');
    assert.equal(item.card.schema, '2.0');
  }
  assert.equal(progress.card.header.template, 'grey');
  assert.equal(progress.card.header.text_tag_list[0].text.content, '查询中');
  assert.doesNotMatch(progress.text, /"button"|callback|open_url/);
  assert.equal(result.messageId, 'om_test');
  assert.equal(result.card.header.template, template);
  if (template === 'orange') {
    assert.equal(result.card.header.text_tag_list[0].text.content, '可重试');
    assert.match(result.text, /重新查最新/);
    assert.match(result.text, /转为待办/);
  }
  return result;
}

test('read-only R0–R2 go through signed grant, session, research and polling to the pinned bot DM', async t => {
  const mock = mockVoice();
  const sent = [];
  const phrases = ['伦敦现在几点', '查一下明天的日程', '起草一份周会提纲'];
  const bridge = fixture(t, { config: liveConfig, voice: mock.options, runLark: mockLark(sent),
    transcribe: async () => ({ text: phrases.shift(), speechMs: 1900 }) });
  const batch = await Promise.all(Array.from({ length: 100 }, () => upload(bridge, command)));
  assert.equal(batch.filter(r => r.status === 202).length, 1);
  assert.equal(batch.filter(r => r.status === 200).length, 99);
  for (const [i, id] of [command, randomUUID(), randomUUID()].entries()) {
    if (i) await upload(bridge, id);
    await bridge.worker.idle();
    const row = (await signed(bridge, 'GET', '/v1/commands/' + id)).body;
    const expectedPhrases = ['伦敦现在几点', '查一下明天的日程', '起草一份周会提纲'];
    assert.equal(row.status, 'completed');
    assert.equal(row.riskLevel, 'R' + i);
    assert.equal(row.replyPreview, '明天上午十点有周会。');
    const pair = sent.slice(2 * i);
    const result = assertExchange(pair);
    assert.equal(pair[0].id, 'bean-' + sha256(JSON.stringify([device.deviceId, id])).slice(0, 40));
    for (const item of pair)
      assert.equal(item.card.body.elements[0].columns[0].elements[1].text.content, expectedPhrases[i]);
    assert.doesNotMatch(pair[0].text, /明天上午十点有周会/);
    assert.equal(result.card.body.elements[1].content, '明天上午十点有周会。');
    assert.equal(bridge.store.delivery({ ...device, commandId: id }), 'sent');
  }
  assert.deepEqual(mock.calls.map(c => c.route.slice('/api/voice/'.length)),
    ['owner-grant', 'sessions', ...Array(3).fill(['research', 'research/status', 'research/status']).flat()]);
  assert.equal(new Set(sent.filter(r => r.op === 'send').map(r => r.id)).size, 3);
  const again = createDelivery(liveConfig, bridge.store, mockLark(sent));
  await again({ ...device, commandId: command, ownerAudienceId: 'oc_notallowed' }, '重复');
  assert.equal(sent.length, 6);
});

test('bare approvals and risky instructions yield confirmation only, without a Voice request', async t => {
  const phrases = ['同意', '批准', '通过', '拒绝', '驳回', '确认', 'Frank，确 认！', '转账给小王', '付款一万元',
    '删数据', '删除客户记录', '对外群发', '发给客户', '生产发布', '改权限'];
  const mock = mockVoice();
  const sent = [];
  let phrase;
  const bridge = fixture(t, { config: liveConfig, voice: mock.options, runLark: mockLark(sent),
    transcribe: async () => ({ text: phrase, speechMs: 750 }) });
  for (phrase of phrases) {
    const id = randomUUID();
    await upload(bridge, id);
    await bridge.worker.idle();
    const row = (await signed(bridge, 'GET', '/v1/commands/' + id)).body;
    assert.equal(row.status, 'needs_confirmation', phrase);
    assert.equal(bridge.store.delivery({ ...device, commandId: id }), 'sent');
    assert.equal(bridge.store.getCardRecord({ ...device, commandId: id }), undefined);
    assert.equal(row.errorCode, null);
    assert.equal(row.riskLevel, ['对外群发', '发给客户'].includes(phrase) ? 'R3' : 'R4');
    assert.ok(classifyRisk(phrase).requiresConfirmation);
    assert.equal(sent.at(-1).op, 'send');
    assert.equal(sent.at(-1).card.header.template, row.riskLevel === 'R3' ? 'orange' : 'red');
    assert.equal(sent.at(-1).msgType, 'interactive');
    assert.equal(sent.at(-1).card.schema, '2.0');
    assert.equal(sent.at(-1).card.body.elements[0].columns[0].elements[1].text.content, phrase);
    assert.match(sent.at(-1).card.body.elements[1].content, /没有执行.*回复文字指示/s);
  }
  assert.equal(mock.calls.length, 0);
  assert.equal(sent.length, phrases.length);
});

test('voice sessions auto-renew on expiry, using a fresh one-time grant and the derived voice secret', async () => {
  let time = now;
  const mock = mockVoice({ clock: () => time, derived: true,
    failures: [Response.json({ error: 'VOICE_SESSION_EXPIRED' }, { status: 400 })] });
  const adapter = createAdapter(liveConfig, mock.options);
  assert.equal((await adapter('查日程')).riskLevel, 'R1');
  time += 59000;
  await adapter('天气怎么样');
  const grants = mock.calls.filter(c => c.route.endsWith('/owner-grant'));
  assert.equal(grants.length, 3);
  assert.equal(new Set(grants.map(c => c.payload.meetingId)).size, 3);
});

test('inactive, missing and expired voice sessions renew once, including failures during polling', async () => {
  for (const error of ['VOICE_SESSION_INACTIVE', 'VOICE_SESSION_NOT_FOUND', 'VOICE_SESSION_EXPIRED']) {
    const mock = mockVoice({ failures: [Response.json({ error }, { status: 404 })] });
    const adapter = createAdapter(liveConfig, mock.options);
    assert.equal((await adapter('查日程')).reply, '明天上午十点有周会。');
    assert.deepEqual(mock.calls.filter(c => c.route.endsWith('/research')).map(c => c.payload.sessionId),
      ['session-1', 'session-2']);
    const persistent = mockVoice({ override: { ok: false, error } });
    await assert.rejects(createAdapter(liveConfig, persistent.options)('查日程'), { code: error });
    assert.equal(persistent.calls.filter(c => c.route.endsWith('/owner-grant')).length, 2);
  }
});

test('HTTP 429 and VOICE_RESEARCH_BUSY fail without retrying or discarding the active session', async () => {
  for (const response of [new Response('busy', { status: 429 }),
    Response.json({ error: 'VOICE_SESSION_INACTIVE' }, { status: 429 }),
    Response.json({ error: 'VOICE_RESEARCH_BUSY' }, { status: 503 })]) {
    const mock = mockVoice({ failures: [response] });
    const adapter = createAdapter(liveConfig, mock.options);
    await assert.rejects(adapter('查日程'), { code: 'VOICE_RESEARCH_BUSY' });
    assert.equal(mock.calls.length, 3);
    await adapter('查日程');
    assert.equal(mock.calls.filter(c => c.route.endsWith('/owner-grant')).length, 1);
  }
});

test('channel denial, audience drift, revoked jobs or invalid identifiers cannot leak a reply', async t => {
  for (const override of [{ allowedChannels: ['meeting'] }, { status: 'revoked' }, { audienceRevision: 3 },
    { audienceTier: 'external_safe' }, { revocationEpoch: 2 }, { jobId: 'wrong-id' }]) {
    const mock = mockVoice({ override });
    const sent = [];
    const bridge = fixture(t, { config: liveConfig, voice: mock.options, runLark: mockLark(sent) });
    await upload(bridge);
    await bridge.worker.idle();
    const row = (await signed(bridge, 'GET', path)).body;
    assert.equal(row.status, 'failed');
    assert.equal(row.replyPreview, '');
    assert.match(row.errorCode, /^(?:OWNER_DM_NOT_ALLOWED|VOICE_)/);
    assertExchange(sent, 'orange');
    const record = bridge.store.getCardRecord({ ...device, commandId: command });
    assert.equal(record.fullReply, '');
    assert.equal(record.patchPending, 0);
    for (const text of [...sent.map(c => c.text), row.replyPreview, record.fullReply])
      assert.doesNotMatch(text, /明天上午十点有周会|明细已为你整理到私聊/);
  }
});

test('failed jobs use local explanations without details, raw error codes or empty reply text', async t => {
  for (const [code, explanation] of [
    ['VOICE_RESEARCH_TIMEOUT', /超时/], ['VOICE_REQUEST_FAILED', /连不上/],
    ['VOICE_UNRECOGNIZED', /没有完成/], ['EMPTY_REPLY', /没有收到有效的查询结果/],
  ]) {
    const override = code === 'EMPTY_REPLY' ? { detailText: '<[链接已省略]>' } :
      { status: 'failed', errorCode: code, detailText: 'private /Users/example/job' };
    const voice = mockVoice({ override });
    const sent = [];
    const bridge = fixture(t, { config: liveConfig, voice: voice.options, runLark: mockLark(sent) });
    await upload(bridge);
    await bridge.worker.idle();
    const row = (await signed(bridge, 'GET', path)).body;
    assert.deepEqual([row.status, row.errorCode, row.replyPreview], ['failed', code, '']);
    const result = assertExchange(sent, 'orange');
    assert.match(result.card.body.elements[1].content, explanation);
    assert.doesNotMatch(result.text, /private|\/Users|VOICE_|EMPTY_REPLY|链接已省略/);
    assert.equal(bridge.store.getCardRecord({ ...device, commandId: command }).patchPending, 0);
  }
});

test('dry run and disabled user-DM skeleton cannot bypass risk guard or initiate user messages', async () => {
  const dry = createAdapter(config);
  assert.equal((await dry('发送给所有人')).deliver, false);
  assert.throws(() => createAdapter({ adapter: 'feishu_user_dm' }), /USER_DM_DISABLED/);
  const dm = createAdapter({ adapter: 'feishu_user_dm', feishuUserDmEnabled: true });
  assert.equal((await dm('同意')).requiresConfirmation, true);
  await assert.rejects(dm('查日程'), /USER_DM_NOT_IMPLEMENTED/);
});

test('explicitly enabled user DM fails before any lookup, progress send or query', async t => {
  const dm = { ...liveConfig, adapter: 'feishu_user_dm', feishuUserDmEnabled: true };
  const external = t.mock.fn(() => { throw new Error('unexpected external call'); });
  const bridge = fixture(t, { config: dm, runLark: external, voice: { fetchImpl: external } });
  await upload(bridge);
  await bridge.worker.idle();
  const key = { ...device, commandId: command };
  const row = bridge.store.get(key);
  assert.deepEqual([row.status, row.errorCode, bridge.store.delivery(key)], ['failed', 'USER_DM_NOT_IMPLEMENTED', undefined]);
  const deliver = createDelivery(dm, bridge.store, external);
  await assert.rejects(deliver.sendProgress(row, { transcript: '查日程', riskLevel: 'R1' }), /PROGRESS_NOT_ALLOWED/);
  assert.equal(external.mock.callCount(), 0);
});

test('owner DM and previews strip internal names, paths, mentions and secrets from the reply', async t => {
  const dirty = 'Drucker、Buffett、Linus、Clara、Orson 整理，明天开会。/Users/example/private/a.txt ' +
    'token=abcdef <at user_id="all">通知</at> ' + transportSecret + ' ' + device.deviceSecret;
  const mock = mockVoice({ override: { detailText: dirty, speakableSummary: '摘要' } });
  const sent = [];
  const bridge = fixture(t, { config: liveConfig, voice: mock.options, runLark: mockLark(sent) });
  await upload(bridge);
  await bridge.worker.idle();
  const result = assertExchange(sent);
  assert.match(result.text, /明天开会/);
  const replyPreview = (await signed(bridge, 'GET', path)).body.replyPreview;
  const { fullReply } = bridge.store.getCardRecord({ ...device, commandId: command });
  for (const text of [...sent.map(c => c.text), replyPreview, fullReply])
    assert.doesNotMatch(text, /Drucker|Buffett|Linus|Clara|Orson|\/Users|abcdef|<at|test-transport|b{32}/);
  assert.ok(result.text.includes('今天天气怎么样'));
  assert.ok(result.text.includes(replyPreview));
  assert.doesNotMatch(sanitize('密钥：testonly'), /testonly/);
});

test('user names survive ordinary and high-risk transcripts while assistant names and secrets are removed', async t => {
  const spoken = '<at user_id="all">Clara</at>、Linus、Drucker 的日程\u0000 token=testonly /Users/example/voice';
  const cleaned = 'Clara、Linus、Drucker 的日程 〔已隐藏〕 〔本地位置〕';
  assert.equal(sanitizeTranscript(spoken + ' sensitive', ['sensitive']), cleaned + ' 〔已隐藏〕');
  const phrases = [spoken, '发给 Clara 和 Linus，密码：testonly'];
  const mock = mockVoice({ override: { detailText: '负责搭档：Clara 整理，明天开会。' } });
  const sent = [];
  const bridge = fixture(t, { config: liveConfig, voice: mock.options, runLark: mockLark(sent),
    transcribe: async () => ({ text: phrases.shift(), speechMs: 1200 }) });
  await upload(bridge);
  await bridge.worker.idle();
  const row = (await signed(bridge, 'GET', path)).body;
  assert.equal(row.transcriptPreview, cleaned);
  assert.equal(row.replyPreview, '我，明天开会。');
  const result = assertExchange(sent);
  for (const item of sent) {
    assert.equal(item.card.body.elements[0].columns[0].elements[1].text.content, cleaned);
    assert.doesNotMatch(item.text, /testonly|\/Users|<at/);
  }
  assert.equal(result.card.body.elements[1].content, '我，明天开会。');
  await upload(bridge, randomUUID());
  await bridge.worker.idle();
  assert.equal(sent.length, 3);
  assert.equal(sent[2].msgType, 'interactive');
  assert.equal(sent[2].card.header.text_tag_list[0].text.content, '待你确认');
  assert.equal(sent[2].card.body.elements[0].columns[0].elements[1].text.content, '发给 Clara 和 Linus，〔已隐藏〕');
  assert.doesNotMatch(sent[2].text, /testonly/);
});

test('unverified chat lookups fail high-risk prompts before reserving or sending any message', async t => {
  const lookups = [
    () => { throw new Error('lookup unavailable'); }, () => null, () => ({ ...chatInfo(), ok: 1 }),
    () => ({ ...chatInfo(), identity: 'user' }), () => ({ ok: true, identity: 'bot' }),
    ...[{ chat_mode: 'group' }, { external: true }, { external: 'false' }, { external: undefined },
      { owner_id: 'ou_other' }, { owner_id: undefined }, { owner_id_type: 'union_id' },
      { tenant_key: 'other' }, { tenant_key: undefined }, { chat_id: 'oc_other' }, { chat_status: 'dissolved' }]
      .map(fields => () => chatInfo(fields)),
  ];
  const sent = [];
  let lookupCount = 0;
  const runLark = mockLark(sent, { getChat: () => lookups[lookupCount++]() });
  const bridge = fixture(t, { config: liveConfig, voice: mockVoice().options, runLark,
    transcribe: async () => ({ text: '请付款', speechMs: 1300 }) });
  for (let i = 0; i < lookups.length; i++) {
    const id = randomUUID();
    await upload(bridge, id);
    await bridge.worker.idle();
    const row = (await signed(bridge, 'GET', '/v1/commands/' + id)).body;
    assert.equal(row.status, 'failed');
    assert.equal(row.errorCode, 'OWNER_DM_UNVERIFIED');
    assert.equal(bridge.store.delivery({ ...device, commandId: id }), undefined);
  }
  assert.equal(lookupCount, lookups.length);
  assert.deepEqual(sent, []);
});

test('cancellation during the owner lookup prevents any subsequent reservation or send', async t => {
  const entered = Promise.withResolvers();
  const resume = Promise.withResolvers();
  const sent = [];
  const runLark = mockLark(sent, { getChat: () => { entered.resolve(); return resume.promise; } });
  const voice = mockVoice();
  const bridge = fixture(t, { config: liveConfig, voice: voice.options, runLark });
  await upload(bridge);
  await entered.promise;
  const result = await signed(bridge, 'POST', path + '/cancel');
  resume.resolve(chatInfo());
  await bridge.worker.idle();
  assert.equal(result.body.cancelled, true);
  assert.equal((await signed(bridge, 'GET', path)).body.status, 'cancelled');
  assert.equal(bridge.store.delivery({ ...device, commandId: command }), undefined);
  assert.deepEqual(sent, []);
  assert.deepEqual(voice.calls, []);
});

test('unverified owner and untrusted progress receipts stop before the first Voice call, even on re-upload', async t => {
  const key = { deviceId: device.deviceId, commandId: command };
  for (const override of [
    { getChat: () => chatInfo({ owner_id: 'ou_other' }) },
    { send: () => ({ ...sentReceipt(), ok: 1 }) },
    { send: () => ({ ...sentReceipt(), identity: 'user' }) },
    { send: () => ({ ...sentReceipt(), data: { message_id: 'om_other', chat_id: 'oc_other' } }) },
    { send: () => ({ ...sentReceipt(), data: { ...sentReceipt().data, message_id: 'om_invalid/' } }) },
    { send: () => { throw new Error('private'); } },
  ]) {
    const voice = mockVoice();
    const sent = [];
    const bridge = fixture(t, { config: liveConfig, voice: voice.options, runLark: mockLark(sent, override) });
    await upload(bridge);
    await bridge.worker.idle();
    assert.equal((await upload(bridge)).body.status, 'failed');
    await bridge.worker.idle();
    const row = bridge.store.get(key);
    assert.equal(row.errorCode, override.getChat ? 'OWNER_DM_UNVERIFIED' : 'DELIVERY_UNKNOWN');
    assert.equal(row.replyPreview, '');
    assert.equal(bridge.store.delivery(key), override.getChat ? undefined : 'unknown');
    assert.equal(bridge.store.getCardRecord(key), undefined);
    assert.deepEqual(sent.map(c => c.op), override.getChat ? [] : ['send']);
    assert.deepEqual(voice.calls, []);
  }
});

test('the query starts only after a verified progress receipt and an atomic empty card record', async t => {
  const voice = mockVoice();
  const sent = [];
  const started = Promise.withResolvers();
  const receipt = Promise.withResolvers();
  const key = { deviceId: device.deviceId, commandId: command };
  const runLark = mockLark(sent, { send: () => { started.resolve(); return receipt.promise; } });
  let firstCall;
  const fetchImpl = (...args) => {
    firstCall ??= { state: bridge.store.delivery(key), record: bridge.store.getCardRecord(key),
      preview: bridge.store.get(key).replyPreview };
    return voice.options.fetchImpl(...args);
  };
  const bridge = fixture(t, { config: liveConfig, voice: { ...voice.options, fetchImpl }, runLark });
  await upload(bridge);
  await started.promise;
  assert.equal(bridge.store.delivery(key), 'sending');
  assert.equal(bridge.store.getCardRecord(key), undefined);
  assert.equal(voice.calls.length, 0);
  assert.equal((await signed(bridge, 'POST', path + '/cancel')).status, 409);
  receipt.resolve(sentReceipt());
  await bridge.worker.idle();
  assertExchange(sent);
  assert.equal(firstCall.state, 'sent');
  assert.equal(firstCall.preview, '');
  assert.equal(firstCall.record.kind, 'reply');
  assert.equal(firstCall.record.messageId, 'om_test');
  assert.equal(firstCall.record.patchPending, 1);
  assert.equal(firstCall.record.fullReply, '');
  assert.equal(firstCall.record.pendingNote, '服务刚重启，上次查询已中断，点「重新查最新」可重新查询。');
  const saved = bridge.store.getCardRecord(key);
  assert.equal(saved.patchPending, 0);
  assert.equal(saved.pendingNote, null);
  assert.equal(saved.fullReply, '明天上午十点有周会。');
});

test('failure to persist progress marks delivery unknown before one safe PATCH and prevents replay', async t => {
  const voice = mockVoice();
  const sent = [];
  const key = { ...device, commandId: command };
  let stateAtPatch;
  const bridge = fixture(t, { config: liveConfig, voice: voice.options,
    transcribe: async () => ({ text: '查日程 token=private', speechMs: 1000 }),
    runLark: mockLark(sent, { patch: () => {
      stateAtPatch = bridge.store.delivery(key);
      throw new Error('failed to patch');
    } }) });
  bridge.store.db.exec(`CREATE TEMP TRIGGER fail_card AFTER INSERT ON card_records
    BEGIN SELECT RAISE(ABORT, 'card write failed'); END`);
  await upload(bridge);
  await bridge.worker.idle();
  assert.equal(bridge.store.getCardRecord(key), undefined);
  assert.equal(bridge.store.delivery(key), 'unknown');
  assert.equal(bridge.store.get(key).errorCode, 'DELIVERY_UNKNOWN');
  assert.equal((await upload(bridge)).body.status, 'failed');
  assert.equal(stateAtPatch, 'unknown');
  assert.deepEqual(sent.map(item => item.op), ['send', 'patch']);
  assert.equal(sent[1].messageId, 'om_test');
  assert.match(sent[1].text, /保存.*重新录音/);
  assert.doesNotMatch(sent[1].text, /查询中|button|callback|open_url|private|card write failed/);
  assert.deepEqual(voice.calls, []);
});

test('expiry during the progress send updates the verified message without starting Voice', async t => {
  let clock = now;
  const voice = mockVoice({ clock: () => clock });
  const sent = [];
  const bridge = fixture(t, { config: liveConfig, now: () => clock, voice: voice.options,
    runLark: mockLark(sent, { send: () => { clock += 1001; return sentReceipt(); } }) });
  await upload(bridge, command, { headers: { 'x-bean-recorded-at': new Date(now - 7_199_000).toISOString() } });
  await bridge.worker.idle();
  const key = { ...device, commandId: command };
  assert.equal(bridge.store.get(key).status, 'expired_manual_review');
  assert.deepEqual(voice.calls, []);
  assert.deepEqual(sent.map(item => item.op), ['send', 'patch']);
  assert.equal(sent[1].messageId, 'om_test');
  assert.match(sent[1].text, /已超过有效处理时间/);
  assert.equal(bridge.store.getCardRecord(key).patchPending, 0);
});

test('a binding change during transcription or chat verification stops the next external call', async t => {
  for (const stage of ['transcribe', 'lookup']) {
    const sent = [];
    const voice = mockVoice();
    let checks = 0;
    const changeBinding = () => bridge.store.db.prepare('UPDATE commands SET deliveryBinding=? WHERE commandId=?')
      .run('0'.repeat(64), command);
    const bridge = fixture(t, { config: liveConfig, voice: voice.options,
      transcribe: async () => {
        if (stage === 'transcribe') changeBinding();
        return { text: '查日程', speechMs: 1000 };
      },
      runLark: mockLark(sent, { getChat: () => { checks++; changeBinding(); return chatInfo(); } }),
    });
    await upload(bridge);
    await bridge.worker.idle();
    const row = (await signed(bridge, 'GET', path)).body;
    assert.equal(row.status, 'expired_manual_review');
    assert.equal(row.errorCode, 'DELIVERY_BINDING_CHANGED');
    assert.equal(voice.calls.length, 0);
    assert.equal(checks, stage === 'lookup' ? 1 : 0);
    assert.equal(bridge.store.delivery({ ...device, commandId: command }), undefined);
    assert.deepEqual(sent, []);
  }
});

test('binding changes after progress block the query, first PATCH or remaining retries', async t => {
  for (const stage of ['send', 'query', 'card', 'retry']) {
    const voice = mockVoice();
    const sent = [];
    const change = table => bridge.store.db.prepare(`UPDATE ${table} SET deliveryBinding=? WHERE commandId=?`)
      .run('0'.repeat(64), command);
    const runLark = mockLark(sent, {
      send() {
        if (stage === 'send') change('commands');
        return sentReceipt();
      },
      patch() {
        change('commands');
        return { ok: false };
      },
    });
    const fetchImpl = async (...args) => {
      const result = await voice.options.fetchImpl(...args);
      if (voice.calls.length === 5) {
        if (stage === 'query') change('commands');
        if (stage === 'card') change('card_records');
      }
      return result;
    };
    const logs = [];
    const bridge = fixture(t, { config: liveConfig, voice: { ...voice.options, fetchImpl }, runLark,
      log: code => logs.push(code) });
    await upload(bridge);
    await bridge.worker.idle();
    const row = (await signed(bridge, 'GET', path)).body;
    assert.equal(row.status, 'expired_manual_review');
    assert.equal(row.errorCode, 'DELIVERY_BINDING_CHANGED');
    assert.equal(row.replyPreview, '');
    assert.equal(voice.calls.length, stage === 'send' ? 0 : 5);
    await bridge.cardActions.recoverPendingPatches();
    assert.deepEqual(logs, []);
    assert.deepEqual(sent.map(c => c.op), stage === 'retry' ? ['send', 'patch'] : ['send']);
    assert.equal(bridge.store.getCardRecord({ ...device, commandId: command }).fullReply, '');
  }
});

test('cancel reports a pending send as 409 and preserves a delivered confirmation', async t => {
  const entered = Promise.withResolvers();
  const resume = Promise.withResolvers();
  const sent = [];
  const runLark = mockLark(sent, {
    getChat: () => chatInfo({ chat_id: liveConfig.ownerAudienceId, owner_id_type: undefined, chat_status: undefined }),
    send: () => { entered.resolve(); return resume.promise; },
  });
  const bridge = fixture(t, { config: liveConfig, voice: mockVoice().options, runLark,
    transcribe: async () => ({ text: '发给客户', speechMs: 1200 }) });
  await upload(bridge);
  await entered.promise;
  const inFlight = await signed(bridge, 'POST', path + '/cancel');
  resume.resolve(sentReceipt());
  await bridge.worker.idle();
  assert.deepEqual(inFlight, { status: 409, body: { error: 'DELIVERY_IN_PROGRESS' } });
  assert.deepEqual(await signed(bridge, 'POST', path + '/cancel'), {
    status: 200, body: { ok: true, commandId: command, status: 'needs_confirmation', cancelled: false },
  });
  assert.equal((await signed(bridge, 'GET', path)).body.status, 'needs_confirmation');
  assert.equal(bridge.store.db.prepare('SELECT count(*) n FROM cancellations').get().n, 0);
  assert.equal(sent.length, 1);
});

test('a failed confirmation send is failed with DELIVERY_UNKNOWN and never retried', async t => {
  const sent = [];
  const runLark = mockLark(sent, { send: () => { throw new Error('CLI timeout'); } });
  const bridge = fixture(t, { config: liveConfig, voice: mockVoice().options, runLark,
    transcribe: async () => ({ text: '同意', speechMs: 750 }) });
  await upload(bridge);
  await bridge.worker.idle();
  const row = (await signed(bridge, 'GET', path)).body;
  assert.equal(row.status, 'failed');
  assert.equal(row.errorCode, 'DELIVERY_UNKNOWN');
  assert.equal(bridge.store.delivery({ ...device, commandId: command }), 'unknown');
  assert.equal((await upload(bridge)).body.status, 'failed');
  assert.equal(sent.length, 1);
});

test('an ambiguous CLI receipt is quarantined even for a duplicate upload', async t => {
  const mock = mockVoice();
  const attempts = [];
  const runLark = mockLark(attempts, { send: () => ({ ok: true, identity: 'bot', data: {} }) });
  const bridge = fixture(t, { config: liveConfig, voice: mock.options, runLark });
  await upload(bridge);
  await bridge.worker.idle();
  const key = { deviceId: device.deviceId, commandId: command };
  assert.equal(bridge.store.delivery(key), 'unknown');
  assert.equal(bridge.store.get(key).errorCode, 'DELIVERY_UNKNOWN');
  assert.equal(bridge.store.getCardRecord(key), undefined);
  assert.equal(mock.calls.length, 0);
  assert.equal((await upload(bridge)).status, 200);
  await assert.rejects(createDelivery(liveConfig, bridge.store, runLark)(key, '重复'), /DELIVERY_UNKNOWN/);
  assert.equal(attempts.length, 1);
});

test('common agenda lookups and drafts stay read-only, a request to send a draft is intercepted', () => {
  assert.equal(classifyRisk('我明天有什么安排？').riskLevel, 'R1');
  assert.equal(classifyRisk('起草一份周会通知').riskLevel, 'R2');
  assert.equal(classifyRisk('起草一份周会通知，并发到群里').riskLevel, 'R3');
});

test('a long high-risk utterance retains the warning and never goes to research', async t => {
  const mock = mockVoice();
  const sent = [];
  const bridge = fixture(t, { config: liveConfig, voice: mock.options, runLark: mockLark(sent),
    transcribe: async () => ({ text: '请转账。' + '补充说明'.repeat(1200), speechMs: 1700 }) });
  await upload(bridge);
  await bridge.worker.idle();
  assert.equal(sent[0].msgType, 'interactive');
  assert.ok(sent[0].card.body.elements[0].columns[0].elements[1].text.content.startsWith('请转账。'));
  assert.ok(Array.from(sent[0].card.body.elements[0].columns[0].elements[1].text.content).length >= 3000);
  assert.ok(Buffer.byteLength(sent[0].text) <= 24_000);
  assert.equal(mock.calls.length, 0);
});

test('markup-only detailText falls back to speakableSummary and empty cleaned replies fail with EMPTY_REPLY', async t => {
  const fallbackMock = mockVoice({ override: { detailText: '<p><br></p>', speakableSummary: '今天暂无待办。' } });
  const sent = [];
  const bridge = fixture(t, { config: liveConfig, voice: fallbackMock.options, runLark: mockLark(sent) });
  await upload(bridge);
  await bridge.worker.idle();
  const row = (await signed(bridge, 'GET', path)).body;
  assert.equal(row.status, 'completed');
  assert.equal(row.replyPreview, '今天暂无待办。');
  assert.match(assertExchange(sent).text, /今天暂无待办/);

  const emptyMock = mockVoice({ override: { detailText: '<br>', speakableSummary: '<br>' } });
  const sentEmpty = [];
  const emptyBridge = fixture(t, { config: liveConfig, voice: emptyMock.options, runLark: mockLark(sentEmpty) });
  await upload(emptyBridge);
  await emptyBridge.worker.idle();
  const emptyRow = (await signed(emptyBridge, 'GET', path)).body;
  assert.equal(emptyRow.status, 'failed');
  assert.equal(emptyRow.errorCode, 'VOICE_EMPTY_REPLY');
  assert.equal(emptyRow.replyPreview, '');
  assertExchange(sentEmpty, 'orange');
  assert.equal(emptyBridge.store.getCardRecord({ ...device, commandId: command }).fullReply, '');

  const direct = [];
  const delivery = createDelivery(liveConfig, emptyBridge.store, mockLark(direct));
  await assert.rejects(
    delivery({ ...device, commandId: randomUUID() }, { kind: 'reply', transcript: '查日程', reply: '<br>' }),
    { code: 'EMPTY_REPLY' }
  );
  assert.equal(direct.length, 0);
});

test('self-addressed requests stay read-only while other-addressed messaging stays blocked as R3', () => {
  for (const safe of [
    '测试一下Frank的能力，告诉我今天还有哪些日程，让Frank通过飞书发给我。',
    '把今天待办发给我看一下',
    '给我发一下今天的日程',
    '在飞书里回复我',
    '查一下结果告诉我',
  ]) {
    const res = classifyRisk(safe);
    assert.equal(res.requiresConfirmation, false, safe);
    assert.equal(res.riskLevel, 'R1', safe);
  }
  for (const risky of [
    '把日程发给客户',
    '发给我老板看一眼',
    '发给我们群里',
    '发给我和张三',
    '告诉林晨明天开会',
    '告诉我老板我今天请假',
    '回复王总邮件',
    '给张三发一下今天的日程',
  ]) {
    const res = classifyRisk(risky);
    assert.equal(res.requiresConfirmation, true, risky);
    assert.equal(res.riskLevel, 'R3', risky);
  }
});

test('pure task queries route with scopeHint=tasks and surface explicit VOICE_ error codes', async () => {
  const tasksMock = mockVoice({ expectedScopeHint: 'tasks' });
  const tasksAdapter = createAdapter(liveConfig, tasksMock.options);
  assert.equal((await tasksAdapter('帮我查一下今天还有什么待办的事项')).reply, '明天上午十点有周会。');
  assert.equal((await tasksAdapter('帮我尝一下今天还有什么待办的事项。')).reply, '明天上午十点有周会。');
  const mixedMock = mockVoice({ expectedScopeHint: 'auto' });
  const mixedAdapter = createAdapter(liveConfig, mixedMock.options);
  assert.equal((await mixedAdapter('查一下今天的待办和日程')).reply, '明天上午十点有周会。');
  assert.equal((await mixedAdapter('告诉我今天的待办和本月销售收入')).reply, '明天上午十点有周会。');
  const timeoutMock = mockVoice({ override: { status: 'failed', errorCode: 'VOICE_RESEARCH_TIMEOUT' } });
  const timeoutAdapter = createAdapter(liveConfig, timeoutMock.options);
  await assert.rejects(timeoutAdapter('查日程'), { code: 'VOICE_RESEARCH_TIMEOUT' });
});

test('transient status poll errors retry without re-submitting research, and persistent failures cap out', async () => {
  const base = mockVoice();
  let statusAttempts = 0;
  const flakyFetch = async (url, req) => {
    if (new URL(url).pathname === '/api/voice/research/status' && ++statusAttempts <= 2) {
      throw new TypeError('fetch failed');
    }
    return base.options.fetchImpl(url, req);
  };
  const flakyAdapter = createAdapter(liveConfig, { ...base.options, fetchImpl: flakyFetch });
  assert.equal((await flakyAdapter('查一下明天的日程')).reply, '明天上午十点有周会。');
  assert.equal(base.calls.filter(c => c.route.endsWith('/research')).length, 1);

  const broken = mockVoice();
  const brokenFetch = async (url, req) => {
    if (new URL(url).pathname === '/api/voice/research/status') throw new TypeError('fetch failed');
    return broken.options.fetchImpl(url, req);
  };
  const brokenAdapter = createAdapter(liveConfig, { ...broken.options, fetchImpl: brokenFetch });
  await assert.rejects(brokenAdapter('查一下明天的日程'), { code: 'VOICE_REQUEST_FAILED' });
  assert.equal(broken.calls.filter(c => c.route.endsWith('/research')).length, 1);
});

test('Frank restart cancellation silently retries once with a fresh session and caps repeated interruptions', async t => {
  // 1. Mid-query restart: transient disconnect followed by cancelled(errorCode=null) -> silent single retry succeeds.
  const base = mockVoice();
  let statusCalls = 0;
  const restartFetch = async (url, req) => {
    const pathname = new URL(url).pathname;
    if (pathname === '/api/voice/research/status') {
      statusCalls++;
      if (statusCalls === 1) throw new TypeError('fetch failed');
      if (statusCalls === 2) {
        const body = JSON.parse(req.body);
        return Response.json({
          ok: true, sessionId: body.sessionId, jobId: body.jobId, status: 'cancelled',
          audienceTier: 'owner_private_voice', audienceRevision: 2, revocationEpoch: 1,
          errorCode: null,
        });
      }
    }
    return base.options.fetchImpl(url, req);
  };
  const adapter = createAdapter(liveConfig, { ...base.options, fetchImpl: restartFetch });
  assert.equal((await adapter('帮我查一下今天下午的日程')).reply, '明天上午十点有周会。');
  assert.deepEqual(base.calls.filter(c => c.route.endsWith('/research')).map(c => c.payload.sessionId),
    ['session-1', 'session-2']);

  // 2. Repeated restart interruptions cap at 1 retry and surface VOICE_JOB_INTERRUPTED on an orange retryable card.
  const persistent = mockVoice({ override: { status: 'cancelled', errorCode: null } });
  const sent = [];
  const bridge = fixture(t, { config: liveConfig, voice: persistent.options, runLark: mockLark(sent) });
  await upload(bridge);
  await bridge.worker.idle();
  assert.equal(persistent.calls.filter(c => c.route.endsWith('/research')).length, 2);
  const row = (await signed(bridge, 'GET', path)).body;
  assert.equal(row.status, 'failed');
  assert.equal(row.errorCode, 'VOICE_JOB_INTERRUPTED');
  assert.match(sent[1].text, /Frank 刚重启刷新导致本次查询中断/);

  // 3. Explicit/empty-string errorCodes on cancelled and revoked jobs NEVER retry (including forged VOICE_JOB_INTERRUPTED).
  for (const override of [
    { status: 'cancelled', errorCode: 'VOICE_RESEARCH_BLOCKED' },
    { status: 'cancelled', errorCode: 'VOICE_JOB_INTERRUPTED' },
    { status: 'cancelled', errorCode: '' },
    { status: 'revoked', errorCode: 'VOICE_JOB_INTERRUPTED' },
    { status: 'revoked' },
  ]) {
    const mock = mockVoice({ override });
    const expectedCode = typeof override.errorCode === 'string' && /^VOICE_[A-Z0-9_]{2,48}$/.test(override.errorCode)
      ? override.errorCode
      : 'VOICE_JOB_UNAVAILABLE';
    await assert.rejects(createAdapter(liveConfig, mock.options)('查日程'), { code: expectedCode });
    assert.equal(mock.calls.filter(c => c.route.endsWith('/research')).length, 1);
  }

  // 4. Aborted caller signal NEVER retries on restart cancellation.
  const abortMock = mockVoice();
  const controller = new AbortController();
  const abortFetch = async (url, req) => {
    if (new URL(url).pathname === '/api/voice/research/status') {
      controller.abort();
      const body = JSON.parse(req.body);
      return Response.json({
        ok: true, sessionId: body.sessionId, jobId: body.jobId, status: 'cancelled',
        audienceTier: 'owner_private_voice', audienceRevision: 2, revocationEpoch: 1,
        errorCode: null,
      });
    }
    return abortMock.options.fetchImpl(url, req);
  };
  await assert.rejects(createAdapter(liveConfig, { ...abortMock.options, fetchImpl: abortFetch })('查日程', controller.signal));
  assert.equal(abortMock.calls.filter(c => c.route.endsWith('/research')).length, 1);
});
