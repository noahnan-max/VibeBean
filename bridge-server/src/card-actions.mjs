import { createHmac, timingSafeEqual } from 'node:crypto';
import timers from 'node:timers/promises';
import { sha256 } from './auth.mjs';
import { BridgeError, errorCode, HASH } from './config.mjs';
import { buildBeanCard, failureMessage, isFeishuTaskLink, shorten,
  TODO_CREATED_NOTE, TODO_UNKNOWN_NOTE } from './feishu-card.mjs';
import { cleanReply, isMessageId, patchWithRetry } from './feishu-delivery.mjs';
import { classifyRisk } from './risk-guard.mjs';
import { CARD_WINDOW_MS } from './store.mjs';

export const CARD_ACTION_PATH = '/internal/card-action';
export const CARD_ACTION_LIMIT = 8192;
const REFRESH_FAILED = '本次刷新超时或繁忙，已保留上次结果，可稍后重试。';
const forbidden = ['origin', 'x-forwarded-for', 'x-real-ip', 'forwarded', 'via'];

function verifyRequest(headers, body, cardKey, now) {
  const ts = headers['x-bean-card-timestamp'];
  const signature = headers['x-bean-card-signature'];
  if (!/^\d{13}$/.test(ts) || Math.abs(now - Number(ts)) > 60_000 || !HASH.test(signature))
    throw new BridgeError('INVALID_CARD_SIGNATURE', 401);
  const expected = createHmac('sha256', cardKey)
    .update(`POST\n${CARD_ACTION_PATH}\n${ts}\n`).update(body).digest();
  if (!timingSafeEqual(expected, Buffer.from(signature, 'hex')))
    throw new BridgeError('INVALID_CARD_SIGNATURE', 401);
  try {
    return JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(body));
  } catch {
    throw new BridgeError('INVALID_CARD_ACTION', 400);
  }
}

function validateEvent(event, config, deviceAllowed) {
  if (typeof event?.eventId !== 'string' || !event.eventId.trim() || event.eventId.length > 128 ||
      !isMessageId(event.messageId) ||
      typeof event.commandId !== 'string' || !/^[0-9a-fA-F-]{16,64}$/.test(event.commandId) ||
      typeof event.deviceId !== 'string' || !['refresh', 'create_todo'].includes(event.action))
    throw new BridgeError('INVALID_CARD_ACTION', 400);
  if (event.tenantKey !== config.expectedTenantKey || event.actorId !== config.ownerActorId ||
      event.audienceId !== config.ownerAudienceId || !deviceAllowed(event.deviceId))
    throw new BridgeError('CARD_ACTION_FORBIDDEN', 403);
}

function ack(content, card) {
  const result = { ok: true, toast: { type: 'info', content } };
  if (card) result.card = { type: 'raw', data: card };
  return result;
}

