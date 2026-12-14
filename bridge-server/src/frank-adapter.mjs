import { createHmac, randomUUID } from 'node:crypto';
import { setTimeout as sleep } from 'node:timers/promises';
import { BridgeError } from './config.mjs';
import { classifyRisk, confirmationPrompt } from './risk-guard.mjs';

const BASE = 'http://127.0.0.1:3094';
const OWNER = 'owner_private_voice';
const sessionErrors = new Set(['VOICE_SESSION_INACTIVE', 'VOICE_SESSION_NOT_FOUND', 'VOICE_SESSION_EXPIRED']);
const RESTART_INTERRUPTED = Symbol('restart_interrupted');
const hmac = (key, data) => createHmac('sha256', key).update(data, 'utf8').digest('hex');
const expires = value => typeof value === 'number' ? value : Date.parse(value);
const validId = value => typeof value === 'string' && value.length > 0 && value.length <= 512;

function verifyAudience(result, session) {
  if (result.sessionId !== session.sessionId || result.audienceTier !== OWNER ||
      result.audienceRevision !== session.audienceRevision || result.revocationEpoch !== session.revocationEpoch)
    throw new BridgeError('VOICE_AUDIENCE_CHANGED');
}

function voiceBridge({ transportSecret, voiceBridgeSecret, fetchImpl = fetch, now = Date.now, pollMs = 1500 }) {
  if (typeof transportSecret !== 'string' || transportSecret.length < 40)
    throw new BridgeError('TRANSPORT_SECRET_REQUIRED');
  const voiceKey = voiceBridgeSecret ?? hmac(transportSecret, 'frank.voice_bridge.v1');
  if (typeof voiceKey !== 'string' || voiceKey.length < 40 || voiceKey === transportSecret)
    throw new BridgeError('VOICE_SECRET_INVALID');

  async function post(route, payload, signal, assertAuthorized = () => {}) {
    assertAuthorized();
    const path = '/api/voice/' + route;
    const grant = route === 'owner-grant';
    const body = JSON.stringify(payload);
    if (Buffer.byteLength(body) > 150_000 || body.includes(transportSecret) || body.includes(voiceKey))
      throw new BridgeError('VOICE_INPUT_REJECTED');
    const timestamp = String(now());
    const signature = hmac(grant ? transportSecret : voiceKey, ['POST', path, timestamp, body].join('\n'));
    const response = await fetchImpl(BASE + path, {
      method: 'POST', redirect: 'error', body,
      signal: AbortSignal.any([signal, AbortSignal.timeout(20_000)]),
      headers: {
        'content-type': 'application/json', 'x-frank-timestamp': timestamp,
        [grant ? 'x-frank-signature' : 'x-frank-voice-signature']: signature,
      },
    });
    if (response.status === 429) throw new BridgeError('VOICE_RESEARCH_BUSY');
    const data = await response.json();
    if (data?.error === 'VOICE_RESEARCH_BUSY') throw new BridgeError('VOICE_RESEARCH_BUSY');
    if (sessionErrors.has(data?.error)) throw new BridgeError(data.error);
    if (response.status !== (route === 'research' ? 202 : 200) || data?.ok !== true)
      throw new BridgeError('VOICE_REQUEST_FAILED');
    return data;
  }

  async function open(signal, assertAuthorized = () => {}) {
    const meetingId = 'bean-' + randomUUID();
    const grant = await post('owner-grant', { meetingId, sourceHint: 'frank-bean-bridge' }, signal, assertAuthorized);
    if (grant.meetingId !== meetingId || !validId(grant.grantToken) || !(expires(grant.expiresAt) > now()))
      throw new BridgeError('VOICE_GRANT_INVALID');
    const session = await post('sessions', {
      meetingId, platform: 'private_voice', requestedTier: OWNER, ownerGrantToken: grant.grantToken,
      verifiedSoloOwner: true, participantCount: 1,
    }, signal, assertAuthorized);
    if (session.meetingId !== meetingId || !validId(session.sessionId) || session.audienceTier !== OWNER ||
        !Number.isSafeInteger(session.audienceRevision) || !Number.isSafeInteger(session.revocationEpoch) ||
        !(expires(session.expiresAt) > now())) throw new BridgeError('VOICE_SESSION_INVALID');
    return session;
  }

  function pickScopeHint(query) {
    const clean = query.normalize('NFKC').toLowerCase().replace(/[\s\p{P}\p{S}\p{Cf}]/gu, '');
    const pureTask = /^(?:(?:frank|帮我|麻烦|请|你){0,3}(?:查|看|尝|告诉|列|汇报|整理|说)(?:一下|下|一|我)?){0,2}(?:今天|今日|今天上午|今天下午|今天晚上|目前|现在|当前|最近|本周|这周|我|我的){0,3}(?:还有|有|的){0,2}(?:什么|哪些|多少|几个|几项)?(?:在办|待办|任务)(?:的)?(?:事项|清单|列表|进度|情况)?(?:有哪些|是什么|有什么|吗|呢|吧|呀|啊){0,2}$/u;
    return pureTask.test(clean) ? 'tasks' : 'auto';
  }

  async function research(session, query, signal, assertAuthorized = () => {}) {
    const { sessionId, audienceRevision, revocationEpoch } = session;
    const job = await post('research', {
      sessionId, expectedAudienceRevision: audienceRevision, expectedRevocationEpoch: revocationEpoch,
      query, scopeHint: pickScopeHint(query),
    }, signal, assertAuthorized);
    verifyAudience(job, session);
    if (!validId(job.jobId) || !['queued', 'running', 'ready'].includes(job.status))
      throw new BridgeError('VOICE_JOB_INVALID');
    let transientErrors = 0;
    for (;;) {
      signal.throwIfAborted();
      if (expires(session.expiresAt) <= now()) throw new BridgeError('VOICE_SESSION_EXPIRED');
      let result;
      try {
        result = await post('research/status', { sessionId, jobId: job.jobId }, signal, assertAuthorized);
        transientErrors = 0;
      } catch (error) {
        if (signal.aborted) throw error;
        if (error instanceof BridgeError && error.code !== 'VOICE_REQUEST_FAILED') throw error;
        if (++transientErrors >= 5) throw error instanceof BridgeError ? error : new BridgeError('VOICE_REQUEST_FAILED');
        await sleep(Math.min(pollMs * transientErrors, 5_000), undefined, { signal });
        continue;
      }
      verifyAudience(result, session);
      if (result.jobId !== job.jobId) throw new BridgeError('VOICE_JOB_INVALID');
      if (result.status === 'ready') {
        if (!Array.isArray(result.allowedChannels) || !result.allowedChannels.includes('owner_dm'))
          throw new BridgeError('OWNER_DM_NOT_ALLOWED');
        if (expires(session.expiresAt) <= now()) throw new BridgeError('VOICE_SESSION_EXPIRED');
        const answer = [result.detailText, result.speakableSummary]
          .find(t => typeof t === 'string' && t.replace(/<\/?[a-z][a-z0-9-]*\b[^>]*>/giu, '').trim());
        if (!answer) throw new BridgeError('VOICE_EMPTY_REPLY');
        return answer.trim();
      }
      if (!['queued', 'running'].includes(result.status)) {
        if (result.status === 'cancelled' && result.errorCode == null) {
          const interrupted = new BridgeError('VOICE_JOB_INTERRUPTED');
          interrupted[RESTART_INTERRUPTED] = true;
          throw interrupted;
        }
        const code = typeof result.errorCode === 'string' && /^VOICE_[A-Z0-9_]{2,48}$/.test(result.errorCode)
          ? result.errorCode
          : 'VOICE_JOB_UNAVAILABLE';
        throw new BridgeError(code);
      }
      await sleep(pollMs, undefined, { signal });
    }
  }

  // The queue has one consumer. Grants live only for the session handshake.
  let session;
  async function query(text, signal, assertAuthorized = () => {}) {
    for (let attempt = 0; attempt < 2; attempt++) {
      try {
        assertAuthorized();
        if (!session || expires(session.expiresAt) <= now() + 5000) session = await open(signal, assertAuthorized);
        return await research(session, text, signal, assertAuthorized);
      } catch (error) {
        if (signal.aborted) throw error;
        if (error instanceof BridgeError && (error.code === 'VOICE_RESEARCH_BUSY' || error.status === 401 || error.status === 403)) throw error;
        session = undefined;
        const restarted = error instanceof BridgeError && error[RESTART_INTERRUPTED] === true;
        if (attempt || !(error instanceof BridgeError) || (!sessionErrors.has(error.code) && !restarted)) throw error;
        assertAuthorized();
        if (restarted) await sleep(Math.min(pollMs, 1000), undefined, { signal });
      }
    }
  }
  return { open, post, query };
}

