import { timingSafeEqual } from 'node:crypto';
import { itemAction } from './action-service.mjs';
import { authenticateV2, sha256 } from './auth.mjs';
import { BridgeError } from './config.mjs';
import { dispatch, prepareDispatch } from './dispatch.mjs';
import { createProjector, sources } from './projector.mjs';
import { buckets, iso, itemSources, origins, publicApprovals, publicItem, redact, validCommandId } from './redact.mjs';
import { needsCheck } from './store.mjs';

const service = 'frank-bean-bridge';
const top = 5;
const businessDay = at => Math.floor((at + 8 * 3600_000) / 86_400_000);
const readable = state => state === 'fresh' || state === 'stale';
const bad = () => { throw new BridgeError('INVALID_REQUEST', 400); };
function decoded(path) {
  try { return decodeURIComponent(path); } catch { bad(); }
}

function jsonBody(headers, body) {
  if (!body.length) return {};
  if (headers['content-type'] && !/^application\/json(?:\s*;.*)?$/i.test(headers['content-type']))
    throw new BridgeError('JSON_REQUIRED', 415);
  let data;
  try { data = JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(body)); }
  catch { throw new BridgeError('INVALID_JSON', 400); }
  if (!data || typeof data !== 'object' || Array.isArray(data)) bad();
  return data;
}

function pageOptions(data, commands) {
  const { query = '', limit = 50, offset = 0 } = data;
  if (typeof query !== 'string' || !Number.isSafeInteger(offset) || offset < 0 ||
      !Number.isSafeInteger(limit) || limit < 1 || limit > 500) bad();
  const page = { query: query.trim(), limit, offset };
  if (commands) {
    const { mode = 'all', filter = 'all' } = data;
    if (!['all', 'command', 'note'].includes(mode) || !['all', 'needs_check', 'active', 'completed'].includes(filter)) bad();
    return { ...page, mode, filter };
  }
  const { bucket = 'all', origin = 'all' } = data;
  if (!['all', ...buckets].includes(bucket) || !['all', ...origins].includes(origin)) bad();
  return { ...page, bucket, origin };
}

function syncOptions({ cursor, limit = 100, collections = ['items', 'commands'] }) {
  if (!Array.isArray(collections) || !collections.length || collections.some(c => !['items', 'commands'].includes(c)) ||
      !Number.isSafeInteger(limit) || limit < 1 || limit > 500) bad();
  return { cursor, limit, collections };
}

function desktop(req, body, config, store, secrets, now) {
  const { method, headers } = req;
  const path = req.url.split('?', 1)[0];
  if (req.socket.remoteAddress !== '127.0.0.1' || Object.keys(headers).some(key =>
    /^(?:forwarded$|x-forwarded-|x-real-ip$|via$|cf-connecting-ip$)/.test(key)))
    throw new BridgeError('LOCAL_ONLY', 403);
  const token = headers['x-bean-local-token'];
  if (!config.localDesktopToken || typeof token !== 'string' ||
      !timingSafeEqual(Buffer.from(sha256(token)), Buffer.from(sha256(config.localDesktopToken))))
    throw new BridgeError('LOCAL_TOKEN_REQUIRED', 401);
  if (path === '/local/desktop/pairing-ticket' && method === 'POST') {
    jsonBody(headers, body);
    return store.issuePairingTicket();
  }
  if (path === '/local/desktop/bean-feed' && method === 'GET') {
    const { commands, links } = store.commandHistory(null, secrets);
    return { ok: true, service, adapter: config.adapter,
      todayCount: commands.filter(c => businessDay(Date.parse(c.recordedAt)) === businessDay(now)).length,
      needsCheckCount: commands.filter(needsCheck).length, recentCommands: commands.slice(0, top), commandLinks: links };
  }
  throw new BridgeError('NOT_FOUND', 404);
}