export function createCardActions({ config, devices = new Map(config.devices.map(d => [d.deviceId, d.deviceSecret])),
  transportSecret, store, currentBinding, adapter, deliver, secrets,
  now = Date.now, log, settleMs, retryDelaysMs, schedulePatchRecovery }) {
  const cardKey = typeof transportSecret === 'string' && transportSecret.length >= 40
    ? createHmac('sha256', transportSecret).update('frank.bean_card.v1').digest('hex') : null;
  const active = new Map();
  const pending = new Set();
  const controller = new AbortController();
  const { signal } = controller;
  const deviceAllowed = deviceId => config.devices.some(d => d.deviceId === deviceId) ||
    !!store.deviceGrant?.(deviceId, devices)?.scopes.includes('dispatch_voice');

  function checkHeaders(headers, trailers = {}) {
    if (forbidden.some(name => Object.hasOwn(headers, name) || Object.hasOwn(trailers, name)))
      throw new BridgeError('BROWSER_OR_PROXY_FORBIDDEN', 403);
    if (config.adapter !== 'voice_bridge') throw new BridgeError('NOT_FOUND', 404);
    if (!cardKey || signal.aborted) throw new BridgeError('CARD_ACTION_UNAVAILABLE', 503);
  }

  function commandAllowsCard(key, kind) {
    const command = store.get(key);
    if (command && command.deliveryBinding !== currentBinding) return false;
    if (kind === 'cancelled') return command?.status === 'cancelled';
    if (kind === 'expired') return command?.status === 'expired_manual_review' && command.errorCode === 'COMMAND_EXPIRED';
    // The worker exclusively owns a progress card until the first query has settled.
    return kind === 'reply' && (!command || (['completed', 'failed'].includes(command.status) &&
      command.errorCode !== 'CARD_STATE_UNVERIFIED'));
  }

  function authorizedRecord(key, operation) {
    const record = store.getCardRecord(key);
    if (!record && operation === 'click' && store.hasExpiredReply(key, currentBinding)) return null;
    // Only internal recovery can patch a non-interactive notice. Ignore any kind supplied in a callback.
    const kind = operation === 'recovering' ? key.kind : 'reply';
    if (!record || record.messageId !== key.messageId || record.deliveryBinding !== currentBinding ||
        !deviceAllowed(key.deviceId) ||
        record.kind !== kind || !commandAllowsCard(key, kind) || !['R0', 'R1', 'R2'].includes(record.riskLevel) ||
        classifyRisk(record.transcript).requiresConfirmation)
      throw new BridgeError('CARD_ACTION_FORBIDDEN', 403);
    return record;
  }

  function render(record, { refreshing, creatingTodo }, statusNote) {
    const failed = record.kind === 'reply' && record.fullReply === '';
    let failureReason;
    if (failed) {
      if (statusNote && statusNote !== TODO_CREATED_NOTE && statusNote !== TODO_UNKNOWN_NOTE) {
        failureReason = statusNote;
        statusNote = undefined;
      } else failureReason = failureMessage(store.get(record)?.errorCode);
    }
    const built = buildBeanCard({ ...record, reply: record.fullReply, secrets,
      actionState: { failed, failureReason, refreshing, creatingTodo, todoState: record.todoState,
        taskUrl: record.taskUrl, statusNote } });
    if (!built) throw new BridgeError('CARD_RENDER_FAILED');
    return built;
  }

  async function refresh(record) {
    const response = await adapter(record.transcript, signal);
    signal.throwIfAborted();
    if (response.requiresConfirmation || !response.deliver) throw new BridgeError('CARD_REFRESH_DENIED');
    return cleanReply(response.reply, 'reply', secrets);
  }

  async function createTodo(record) {
    const task = await deliver.createTodo({
      summary: '录音豆｜' + record.transcript,
      description: record.fullReply || record.transcript,
      idempotencyKey: 'bean-todo-' + sha256(record.deviceId + ':' + record.commandId).slice(0, 32),
    }, signal, () => {
      const current = authorizedRecord(record);
      if (now() - current.createdAt > CARD_WINDOW_MS) throw new BridgeError('CARD_EXPIRED');
    });
    authorizedRecord(record);
    store.finishCardTodo(record, 'created', task);
  }

  async function patchCard(record, state, flag, newReply, statusNote) {
    return patchWithRetry(deliver, record.messageId, () => {
      const current = authorizedRecord(record, flag);
      if (!current.patchPending || now() - current.createdAt > CARD_WINDOW_MS) return false;
      const candidate = newReply === undefined ? current : { ...current, fullReply: newReply };
      return render(candidate, { ...state, [flag]: false },
        flag === 'recovering' ? current.pendingNote : statusNote).json;
    }, { signal, settleMs, retryDelaysMs });
  }

  function queuePatch(record, state, flag, newReply, statusNote) {
    state.patch = state.patch.then(async () => {
      try {
        if (!await patchCard(record, state, flag, newReply, statusNote)) return;
      } finally {
        state[flag] = false;
      }
      authorizedRecord(record, flag);
      // Another callback may have started while the PATCH was in flight.
      const settled = !state.refreshing && !state.creatingTodo;
      if (newReply !== undefined) {
        const preview = shorten(newReply);
        for (let attempt = 0; attempt < 3; attempt++) {
          try {
            store.updateCardReply(record, newReply, preview, settled);
            return;
          } catch { /* Retry only the local transaction, never the acknowledged PATCH. */ }
        }
        try { store.markCardUnverified(record); } catch {}
        log('CARD_STATE_UNVERIFIED');
        return;
      }
      if (settled) store.clearCardPatch(record);
    }).catch(() => {
      if (!signal.aborted) {
        log('CARD_PATCH_FAILED');
        schedulePatchRecovery();
      }
    });
    return state.patch;
  }

  async function run(record, state, flag) {
    await timers.setImmediate();
    let newReply, statusNote;
    try {
      signal.throwIfAborted();
      authorizedRecord(record);
      if (flag === 'refreshing') newReply = await refresh(record);
      else {
        // Use the version visible at click time, even if a concurrent refresh finishes now.
        await createTodo(record);
        statusNote = TODO_CREATED_NOTE;
      }
    } catch (error) {
      if (flag === 'refreshing') statusNote = record.fullReply ? REFRESH_FAILED : failureMessage(errorCode(error));
      else if (errorCode(error) === 'CARD_EXPIRED') {
        // The owner lookup crossed the deadline before the task request was issued.
        state.creatingTodo = false;
        return store.releaseCardTodo(record);
      } else {
        store.finishCardTodo(record, 'unknown');
        statusNote = TODO_UNKNOWN_NOTE;
      }
    }
    return queuePatch(record, state, flag, newReply, statusNote);
  }

  function stateFor(record) {
    const id = record.deviceId + ':' + record.commandId;
    return active.get(id) ?? { id, refreshing: false, creatingTodo: false, patch: Promise.resolve() };
  }

  function schedule(record, state, flag) {
    state[flag] = true;
    active.set(state.id, state);
    const work = flag === 'recovering' ? queuePatch(record, state, flag) : run(record, state, flag);
    const task = work.catch(() => {
      state[flag] = false;
      if (!signal.aborted) {
        log('CARD_ACTION_FAILED');
        schedulePatchRecovery();
      }
    }).finally(() => {
      if (!state.refreshing && !state.creatingTodo) active.delete(state.id);
      pending.delete(task);
    });
    pending.add(task);
    return task;
  }

  function recoverCardPatch(record) {
    if (config.adapter !== 'voice_bridge' || !cardKey || signal.aborted) return;
    const state = stateFor(record);
    if (active.has(state.id) || !isMessageId(record.messageId) ||
        !commandAllowsCard(record, record.kind) || !deviceAllowed(record.deviceId)) return;
    return schedule(record, state, 'recovering');
  }

  async function recoverPendingPatches() {
    if (config.adapter !== 'voice_bridge' || !cardKey || signal.aborted) return;
    // Process one saved message at a time. Never replay the query or task creation.
    for (const record of store.pendingCardPatches(currentBinding)) {
      if (signal.aborted) break;
      const task = recoverCardPatch(record);
      if (task) await task;
    }
  }

  function handle(headers, body, trailers) {
    checkHeaders(headers, trailers);
    if (body.length > CARD_ACTION_LIMIT) throw new BridgeError('REQUEST_TOO_LARGE', 413);
    const event = verifyRequest(headers, body, cardKey, now());
    validateEvent(event, config, deviceAllowed);
    const record = authorizedRecord(event, 'click');
    if (!record || now() - record.createdAt > CARD_WINDOW_MS) return ack('这张卡片已超过飞书 14 天可更新期限。');

    const state = stateFor(record);
    const isRefresh = event.action === 'refresh';
    const claimed = store.claimCardEvent(event.eventId);
    if (!isRefresh && record.todoState === 'unknown' && !isFeishuTaskLink(record.taskUrl))
      return ack(TODO_UNKNOWN_NOTE, render(record, state).card);
    if (!claimed) return ack('已收到本次点击，无需重复操作。');
    if (!isRefresh && isFeishuTaskLink(record.taskUrl))
      return ack('已为你创建过飞书待办，点「查看待办」可直接打开。', render(record, state).card);
    const flag = isRefresh ? 'refreshing' : 'creatingTodo';
    if (state[flag]) return ack(isRefresh ? '正在刷新最新数据，请稍候…' : '正在创建飞书待办，请稍候…');

    const { card } = render(record, { ...state, [flag]: true });
    if (isRefresh) store.markCardPatchPending(record,
      record.fullReply ? REFRESH_FAILED : failureMessage('QUERY_INTERRUPTED'));
    else if (!store.reserveCardTodo(record)) return ack('正在创建飞书待办，请稍候…');
    schedule(record, state, flag);
    return ack(isRefresh ? '正在重新查询最新数据，完成后自动更新卡片…' : '正在创建飞书待办…', card);
  }

  async function idle() {
    while (pending.size) await Promise.allSettled(pending);
  }

  return {
    checkHeaders, handle, idle, recoverCardPatch, recoverPendingPatches,
    activeKeys: () => [...active.keys()],
    close() {
      controller.abort();
      return idle();
    },
  };
}
