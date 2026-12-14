import { spawn } from 'node:child_process';
import timers from 'node:timers/promises';
import { sha256 } from './auth.mjs';
import { BridgeError, childEnv, validateOwnerDM } from './config.mjs';
import { buildBeanCard, cleanMarkdownArtifacts, failureMessage, hasTaskReceipt,
  sanitize, sanitizeTranscript, shorten } from './feishu-card.mjs';
import { deliveryBinding } from './store.mjs';

export { buildBeanCard, cleanMarkdownArtifacts, sanitize, sanitizeTranscript, shorten };

const TODO_SUFFIX = '…（内容较长，完整回复见飞书原卡片）';

export function isMessageId(value) {
  return typeof value === 'string' && /^om_[A-Za-z0-9_-]{3,200}$/.test(value);
}

// The CLI may be a wrapper. Its 'close' event alone does not cover a child with separate stdio.
async function terminate(child, detached) {
  if (!child.pid) return;
  if (!detached) { child.kill('SIGKILL'); return; }
  const group = -child.pid;
  try {
    process.kill(group, 'SIGTERM');
    for (let i = 0; i < 25; i++) {
      await timers.setTimeout(10);
      process.kill(group, 0);
    }
    process.kill(group, 'SIGKILL');
    for (;;) {
      await timers.setTimeout(10);
      process.kill(group, 0);
    }
  } catch (error) {
    if (error.code !== 'ESRCH') throw error;
  }
}

export async function runLark(file, args, { signal, timeout = 30_000 } = {}) {
  signal?.throwIfAborted();
  const detached = process.platform !== 'win32';
  const child = spawn(file, args, { env: childEnv(), detached, stdio: ['ignore', 'pipe', 'pipe'] });
  let stopping, failure;
  const abort = () => {
    stopping ??= terminate(child, detached).catch(error => { failure = error; });
  };
  const collect = stream => {
    const chunks = [];
    let size = 0;
    stream.on('error', error => { failure = error; abort(); });
    stream.on('data', bytes => {
      size += bytes.length;
      if (size > 512_000) abort();
      else chunks.push(bytes);
    });
    return () => Buffer.concat(chunks).toString('utf8');
  };
  const stdout = collect(child.stdout), stderr = collect(child.stderr);
  const timer = setTimeout(abort, timeout);
  signal?.addEventListener('abort', abort, { once: true });
  try {
    child.on('error', error => { failure = error; });
    const [code, exitSignal] = await new Promise(resolve =>
      child.once('close', (code, exitSignal) => resolve([code, exitSignal])));
    if (detached && child.pid && !stopping) {
      try {
        process.kill(-child.pid, 0);
        // A grandchild in the same process group outlived the wrapper with detached stdio.
        abort();
      } catch (error) {
        if (error.code !== 'ESRCH') throw error;
      }
    }
    await stopping;
    signal?.throwIfAborted();
    if (failure) throw failure;
    if (stopping || code !== 0) throw Object.assign(new Error('LARK_CLI_FAILED'), {
      code, signal: exitSignal, killed: !!stopping, stdout: stdout(), stderr: stderr(),
    });
    return JSON.parse(stdout());
  } finally {
    clearTimeout(timer);
    signal?.removeEventListener('abort', abort);
  }
}

export function cleanReply(text, kind, secrets) {
  const reply = kind === 'confirmation'
    ? sanitizeTranscript(text, secrets)
    : cleanMarkdownArtifacts(sanitize(text, secrets));
  if (!reply) throw new BridgeError('EMPTY_REPLY');
  return reply;
}

