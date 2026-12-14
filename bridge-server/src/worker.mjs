import { usableText } from './asr.mjs';
import { BridgeError, errorCode } from './config.mjs';
import { buildBeanCard, failureMessage, sanitizeTranscript, shorten } from './feishu-card.mjs';
import { cleanReply, patchWithRetry } from './feishu-delivery.mjs';
import { classifyRisk } from './risk-guard.mjs';

export function createWorker({ config, store, transcribe, adapter, deliver, secrets, currentBinding, maxAgeMs, log,
  settleMs, retryDelaysMs, recoverCardPatch, schedulePatchRecovery }) {
  let active;
  let running;
  let requested = false;
  let stopping = false;

  function bound(row) {
    if (!row || !['transcribing', 'dispatching'].includes(row.status)) return false;
    if (row.deliveryBinding === currentBinding) return true;
    store.finish(row, 'expired_manual_review', { errorCode: 'DELIVERY_BINDING_CHANGED' });
    return false;
  }

  function eligible(row) {
    if (!bound(row)) return false;
    if (store.now() - row.recordedAt <= maxAgeMs) return true;
    store.finish(row, 'expired_manual_review');
    return false;
  }

  function saveDisplayedReply(progress, reply) {
    const preview = shorten(reply);
    for (let attempt = 0; attempt < 3; attempt++) {
      try {
        store.updateCardReply(progress, reply, preview, true);
        return;
      } catch { /* Retry only the local transaction, never the acknowledged PATCH. */ }
    }
    // Keep the card quarantine independent of both the failed transaction and the command write.
    try { store.settleProgress(progress, 'unverified'); } catch { log('CARD_STATE_UNVERIFIED'); }
    try { store.finish(progress, 'failed', { errorCode: 'CARD_STATE_UNVERIFIED' }); }
    catch { log('CARD_STATE_UNVERIFIED'); }
  }

  async function queryAndPatch(row, text, message, canContinue, signal) {
    const messageId = await deliver.sendProgress(row, message, canContinue);
    if (!messageId || stopping) return;
    const progress = { ...row, messageId };
    active.progress = progress;
    const cardMatches = () => {
      const card = store.getCardRecord(row);
      if (card?.deliveryBinding === currentBinding && card.messageId === messageId &&
          card.kind === 'reply' && card.riskLevel === message.riskLevel &&
          card.fullReply === '' && card.patchPending) return true;
      store.finish(row, 'expired_manual_review', { errorCode: 'DELIVERY_BINDING_CHANGED' });
      return false;
    };

    const remaining = () => maxAgeMs - (store.now() - row.recordedAt);
    const canPatch = (ttl = remaining()) => {
      if (signal.aborted || !bound(store.get(row)) || !cardMatches()) return false;
      if (ttl >= 0) return true;
      store.transaction(() => {
        store.settleProgress(progress, 'expired', failureMessage('COMMAND_EXPIRED'));
        store.finish(row, 'expired_manual_review', { errorCode: 'COMMAND_EXPIRED' });
      });
      // Stop an existing retry sequence. Only the local expiry notice is eligible for repair.
      if (active.patchingFinal) schedulePatchRecovery();
      else active.cleanup = recoverCardPatch({ ...progress, kind: 'expired' });
      return false;
    };
    const ttl = remaining();
    if (!canPatch(ttl)) return;
    let reply, code;
    try {
      // The exact age boundary is inclusive. Only the query gets this deadline, never its cleanup PATCH.
      const querySignal = ttl < 2_147_483_647 ? AbortSignal.any([signal, AbortSignal.timeout(ttl + 1)]) : signal;
      const response = await adapter(text, querySignal);
      if (!response.deliver || response.requiresConfirmation) throw new BridgeError('OWNER_DM_NOT_ALLOWED');
      reply = cleanReply(response.reply, 'reply', secrets);
    } catch (error) {
      code = errorCode(error);
    }
    if (!canPatch()) return;

    let patched = false;
    try {
      const built = buildBeanCard({ ...message, deviceId: row.deviceId, commandId: row.commandId, reply, secrets,
        actionState: code ? { failed: true, failureReason: failureMessage(code) } : undefined });
      if (!built) throw new BridgeError('CARD_RENDER_FAILED');
      patched = await patchWithRetry(deliver, messageId, () => {
        if (!canPatch()) return false;
        active.patchingFinal = true;
        return built.json;
      }, { signal, settleMs, retryDelaysMs });
      if (!patched) return;
    } catch {
      if (!canPatch()) return;
      code ??= 'CARD_PATCH_FAILED';
    }
    // The age limit gates outgoing calls. An acknowledged PATCH still counts if the
    // deadline passed in flight, provided the command and card remain bound.
    if (!bound(store.get(row)) || !cardMatches()) return;
    if (!code) return saveDisplayedReply(progress, reply);

    // Empty fullReply is the durable "no result displayed" flag, including after a failure PATCH.
    store.transaction(() => {
      if (patched) store.clearCardPatch(row);
      else store.markCardPatchPending(row, failureMessage(code));
      store.finish(row, 'failed', { errorCode: code });
    });
    if (!patched) schedulePatchRecovery();
  }

  async function processOne(row, signal) {
    // Re-read after asynchronous work, including the owner chat lookup before reservation.
    const canContinue = () => !signal.aborted && eligible(store.get(row));
    try {
      if (!eligible(row)) return;
      const path = store.verifyAudio(row);
      const result = await transcribe({ path, audioSha256: row.audioSha256, durationMs: row.durationMs, signal });
      if (!canContinue()) return;
      store.verifyAudio(row);
      const text = usableText(result);
      if (!text) return store.finish(row, 'ignored_silence');
      const transcript = sanitizeTranscript(text, secrets);
      const transcriptPreview = shorten(transcript);
      if (row.mode === 'note') return store.finish(row, 'completed', { note: text, transcriptPreview });

      const risk = classifyRisk(text);
      const confirmation = risk.requiresConfirmation;
      const kind = confirmation ? 'confirmation' : 'reply';
      if (!store.dispatch(row, transcriptPreview, risk.riskLevel)) return;
      const message = { transcript, riskLevel: risk.riskLevel, recordedAt: row.recordedAt };
      if (config.adapter === 'voice_bridge' && !confirmation && deliver)
        return await queryAndPatch(row, text, message, canContinue, signal);
      const response = await adapter(text, signal);
      if (!canContinue()) return;
      const reply = cleanReply(response.reply, kind, secrets);
      if (response.deliver) {
        await deliver(row, { ...message, kind, reply }, canContinue);
        if (signal.aborted) return;
      }
      store.finish(row, confirmation ? 'needs_confirmation' : 'completed', { replyPreview: shorten(reply) });
    } catch (error) {
      if (signal.aborted) return;
      store.finish(row, 'failed', { errorCode: errorCode(error) });
      if (active.progress && store.getCardRecord(row)?.patchPending) schedulePatchRecovery();
    }
  }

  async function drain() {
    while (!stopping) {
      requested = false;
      const row = store.claim();
      if (!row) break;
      active = { row, controller: new AbortController(), patchingFinal: false };
      await processOne(row, active.controller.signal);
      if (active.cleanup) await active.cleanup;
      active = undefined;
    }
  }

  function wake() {
    if (stopping) return;
    requested = true;
    if (running) return;
    running = drain().catch(error => log(errorCode(error, 'QUEUE_FAILED')))
      .finally(() => {
        running = undefined;
        // Admission can complete between the last empty claim and this microtask.
        if (requested) wake();
      });
  }

  return {
    wake,
    cancel(key) {
      const job = active?.row.deviceId === key.deviceId && active.row.commandId === key.commandId ? active : null;
      if (job?.patchingFinal) throw new BridgeError('DELIVERY_IN_PROGRESS', 409);
      const status = store.cancel(key, job?.progress);
      if (status === 'dispatching') throw new BridgeError('DELIVERY_IN_PROGRESS', 409);
      if (status === 'cancelled' && job && !job.controller.signal.aborted) {
        job.controller.abort();
        if (job.progress) job.cleanup = recoverCardPatch({ ...job.progress, kind: 'cancelled' });
      }
      return status;
    },
    async idle() { while (running) await running; },
    async stop() {
      stopping = true;
      // Let an in-flight send settle. A pinned progress card can be repaired after shutdown.
      if (active && store.delivery(active.row) !== 'sending') active.controller.abort();
      await running;
    },
  };
}