function viewFrom(raw, history, secrets, now, canOperate) {
  const { commands = [], deliveryStates } = history ?? {};
  const sourceStatus = { ...raw.sourceStatus, commands: history ? 'fresh' : 'unavailable' };
  const approvalSummary = publicApprovals(raw.approvalSummary, secrets);
  if (!approvalSummary.available && readable(sourceStatus.approvals)) sourceStatus.approvals = 'unavailable';
  const byRef = new Map();
  for (const command of commands) {
    for (const ref of command.linkedItemRefs) {
      if (!byRef.has(ref)) byRef.set(ref, []);
      byRef.get(ref).push({ ...command, deliveryState: deliveryStates.get(command.commandId) });
    }
  }
  const details = new Map();
  const workStates = new Map();
  for (const row of raw.items) {
    const ref = row?.itemRef;
    const prefix = typeof ref === 'string' && ref.split(':')[0];
    if (!Object.hasOwn(itemSources, prefix)) {
      // Unknown rows make the projection incomplete. Do not infer an empty collection or deletions.
      for (const source of ['commitments', 'works', 'escalations']) sourceStatus[source] = 'unavailable';
      continue;
    }
    const source = itemSources[prefix];
    if (!readable(sourceStatus[source])) continue;
    const detail = publicItem(row, raw.details[ref] ?? row, byRef.get(ref) ?? [], secrets,
      canOperate && sourceStatus[source] === 'fresh', sourceStatus.works === 'fresh');
    if (!detail || details.has(ref)) {
      sourceStatus[source] = 'unavailable';
      continue;
    }
    details.set(ref, detail);
    workStates.set(ref, row.statusStages?.workState);
  }
  const items = [...details.values()].map(d => d.item).filter(item => readable(sourceStatus[itemSources[item.itemRef.split(':')[0]]]));
  items.sort((a, b) => Number(b.needsAttention) - Number(a.needsAttention) ||
    (b.updatedAt ?? '').localeCompare(a.updatedAt ?? '') || a.itemRef.localeCompare(b.itemRef));
  const warnings = [...sources, 'commands'].filter(k => sourceStatus[k] !== 'fresh')
    .map(k => (k + '_' + sourceStatus[k]).toUpperCase());
  const complete = readable(sourceStatus.commitments) && readable(sourceStatus.works);
  return { items, details, workStates, commands, sourceStatus, checkedAt: iso(now), warnings, complete, approvalSummary };
}

function home(view, cursor) {
  const { items, commands, checkedAt, sourceStatus, approvalSummary, warnings, complete } = view;
  const counts = {};
  for (const bucket of ['decision', 'active', 'waiting', 'parked', 'completed']) {
    const known = complete && (bucket !== 'decision' || readable(sourceStatus.escalations));
    counts[bucket] = known ? items.filter(item => item.bucket === bucket).length : null;
  }
  counts.needsCheckCommands = readable(sourceStatus.commands) ? commands.filter(needsCheck).length : null;
  return { ok: true, checkedAt, cursor, counts, recentCommands: commands.slice(0, top),
    decisionItems: items.filter(i => i.bucket === 'decision').slice(0, top),
    activeItems: items.filter(i => i.bucket === 'active').slice(0, top), approvalSummary, sourceStatus, warnings };
}

function searchItems(view, { query, bucket, origin, offset, limit }) {
  const { items, details, checkedAt, sourceStatus, complete } = view;
  const needle = query.toLowerCase();
  const hits = items.filter(i => (bucket === 'all' || bucket === i.bucket) && (origin === 'all' || origin === i.origin) &&
    (!needle || [i.title, i.summary, i.counterparty, details.get(i.itemRef).goal, details.get(i.itemRef).latestReply]
      .some(value => value?.toLowerCase().includes(needle))));
  const known = complete && (!['all', 'decision'].includes(bucket) || readable(sourceStatus.escalations));
  return { ok: true, items: hits.slice(offset, offset + limit), total: known ? hits.length : null,
    hasMore: offset + limit < hits.length, sourceStatus, checkedAt };
}