// Finalization ends a session and revokes its active jobs. Never borrow the query session.
export function createTodoCandidate(config, options = {}) {
  const voice = config.adapter === 'voice_bridge' ? voiceBridge(options) : null;
  return async ({ text, dueDate, idempotencyKey }, hooks = {}) => {
    const assertAuthorized = typeof hooks === 'function' ? () => {} : (hooks.assertAuthorized ?? (() => {}));
    const beforeSend = typeof hooks === 'function' ? hooks : (hooks.beforeSend ?? (() => {}));
    if (config.adapter === 'dry_run') return null;
    if (!voice) throw new BridgeError('VOICE_UNAVAILABLE', 503);
    const title = (text.split(/[\r\n。！？.!?；;]/u).find(s => s.trim()) ?? '个人待办')
      .trim().replace(/\s+/gu, ' ').slice(0, 64).replace(/[\uD800-\uDBFF]$/, '');
    const signal = AbortSignal.timeout(45_000);
    try {
      assertAuthorized();
      const { meetingId, sessionId } = await voice.open(signal, assertAuthorized);
      assertAuthorized();
      beforeSend();
      const result = await voice.post('meetings/finalize', {
        meetingId, sessionId, platform: 'private_voice', idempotencyKey, title: '个人待办确认',
        actionCandidates: [{ candidateId: randomUUID(), kind: 'owner_todo', title, action: text, quote: text,
          dueDate: dueDate ?? null }],
      }, signal, assertAuthorized);
      if (!validId(result.finalizationId) || (result.candidateCount != null && result.candidateCount !== 1))
        throw new BridgeError('VOICE_FINALIZATION_INVALID', 503);
      return result;
    } catch (error) {
      if (error instanceof BridgeError && error.status !== 500) throw error;
      throw new BridgeError('VOICE_REQUEST_FAILED', 503);
    }
  };
}

