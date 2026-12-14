import { sha256 } from './auth.mjs';
import { eligibleActions, validWorkId } from './workbench-client.mjs';

const hidden = '〔已隐藏〕';
const privateText = /(?:同事原话|原话[:：]|群正文|群聊原文|私聊原文|卡片表单|表单值|审批表单|form[_-]?(?:value|data)|card_form|action_value|peer_quote|approval_tokens?)[\s\S]*/iu;
const localPath = /(?:file:(?:\/\/|%2f%2f)|(?:\/|%2f)(?:Users|Volumes|private|var|tmp|etc|home|opt|usr|root|Library|srv|data|mnt|Applications)(?:\/|%2f)|~\/|[a-z]:\\|\\\\)[^\s"'<>，。；！？|)\]]*(?:[ \t]+[^\s"'<>，。；！？|)\]]*\/[^\s"'<>，。；！？|)\]]*)*/giu;
const credential = /(?:[\w.-]{0,48}(?:secret|token|password|passwd|signature|api[_-]?key|cookie|authorization|sourceConversationId)|密钥|密码)["']?\s*(?:[:=：]\s*|\s+)["']?[^\s"',，。；]+/giu;
const identifier = /(?:ou_|oc_|om_|cli_|gh[pousr]_|github_pat_|sk-|glpat-|xox[baprs]-)[a-z0-9_-]*|(?:u|t)-[\w.-]{16,}|[a-f0-9]{64,}|(?:transportSecret|voiceBridgeSecret|deviceSecret|localDesktopToken)|(?:Drucker|Buffett|Linus|Clara|Orson|负责搭档)(?:\s*整理)?/giu;