export function createV2Routes({ config, devices, store, now, secrets, projector, workbench, adapter, createTodoCandidate,
  getMinutesRoutes }) {
  const project = createProjector(config, { dir: store.dir, now, projector });
  return async (req, body) => {
    const { method, headers } = req;
    const path = req.url.split('?', 1)[0];
    if (method === 'GET' && body.length) throw new BridgeError('EMPTY_BODY_REQUIRED', 400);
    if (path.startsWith('/local/desktop/')) return desktop(req, body, config, store, secrets, now());
    if (method === 'POST' && path === '/v2/pairing/exchange') {
      const { ticket, deviceName } = jsonBody(headers, body);
      if (deviceName !== undefined && (typeof deviceName !== 'string' || !deviceName.trim() || deviceName.length > 256)) bad();
      return store.exchangePairingTicket(ticket);
    }
    const route = method + ' ' + path;
    const actionPath = /^POST \/v2\/items\/([^/]+)\/actions$/.exec(route)?.[1];
    const promoteId = /^POST \/v2\/commands\/([^/]+)\/promote$/.exec(route)?.[1];
    const quick = route === 'POST /v2/dispatch' || !!promoteId;
    const minutes = path.startsWith('/v2/minutes/');
    const scope = actionPath ? 'operate_tasks' : quick || (minutes && method !== 'GET') ? 'dispatch_voice' : 'read_work';
    const { deviceId, scopes } = authenticateV2({ method, path: req.url, headers, body }, devices, store, now(), scope);
    const minutesRoutes = getMinutesRoutes?.();
    if (minutes) return minutesRoutes({ method, path, headers, body, deviceId,
      data: method === 'POST' ? jsonBody(headers, body) : undefined });
    const currentScopes = () => {
      const grant = store.deviceGrant(deviceId, devices);
      if (!grant?.scopes.includes(scope)) throw new BridgeError('UNVERIFIED_DEVICE', 401);
      return grant.scopes;
    };
    const canOperate = (granted = scopes) => granted.includes('operate_tasks') &&
      !!(projector || (config.frankStateDir && config.ownerActorId && config.ownerAudienceId)) && workbench.enabled();
    if (route === 'GET /v2/capabilities') {
      return { ok: true, service, apiVersion: 'v2', adapter: config.adapter, deviceId: redact(deviceId, secrets), scopes,
        features: { unifiedRead: true, taskActions: canOperate(),
          quickDispatch: scopes.includes('dispatch_voice') && config.adapter === 'voice_bridge',
          feishuMinutes: !!minutesRoutes && scopes.includes('dispatch_voice'),
          desktopFeed: !!config.localDesktopToken }, serverTime: iso(now()) };
    }
    const data = method === 'POST' ? jsonBody(headers, body) : {};
    if (route === 'POST /v2/commands/search')
      return { ok: true, ...store.searchCommands(deviceId, secrets, pageOptions(data, true)) };

    const commandId = /^GET \/v2\/commands\/([^/]+)$/.exec(route)?.[1];
    const itemPath = /^GET \/v2\/items\/([^/]+)$/.exec(route)?.[1];
    async function readView(refresh = false) {
      const raw = await project(refresh);
      // The device may have been revoked or restricted during the snapshot.
      const granted = currentScopes();
      let history;
      try { history = store.commandHistory(deviceId, secrets); }
      catch (error) {
        if (error.code !== 'ERR_SQLITE_ERROR' || commandId) throw error;
      }
      return viewFrom(raw, history, secrets, now(), canOperate(granted));
    }
    function authorizedReceipt(result) {
      const granted = currentScopes();
      if (!granted.includes(result.action ? 'operate_tasks' : 'dispatch_voice')) throw new BridgeError('SCOPE_REQUIRED', 403);
      if (result.item && !canOperate(granted))
        result.item.allowedActions = result.item.allowedActions.filter(a => a === 'open_feishu');
      return result;
    }
    const receiptKey = /^GET \/v2\/receipts\/([A-Za-z0-9_-]{8,100})$/.exec(route)?.[1];
    if (receiptKey) return authorizedReceipt(store.actionReceipt(deviceId, receiptKey));
    if (actionPath) return authorizedReceipt(await itemAction({ ref: decoded(actionPath), data, deviceId,
      store, workbench, secrets, readView, canOperate }));
    if (quick) {
      if (promoteId && !validCommandId(promoteId)) throw new BridgeError('COMMAND_NOT_FOUND', 404);
      const allowed = ['idempotencyKey', 'mode', 'dueDate'];
      if (!promoteId) allowed.push('text');
      if (Object.keys(data).some(k => !allowed.includes(k))) bad();
      const action = promoteId ? 'promote' : 'dispatch';
      return authorizedReceipt(await store.runAction({ deviceId, targetKind: action, targetRef: promoteId ?? '',
        action, data }, async markAttempted => {
        const source = promoteId ? store.ownedCommand(deviceId, promoteId) : null;
        const input = prepareDispatch(data, source);
        const result = await dispatch(input, { adapter, createTodoCandidate, secrets,
          assertAuthorized: currentScopes,
          beforeSend() { currentScopes(); markAttempted(); } });
        if (source) result.sourceCommandId = source.commandId;
        return result;
      }));
    }
    if (commandId && !validCommandId(commandId)) throw new BridgeError('COMMAND_NOT_FOUND', 404);
    if (!commandId && !itemPath && !['GET /v2/home', 'POST /v2/sync', 'POST /v2/items/search'].includes(route))
      throw new BridgeError('NOT_FOUND', 404);
    if (commandId) {
      const [command] = store.commandHistory(deviceId, secrets, { commandId }).commands;
      if (!command) throw new BridgeError('COMMAND_NOT_FOUND', 404);
      if (!command.linkedItemRefs.length) return { ok: true, command, linkedItems: [] };
    }
    const sync = route === 'POST /v2/sync' ? syncOptions(data) : null;
    const search = route === 'POST /v2/items/search' ? pageOptions(data, false) : null;
    const view = await readView();
    if (route === 'GET /v2/home') return home(view, store.syncView(deviceId, view));
    if (sync) return { ok: true, ...store.syncView(deviceId, view, sync),
      sourceStatus: view.sourceStatus, checkedAt: view.checkedAt };
    if (search) return searchItems(view, search);
    if (commandId) {
      const [command] = store.commandHistory(deviceId, secrets, { commandId }).commands;
      if (!command) throw new BridgeError('COMMAND_NOT_FOUND', 404);
      return { ok: true, command, linkedItems: view.items.filter(item => command.linkedItemRefs.includes(item.itemRef)) };
    }
    const ref = decoded(itemPath);
    const detail = view.details.get(ref);
    if (!detail || !readable(view.sourceStatus[itemSources[ref.split(':')[0]]])) throw new BridgeError('ITEM_NOT_FOUND', 404);
    return { ok: true, ...detail, linkedCommands: view.commands.filter(c => c.linkedItemRefs.includes(ref)),
      warnings: view.warnings };
  };
}