export function createAdapter(config, options = {}) {
  const mode = config.adapter ?? 'voice_bridge';
  if (!['voice_bridge', 'dry_run', 'feishu_user_dm'].includes(mode)) throw new BridgeError('INVALID_ADAPTER');
  if (mode === 'feishu_user_dm' && config.feishuUserDmEnabled !== true) throw new BridgeError('USER_DM_DISABLED');
  const query = mode === 'voice_bridge' ? voiceBridge(options).query : null;
  return async (text, signal = new AbortController().signal, { assertAuthorized = () => {} } = {}) => {
    const risk = classifyRisk(text);
    const deliver = mode !== 'dry_run';
    if (risk.requiresConfirmation) return { ...risk, deliver, reply: confirmationPrompt(text) };
    if (!deliver) return { ...risk, deliver, reply: '已在本地完成转写。' };
    if (!query) throw new BridgeError('USER_DM_NOT_IMPLEMENTED');
    const deadline = AbortSignal.timeout(210_000);
    try {
      const reply = await query(text, AbortSignal.any([signal, deadline]), assertAuthorized);
      return { ...risk, deliver, reply };
    } catch (error) {
      if (error instanceof BridgeError) throw error;
      throw new BridgeError(deadline.aborted ? 'VOICE_TIMEOUT' : 'VOICE_REQUEST_FAILED');
    }
  };
}