// Recheck the pinned destination and current state after every delay. Only retry the PATCH.
export async function patchWithRetry(deliver, messageId, prepare, {
  signal, settleMs = 350, retryDelaysMs = [400, 1500, 4000],
}) {
  const delays = [settleMs, ...retryDelaysMs];
  for (const [attempt, delay] of delays.entries()) {
    if (delay > 0) await timers.setTimeout(delay, undefined, { signal });
    signal.throwIfAborted();
    const json = prepare();
    if (!json) return false;
    try {
      await deliver.patchCard(messageId, json, signal);
      return true;
    } catch (error) {
      if (signal.aborted || attempt === delays.length - 1) throw error;
    }
  }
}

export function createDelivery(config, store, run = runLark, secrets = []) {
  validateOwnerDM(config);
  const { profile, ownerAudienceId, ownerActorId, expectedTenantKey } = config;
  const binding = deliveryBinding(config);

  async function verifyOwnerDM(signal) {
    let result;
    try {
      result = await run('lark-cli', ['--profile', profile, 'api', 'GET', '/open-apis/im/v1/chats/' + ownerAudienceId,
        '--as', 'bot', '--format', 'json'], { signal });
    } catch {
      throw new BridgeError('OWNER_DM_UNVERIFIED');
    }
    const chat = result?.data;
    if (result?.ok !== true || result.identity !== 'bot' || chat?.chat_mode !== 'p2p' || chat.external !== false ||
        chat.owner_id !== ownerActorId || (chat.owner_id_type && chat.owner_id_type !== 'open_id') ||
        chat.tenant_key !== expectedTenantKey || (chat.chat_id && chat.chat_id !== ownerAudienceId) ||
        (chat.chat_status && chat.chat_status !== 'normal'))
      throw new BridgeError('OWNER_DM_UNVERIFIED');
  }

  async function patchCard(messageId, cardJson, signal) {
    signal?.throwIfAborted();
    const result = await run('lark-cli', ['--profile', profile, 'im', 'messages', 'patch', '--as', 'bot',
      '--message-id', messageId, '--data', JSON.stringify({ content: cardJson }), '--format', 'json'], { signal });
    if (result?.ok !== true || result.identity !== 'bot') throw new BridgeError('CARD_PATCH_FAILED');
  }

  async function createTodo({ summary, description, idempotencyKey }, signal, beforeCreate) {
    const title = shorten(sanitizeTranscript(summary, secrets), 120);
    const chars = Array.from(sanitize(description, secrets));
    const detail = chars.length > 3000
      ? chars.slice(0, 3000 - Array.from(TODO_SUFFIX).length).join('') + TODO_SUFFIX
      : chars.join('');
    if (!title || !detail) throw new BridgeError('EMPTY_TODO');
    signal?.throwIfAborted();
    await verifyOwnerDM(signal);
    signal?.throwIfAborted();
    beforeCreate?.();
    const result = await run('lark-cli', ['--profile', profile, 'task', '+create', '--as', 'user',
      '--summary', title, '--description', detail, '--assignee', ownerActorId,
      '--idempotency-key', idempotencyKey, '--format', 'json'], { signal });
    const data = result?.data;
    const task = { taskGuid: data?.guid, taskUrl: data?.url ?? data?.task_url ?? data?.taskUrl };
    if (result?.ok !== true || !hasTaskReceipt(task)) throw new BridgeError('INVALID_TODO_RECEIPT');
    return task;
  }

  async function sendProgress(key, { transcript, riskLevel, recordedAt }, canSend = () => true) {
    if (key.mode === 'note' || config.adapter !== 'voice_bridge' || !['R0', 'R1', 'R2'].includes(riskLevel))
      throw new BridgeError('PROGRESS_NOT_ALLOWED');
    const record = { deviceId: key.deviceId, commandId: key.commandId, deliveryBinding: binding, kind: 'reply',
      riskLevel, recordedAt, transcript: sanitizeTranscript(transcript, secrets), fullReply: '',
      patchPending: 1, pendingNote: failureMessage('QUERY_INTERRUPTED') };
    const built = buildBeanCard({ ...record, kind: 'progress', secrets });
    if (!built) throw new BridgeError('CARD_RENDER_FAILED');
    return send(key, { msgType: 'interactive', content: built.json, previewText: '', record }, canSend);
  }

  async function deliver(key, message, canSend = () => true) {
    let msgType = 'text';
    let content;
    let previewText;
    let record;
    if (message && typeof message === 'object') {
      const { deviceId, commandId } = key;
      const { kind = 'reply', riskLevel = 'R1', recordedAt = key.recordedAt ?? store.now() } = message;
      const safeTranscript = sanitizeTranscript(message.transcript, secrets);
      const safeReply = cleanReply(message.reply, kind, secrets);
      record = { deviceId, commandId, deliveryBinding: binding, kind, riskLevel, recordedAt,
        transcript: safeTranscript, fullReply: safeReply };
      const built = buildBeanCard({ ...record, reply: safeReply, secrets });
      const fallbackRaw = message.kind === 'confirmation'
        ? safeReply
        : `【录音豆】${safeTranscript}\n\n${safeReply}`;
      previewText = shorten(fallbackRaw, 4000);
      if (!previewText) throw new BridgeError('EMPTY_REPLY');
      if (built) {
        msgType = 'interactive';
        content = built.json;
      } else {
        content = JSON.stringify({ text: previewText });
      }
    } else {
      // The worker has already removed role names from the assistant portion only.
      previewText = shorten(sanitizeTranscript(message, secrets), 4000);
      if (!previewText) throw new BridgeError('EMPTY_REPLY');
      content = JSON.stringify({ text: previewText });
    }
    await send(key, { msgType, content, previewText, record }, canSend);
  }

  async function sendToOwner(id, msgType, content, signal) {
    const args = ['--profile', profile, 'im', '+messages-send', '--as', 'bot', '--chat-id', ownerAudienceId,
      '--idempotency-key', id, '--msg-type', msgType, '--content', content, '--format', 'json'];
    const result = await run('lark-cli', args, { signal });
    if (result?.ok !== true || result.identity !== 'bot' || !isMessageId(result.data?.message_id) ||
        result.data.chat_id !== ownerAudienceId)
      throw new BridgeError('DELIVERY_UNKNOWN');
    return result.data.message_id;
  }

  async function sendMinutesCard(recordingId, json, signal, reserve) {
    await verifyOwnerDM(signal);
    signal.throwIfAborted();
    if (!reserve()) return;
    return sendToOwner('bean-min-' + sha256(recordingId).slice(0, 36), 'interactive', json, signal);
  }

  async function send(key, { msgType, content, previewText, record }, canSend) {
    const state = store.delivery(key);
    if (state === 'sent') return;
    if (state) throw new BridgeError('DELIVERY_UNKNOWN');
    await verifyOwnerDM();
    if (!canSend()) return;
    const id = 'bean-' + sha256(JSON.stringify([key.deviceId, key.commandId])).slice(0, 40);
    if (!store.reserveDelivery(key, id, shorten(previewText))) return;
    let messageId;
    try {
      messageId = await sendToOwner(id, msgType, content);
      store.transaction(() => {
        store.recordDelivery(key, 'sent');
        if (record?.kind === 'reply') store.saveCardRecord({ ...record, messageId });
      });
      return messageId;
    } catch {
      store.recordDelivery(key, 'unknown');
      if (messageId && record?.patchPending) {
        // Only a verified progress receipt can be repaired without a durable card record.
        try {
          const built = buildBeanCard({ ...record, kind: 'unsaved', secrets });
          if (built) await patchCard(messageId, built.json);
        } catch { /* Preserve the uncertain delivery outcome. */ }
      }
      throw new BridgeError('DELIVERY_UNKNOWN');
    }
  }

  // Keep the callable sender used by the queue and share its pinned profile with callbacks.
  return Object.assign(deliver, { sendProgress, patchCard, createTodo, verifyOwnerDM, sendMinutesCard });
}
