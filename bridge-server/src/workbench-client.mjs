import { createHmac, randomBytes } from 'node:crypto';
import { BridgeError, HASH, readPrivateFile } from './config.mjs';

const base = 'http://127.0.0.1:3094/workbench/api';
const settlement = ['complete', 'ignore', 'reopen'];
const tracking = ['park', 'resume'];
const escalation = ['resolve', 'cancel_escalation'];
const controls = ['supplement', 'cancel_work', 'retry_work'];
export const validWorkId = id => typeof id === 'string' && /^[A-Za-z0-9_-]{1,100}$/.test(id);

function proxyConfig(path) {
  if (path) {
    try {
      const { key, origin, subjectHash } = JSON.parse(readPrivateFile(path, 8192).toString('utf8'));
      if (typeof key === 'string' && /^[A-Za-z0-9_-]{43}$/.test(key) &&
          typeof subjectHash === 'string' && HASH.test(subjectHash) &&
          typeof origin === 'string' && /^https?:\/\//.test(origin) && new URL(origin).origin === origin)
        return { key, origin, subjectHash };
    } catch { /* File paths and JSON diagnostics are private. */ }
  }
  throw new BridgeError('WORKBENCH_UNCONFIGURED', 503);
}

// Intersect the projector's claims with 3094's state machine BEFORE mapping blocked to waiting_input.
export function eligibleActions(item, linked, workState) {
  const { businessVersion, trackingVersion, contentVersion } = item.versions;
  const actions = [];
  if (item.kind === 'escalation') return contentVersion > 0 ? escalation : [];
  if (item.kind === 'commitment') {
    if (['completed', 'ignored'].includes(item.bucket)) return businessVersion > 0 ? ['reopen'] : [];
    if (businessVersion > 0) actions.push('complete', 'ignore');
    if (trackingVersion != null) actions.push(item.bucket === 'parked' ? 'resume' : 'park');
    if (!validWorkId(linked.linkedWorkId) || !(linked.linkedWorkVersion > 0)) return actions;
  } else if (item.kind !== 'work' || !validWorkId(item.itemRef.slice(3)) || !(businessVersion > 0)) return [];
  if (['ready', 'failed', 'blocked', 'waiting_input', 'cancelled'].includes(workState)) actions.push('supplement');
  if (item.kind === 'work') {
    if (['queued', 'running'].includes(workState)) actions.push('cancel_work');
    if (['failed', 'blocked'].includes(workState) && item.statusStages.deliveryState !== 'unknown')
      actions.push('retry_work');
  }
  return actions;
}

export function validateAction(ref, data) {
  const { action, note, reason, text, sourceCommandId } = data;
  if (ref.startsWith('ap:')) throw new BridgeError('APPROVAL_ACTION_FORBIDDEN', 403);
  const valid = ref.startsWith('cm:') ? settlement.includes(action) || tracking.includes(action) || action === 'supplement'
    : ref.startsWith('wk:') ? controls.includes(action) : ref.startsWith('esc:') && escalation.includes(action);
  if (!valid) throw new BridgeError('INVALID_ACTION', 400);
  const field = tracking.includes(action) ? 'expectedTrackingVersion'
    : escalation.includes(action) ? 'expectedContentVersion' : 'expectedVersion';
  if (!Number.isSafeInteger(data[field]) || data[field] < (field === 'expectedTrackingVersion' ? 0 : 1))
    throw new BridgeError('INVALID_VERSION', 400);
  const validText = (value, limit) => typeof value === 'string' && value.isWellFormed() && Array.from(value).length <= limit;
  if ((note != null && !validText(note, 400)) || (reason != null && !validText(reason, 200)) ||
      (action === 'supplement' ? !validText(text, 2000) || !text.trim() : text != null || sourceCommandId != null))
    throw new BridgeError('INVALID_REQUEST', 400);
}

function requestFor(detail, data, workState) {
  const { item, linkedWorkId, linkedWorkVersion } = detail;
  const { action, expectedVersion, expectedTrackingVersion, expectedContentVersion, idempotencyKey } = data;
  const id = item.itemRef.split(':')[1];
  const linked = item.kind === 'commitment' && action === 'supplement';
  const versions = item.versions;
  if (action === 'retry_work' && item.statusStages.deliveryState === 'unknown')
    throw new BridgeError('DELIVERY_UNKNOWN_RETRY_BLOCKED', 409);
  const current = tracking.includes(action) ? versions.trackingVersion
    : escalation.includes(action) ? versions.contentVersion : linked ? linkedWorkVersion : versions.businessVersion;
  const expected = tracking.includes(action) ? expectedTrackingVersion
    : escalation.includes(action) ? expectedContentVersion : expectedVersion;
  if (current !== expected) throw new BridgeError('VERSION_CONFLICT', 409);
  if (!item.allowedActions.includes(action) || !eligibleActions(item, detail, workState).includes(action))
    throw new BridgeError('ACTION_NOT_ALLOWED', 409);

  if (controls.includes(action)) {
    const workId = linked ? linkedWorkId : id;
    if (!validWorkId(workId)) throw new BridgeError('ACTION_NOT_ALLOWED', 409);
    const op = { supplement: 'supplement', cancel_work: 'cancel', retry_work: 'resume' }[action];
    const payload = { expectedVersion };
    if (op !== 'cancel') payload.idempotencyKey = idempotencyKey;
    if (op === 'supplement') payload.text = data.text;
    return ['/works/' + workId + '/' + op, payload];
  }

  const path = '/closure/commands';
  if (tracking.includes(action)) {
    const payload = { operation: action, commitmentRef: id, expectedTrackingVersion, idempotencyKey };
    if (action === 'park' && data.reason != null) payload.reason = data.reason;
    return [path, payload];
  }
  const note = data.note ?? '';
  if (escalation.includes(action)) return [path, { operation: 'resolve_escalation', code: id,
    action: action === 'resolve' ? 'resolve' : 'cancel', expectedVersion: expectedContentVersion, note, idempotencyKey }];
  return [path, { operation: 'settle_commitment', commitmentRef: id, action, expectedVersion, note, idempotencyKey }];
}

export function createWorkbenchClient({ workbenchProxyPath }, { fetchImpl = fetch, now = Date.now } = {}) {
  function enabled() {
    try { proxyConfig(workbenchProxyPath); return true; }
    catch { return false; }
  }

  async function execute(detail, data, beforeSend = () => {}, workState = detail.item.statusStages.workState) {
    const { key, origin, subjectHash } = proxyConfig(workbenchProxyPath);
    validateAction(detail.item.itemRef, data);
    const [route, payload] = requestFor(detail, data, workState);
    const url = new URL(base + route);
    const body = JSON.stringify(payload);
    const timestamp = String(now()), nonce = randomBytes(16).toString('hex');
    const prefix = ['POST', url.pathname, timestamp, nonce, origin, subjectHash, '1'].join('\n') + '\n';
    const signature = createHmac('sha256', Buffer.from(key, 'base64url')).update(prefix).update(body).digest('hex');
    let response, result;
    beforeSend();
    try {
      response = await fetchImpl(url.href, { method: 'POST', redirect: 'error', signal: AbortSignal.timeout(5000),
        headers: { 'content-type': 'application/json', 'x-frank-proxy-timestamp': timestamp,
          'x-frank-proxy-nonce': nonce, 'x-frank-proxy-origin': origin, 'x-frank-proxy-subject': subjectHash,
          'x-frank-proxy-csrf': '1', 'x-frank-proxy-signature': signature }, body });
      result = await response.json().catch(() => null);
    } catch { throw new BridgeError('WORKBENCH_UNREACHABLE', 503); }
    if (response.status === 409) {
      const code = result?.error?.code ?? result?.error;
      if (code === 'WORKBENCH_DELIVERY_OUTCOME_UNKNOWN')
        throw new BridgeError('DELIVERY_UNKNOWN_RETRY_BLOCKED', 409);
      if (['CLOSURE_IDEMPOTENCY_CONFLICT', 'WORKBENCH_IDEMPOTENCY_CONFLICT'].includes(code))
        throw new BridgeError('IDEMPOTENCY_CONFLICT', 409);
      throw new BridgeError('VERSION_CONFLICT', 409);
    }
    if (response.status === 403) throw new BridgeError('WORKBENCH_FORBIDDEN', 403);
    if (response.status === 404) throw new BridgeError('ITEM_NOT_FOUND', 404);
    if (response.status === 400) throw new BridgeError('INVALID_REQUEST', 400);
    if (response.status !== 200 || !result || result.error || result.ok === false ||
        !(result.ok === true || result.work || result.result)) throw new BridgeError('WORKBENCH_UNREACHABLE', 503);
    const bodyOut = result.result ?? result.work ?? result;
    const version = Number.isSafeInteger(bodyOut?.version) ? bodyOut.version : null;
    const trackingVersion = Number.isSafeInteger(bodyOut?.trackingVersion) ? bodyOut.trackingVersion : null;
    const status = typeof bodyOut?.status === 'string' ? bodyOut.status : null;
    const followState = typeof bodyOut?.followState === 'string' ? bodyOut.followState : null;
    return { duplicate: result.duplicate === true, version, trackingVersion, status, followState };
  }
  return { enabled, execute };
}