export function redact(value, secrets = [], limit = Infinity) {
  if (typeof value !== 'string') return '';
  let text = value.replace(/[\p{Cf}\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f]/gu, '');
  for (const secret of secrets) if (secret) text = text.replaceAll(secret, hidden);
  text = text.replace(/<\/?at\b[^>]*>/giu, '').replace(privateText, hidden)
    .replace(/(?:bearer|basic)\s+["'\x60]?[^\s"',，。；]+/giu, hidden)
    .replace(/\b(?:set-)?cookie\s*[:=][^\r\n]*(?:\r?\n[ \t]+[^\r\n]*)*/giu, hidden)
    .replace(/[a-z][a-z0-9+.-]{0,31}:\/\/[^\s/@]+:[^\s/@]+@/giu, hidden)
    .replace(localPath, hidden).replace(/(?:^|[\s(（])\/(?:[\w.-]+\/)+[^\s，。；]*/gu, hidden)
    .replace(credential, hidden).replace(identifier, hidden).trim();
  return text.length <= limit ? text : Array.from(text).slice(0, limit).join('');
}

export const kinds = { cm: 'commitment', wk: 'work', esc: 'escalation', vi: 'voice_intent', ap: 'approval_summary' };
export const itemSources = { cm: 'commitments', wk: 'works', esc: 'escalations', vi: 'commands', ap: 'approvals' };
export const buckets = ['decision', 'active', 'waiting', 'parked', 'completed', 'ignored'];
export const origins = ['bean', 'app_text', 'feishu', 'agent', 'schedule', 'other'];
export const validRef = (ref, secrets) => typeof ref === 'string' &&
  /^(?:cm|wk|esc|vi|ap):[a-zA-Z0-9._-]{1,160}$/.test(ref) && redact(ref, secrets) === ref;
export const validCommandId = value => typeof value === 'string' && /^[0-9a-fA-F-]{16,64}$/.test(value) &&
  !/^[a-fA-F0-9]{64}$/.test(value);
const choice = (value, allowed, fallback = 'none') => allowed.includes(value) ? value : fallback;
const integer = value => Number.isSafeInteger(value) && value >= 0 ? value : null;
const list = value => Array.isArray(value) ? value : [];
export function iso(value) {
  const at = typeof value === 'string' ? Date.parse(value) : value;
  return Number.isFinite(at) && Math.abs(at) <= 8.64e15 ? new Date(at).toISOString() : null;
}

// Rebuild every nested object; no unrecognized projector/ledger property may cross the wire.
export function publicItem(raw, detail, links, secrets, canOperate = false, worksFresh = false) {
  if (!validRef(raw?.itemRef, secrets) || !buckets.includes(raw.bucket)) return null;
  const kind = kinds[raw.itemRef.split(':')[0]];
  if (kind !== raw.kind) return null;
  const updatedAt = iso(raw.updatedAt);
  if (!updatedAt) return null;
  const clean = (value, limit = 600) => redact(value, secrets, limit);
  const stages = raw.statusStages ?? {};
  const versions = raw.versions ?? {};
  const linkedCommandIds = links.map(c => c.commandId);
  const last = links[0];
  const deliveryFailedAfterAudio = last && ['failed', 'unknown', 'succeeded'].includes(last.deliveryState);
  const item = {
    itemRef: raw.itemRef, kind, bucket: raw.bucket,
    title: clean(raw.title, 64), summary: clean(raw.summary, 120),
    origin: last ? 'bean' : choice(raw.origin, origins, 'other'),
    nextActor: choice(raw.nextActor, ['owner', 'frank', 'colleague']),
    counterparty: clean(raw.counterparty, 64) || null, dueText: clean(raw.dueText, 64) || null,
    overdue: raw.overdue === true, needsAttention: raw.needsAttention === true,
    statusStages: {
      audioState: last ? (last.status === 'expired_manual_review' ? 'expired' : (last.status === 'failed' && !deliveryFailedAfterAudio) ? 'failed' : 'received') :
        choice(stages.audioState, ['recording', 'uploading', 'received', 'failed', 'expired']),
      workState: stages.workState === 'blocked' ? 'waiting_input' :
        choice(stages.workState, ['queued', 'running', 'ready', 'waiting_input', 'failed', 'cancelled']),
      deliveryState: choice(stages.deliveryState, ['sending', 'succeeded', 'unknown', 'failed', 'quiet'],
        last?.deliveryState ?? 'none'),
      closureState: choice(stages.closureState, ['tracking', 'waiting_peer', 'needs_decision', 'parked',
        'verified_complete', 'owner_closed', 'cancelled', 'ignored']),
    },
    progressStage: choice(raw.progressStage, [1, 2, 3, 4], 1), progressLabel: clean(raw.progressLabel, 48),
    versions: { businessVersion: integer(versions.businessVersion), trackingVersion: integer(versions.trackingVersion),
      contentVersion: integer(versions.contentVersion) },
    allowedActions: list(raw.allowedActions).includes('open_feishu') ? ['open_feishu'] : [],
    linkedCommandIds, authority: kind === 'approval_summary' ? 'approval_readonly' :
      kind === 'voice_intent' ? 'bridge' : 'frank',
    syncState: choice(raw.syncState, ['synced', 'pending_sync'], 'unknown'), updatedAt,
  };
  const esc = detail?.linkedEscalation;
  const peer = detail?.peerFollowup;
  const linkedWorkId = kind === 'commitment' && validWorkId(detail?.linkedWorkId) &&
    validRef('wk:' + detail.linkedWorkId, secrets) ? detail.linkedWorkId : null;
  const fields = {
    linkedWorkId, linkedWorkVersion: linkedWorkId ? integer(detail.linkedWorkVersion) : null,
    goal: clean(detail?.goal, 100000) || item.title,
    latestReply: clean(detail?.latestReply) || null,
    milestones: list(detail?.milestones).filter(m => m && typeof m === 'object').map((m, i) => ({
      id: clean(m.id, 64) || 'm' + (i + 1), at: iso(m.at), actor: clean(m.actor, 64), badge: clean(m.badge, 48),
      title: clean(m.title, 120), detail: clean(m.detail), state: choice(m.state, ['current', 'upcoming', 'skipped'], 'done'),
    })),
    linkedEscalation: esc ? {
      code: clean(esc.code, 64), reason: clean(esc.reason, 64), requesterName: clean(esc.requesterName, 64),
      questionSummary: clean(esc.questionSummary), suggestedReply: clean(esc.suggestedReply),
      createdAt: iso(esc.createdAt), contentVersion: integer(esc.contentVersion),
    } : null,
    peerFollowup: peer ? {
      status: clean(peer.status, 40), replyCount: integer(peer.replyCount), lastReplyAt: iso(peer.lastReplyAt),
      lastClassification: clean(peer.lastClassification, 40), lastReplySummary: clean(peer.lastReplySummary, 160),
    } : null,
  };
  if (canOperate && item.syncState === 'synced') {
    const allowed = eligibleActions(item, worksFresh ? fields : {}, stages.workState);
    for (const action of allowed) if (list(raw.allowedActions).includes(action)) item.allowedActions.push(action);
  }
  item.versions.viewRevision = sha256(JSON.stringify([item, fields, clean(versions.viewRevision, 64)])).slice(0, 16);
  return { item, ...fields };
}

export function publicApprovals(raw, secrets) {
  const pendingCount = integer(raw?.pendingCount);
  const todayAutoCount = integer(raw?.todayAutoCount);
  if (raw?.available !== true || pendingCount === null || todayAutoCount === null)
    return { available: false, pendingCount: null, todayAutoCount: null, items: [] };
  return { available: true, pendingCount, todayAutoCount, items: list(raw.items).slice(0, 5)
    .map(entry => ({ title: redact(typeof entry === 'string' ? entry : entry?.title, secrets, 64) }))
    .filter(entry => entry.title) };
}
