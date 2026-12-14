import { BridgeError } from './config.mjs';
import { itemSources, kinds, redact, validRef } from './redact.mjs';
import { validateAction } from './workbench-client.mjs';

const messages = {
  complete: '已标记为办结。', ignore: '已忽略这件事。', reopen: '已重新开启跟进。',
  park: '已暂缓跟进。', resume: '已恢复跟进。',
  resolve: '已标记请示为已处理。', cancel_escalation: '已取消请示。',
  supplement: '已提交补充内容，原先准备中的动作会取消。',
  cancel_work: '已停止工作。', retry_work: '已提交重试请求。',
};
const undo = { complete: 'reopen', ignore: 'reopen', park: 'resume', resume: 'park' };
const actionFields = ['action', 'idempotencyKey', 'expectedVersion', 'expectedTrackingVersion',
  'expectedContentVersion', 'text', 'note', 'reason', 'sourceCommandId'];

export async function itemAction({ ref, data, deviceId, store, secrets, workbench, readView, canOperate }) {
  if (ref.startsWith('ap:')) throw new BridgeError('APPROVAL_ACTION_FORBIDDEN', 403);
  if (!validRef(ref, secrets)) throw new BridgeError('ITEM_NOT_FOUND', 404);
  if (Object.keys(data).some(k => !actionFields.includes(k))) throw new BridgeError('INVALID_REQUEST', 400);
  validateAction(ref, data);
  const prefix = ref.split(':')[0];
  const { action, sourceCommandId } = data;
  const source = itemSources[prefix];

  async function latest() {
    const view = await readView(true);
    return view.sourceStatus[source] === 'fresh' ? view.details.get(ref)?.item ?? null : null;
  }

  return store.runAction({ deviceId, targetKind: kinds[prefix], targetRef: ref, action, data }, async beforeSend => {
    if (!canOperate()) throw new BridgeError('WORKBENCH_UNCONFIGURED', 503);
    if (sourceCommandId != null) store.ownedCommand(deviceId, sourceCommandId);
    const view = await readView();
    if (view.sourceStatus[source] !== 'fresh' ||
        (action === 'supplement' && view.sourceStatus.works !== 'fresh'))
      throw new BridgeError('PROJECTION_UNAVAILABLE', 503);
    const detail = view.details.get(ref);
    if (!detail) throw new BridgeError('ITEM_NOT_FOUND', 404);
    const payload = { ...data };
    for (const key of ['reason', 'note']) if (payload[key] != null) payload[key] = redact(payload[key], secrets);
    let receipt;
    try {
      receipt = await workbench.execute(detail, payload, beforeSend, view.workStates.get(ref));
    } catch (error) {
      if (error instanceof BridgeError && error.status === 409) error.item = await latest();
      throw error;
    }
    if (sourceCommandId != null)
      store.linkCommand({ deviceId, commandId: sourceCommandId, targetRef: ref, relation: 'supplement', verified: true });
    // The upstream response is private and may include raw work content. Only the new projection is public.
    // Save the accepted operation even if access was revoked during the call. The route
    // checks the current grant again before disclosing a receipt.
    const item = await latest().catch(error => {
      if (error.code === 'UNVERIFIED_DEVICE') return null;
      throw error;
    });
    const candidateUndo = undo[action] ?? null;
    let safeUndo = null;
    if (candidateUndo && item && item.allowedActions.includes(candidateUndo)) {
      if (action === 'complete') {
        if (receipt.version != null && item.bucket === 'completed' && item.versions.businessVersion === receipt.version)
          safeUndo = candidateUndo;
      } else if (action === 'ignore') {
        if (receipt.version != null && item.bucket === 'ignored' && item.versions.businessVersion === receipt.version)
          safeUndo = candidateUndo;
      } else if (action === 'park') {
        if (receipt.trackingVersion != null && item.bucket === 'parked' && item.versions.trackingVersion === receipt.trackingVersion)
          safeUndo = candidateUndo;
      } else if (action === 'resume') {
        if (receipt.trackingVersion != null && ['active', 'waiting', 'decision'].includes(item.bucket) &&
            item.versions.trackingVersion === receipt.trackingVersion)
          safeUndo = candidateUndo;
      }
    }
    return { ok: true, duplicate: receipt.duplicate, action, itemRef: ref, item,
      undoAction: safeUndo, message: messages[action] };
  });
}
