"""Owner-scoped, read-only Frank projection. No runtime imports or network calls."""
from contextlib import closing, contextmanager
from datetime import datetime, timedelta, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import sqlite3
import stat
import sys
import tempfile
import time


BEIJING = timezone(timedelta(hours=8))
ERRORS = (OSError, sqlite3.Error, ValueError, TypeError, KeyError, OverflowError)
CLOSED = {'verified_complete', 'owner_closed', 'ignored', 'cancelled', 'superseded'}
REVIEW = {'needs_review', 'uncertain', 'owner_review', 'awaiting_acceptance', 'waiting_input', 'blocked', 'failed'}
ROLES_IDS = re.compile(r'(?i)(?:ou_|oc_|om_|cli_|gh[pousr]_|github_pat_|sk-|glpat-|xox[baprs]-)[a-z0-9_-]*'
                      r'|[0-9a-f]{64,}|(?:u|t)-[a-z0-9._-]{16,}|(?:Drucker|Buffett|Linus|Clara|Orson|负责搭档)(?:\s*整理)?'
                      r'|deviceSecret|transportSecret|voiceBridgeSecret|localDesktopToken')
CREDENTIALS = re.compile(r'''(?i)(?:[\w.-]{0,48}(?:secret|token|password|passwd|'''
                         r'''signature|api[_-]?key|authorization|sourceConversationId)|密钥|密码)["']?\s*(?:[:=：]\s*|\s+)["']?[^\s"',，。；]+''')
PATHS = re.compile(r'''(?i)(?:file:(?://|%2f%2f)|(?:/|%2f)(?:Users|Volumes|private|var|tmp|home|opt|usr|etc|root|Library|srv|data|mnt|Applications)(?:/|%2f)|~/|[a-z]:\\|\\\\|(?<![\w/:])/(?:[\w.-]+/)+)[^\s"'<>，。；！？|)\]]*(?:[ \t]+[^\s"'<>，。；！？|)\]]*\/[^\s"'<>，。；！？|)\]]*)*''')
PRIVATE = re.compile(r'(?is)(?:同事原话|原话[:：]|群正文|群聊原文|私聊原文|卡片表单|表单值|审批表单|form[_-]?(?:value|data)|'
                     r'card_form|action_value|peer_quote|approval_tokens?).*')
HIDDEN = '〔已隐藏〕'


def clean(value, limit=600):
    if not isinstance(value, str):
        return ''
    value = re.sub(r'[\x00-\x08\x0b-\x1f\x7f\u200b-\u200f\u202a-\u202e\ufeff]|</?at\b[^>]*>', '', value, flags=re.I)
    value = re.sub(r'''(?i)(?:bearer|basic)\s+["'\x60]?[^\s"',，。；]+''', HIDDEN, value)
    value = re.sub(r'(?i)(?:set-)?cookie\s*[:=][^\r\n]*(?:\r?\n[ \t]+[^\r\n]*)*', HIDDEN, value)
    value = re.sub(r'(?i)[a-z][a-z0-9+.-]{0,31}://[^\s/@]+:[^\s/@]+@', HIDDEN, value)
    for pattern in (PRIVATE, PATHS, CREDENTIALS, ROLES_IDS):
        value = pattern.sub(HIDDEN, value)
    return value.strip()[:limit]


def digest(value):
    data = json.dumps(value, ensure_ascii=False, separators=(',', ':'), sort_keys=True)
    return hashlib.sha256(data.encode()).hexdigest()


def version(value):
    return value if type(value) is int and 0 <= value < 2**53 else None


def stamp(value):
    if isinstance(value, str):
        if value.isdigit():
            value = int(value)
        else:
            value = int(datetime.fromisoformat(value.replace('Z', '+00:00')).timestamp() * 1000)
    return version(value)


def iso(value):
    at = stamp(value)
    if at is not None:
        return datetime.fromtimestamp(at / 1000, timezone.utc).isoformat(timespec='milliseconds').replace('+00:00', 'Z')


def business_day(ms):
    return datetime.fromtimestamp(ms / 1000, BEIJING).date()


def file_identity(path):
    try:
        info = path.lstat()
    except FileNotFoundError:
        return None
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
        raise ValueError('unsafe source')
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


FORBIDDEN_TABLES = frozenset({
    'approval_tokens', 'approval_forms', 'card_forms',
})
FORBIDDEN_COLUMNS = frozenset({
    'form_value', 'form_values', 'form_data', 'formdata', 'formvalue', 'formvalues',
    'formbody', 'form_body', 'callback', 'callback_data', 'callbackdata',
    'card_form', 'cardform', 'action_value', 'actionvalue', 'payload',
    'approval_token', 'approval_tokens', 'approvaltoken', 'approvaltokens',
    'raw_body', 'raw_content', 'peer_quote', 'replytext', 'reply_text',
    'secret', 'password', 'cookie',
})
ALLOWED_SQL_OPS = frozenset({
    sqlite3.SQLITE_SELECT, sqlite3.SQLITE_READ, sqlite3.SQLITE_FUNCTION,
    sqlite3.SQLITE_PRAGMA, sqlite3.SQLITE_TRANSACTION,
})


def readonly_authorizer(op, arg1, arg2, dbname, source):
    if op not in ALLOWED_SQL_OPS:
        return sqlite3.SQLITE_DENY
    if op == sqlite3.SQLITE_PRAGMA and (arg1 or '').lower() not in ('query_only', 'trusted_schema', 'temp_store', 'table_info'):
        return sqlite3.SQLITE_DENY
    if op == sqlite3.SQLITE_READ:
        if (arg1 or '').lower() in FORBIDDEN_TABLES or (arg2 or '').lower() in FORBIDDEN_COLUMNS:
            return sqlite3.SQLITE_DENY
    return sqlite3.SQLITE_OK


@contextmanager
def snapshot(path, root, temp_dir=None):
    """Open only a stable copy, including uncheckpointed frames. Never create -shm on the source."""
    if not root.is_absolute() or root.is_symlink() or path.resolve() != root.resolve() / path.relative_to(root):
        raise ValueError('unsafe source')
    files = (path, Path(str(path) + '-wal'), Path(str(path) + '-journal'))
    with tempfile.TemporaryDirectory(prefix='.frank-view-', dir=temp_dir) as tmp:
        copy = Path(tmp) / path.name
        for _ in range(3):
            before = [file_identity(file) for file in files]
            if not before[0] or not before[0][2] or (before[2] and before[2][2]):
                raise ValueError('missing or journaled source')
            for file, identity in zip(files[:2], before[:2]):
                target = copy.parent / file.name
                if not identity:
                    target.unlink(missing_ok=True)
                    continue
                with os.fdopen(os.open(file, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as source:
                    info = os.fstat(source.fileno())
                    if (info.st_dev, info.st_ino) != identity[:2]:
                        raise ValueError('source replaced')
                    with target.open('wb') as output:
                        shutil.copyfileobj(source, output)
            if before == [file_identity(file) for file in files]:
                break
        else:
            raise ValueError('unstable snapshot')
        uri = copy.absolute().as_uri() + '?mode=ro' + ('' if before[1] else '&immutable=1')
        with closing(sqlite3.connect(uri, uri=True, timeout=0.4)) as db:
            db.row_factory = sqlite3.Row
            db.set_authorizer(readonly_authorizer)
            db.execute('PRAGMA query_only=ON')
            db.execute('PRAGMA trusted_schema=OFF')
            db.execute('PRAGMA temp_store=MEMORY')
            db.execute('BEGIN')
            yield db


def columns(db, table):
    if not db.execute("SELECT 1 FROM sqlite_master WHERE name=? AND type='table'", (table,)).fetchone():
        return set()
    return {row['name'] for row in db.execute(f'PRAGMA table_info({table})')}


class Unbound(Exception):
    """This ledger cannot prove ownership."""


def scope_filter(names, scope):
    for actor, audience in [('ownerActorId', 'ownerAudienceId'), ('actorId', 'audienceId')]:
        if {actor, audience} <= names:
            return f'{actor}=? AND {audience}=?', scope
    if 'ownerScope' in names:
        return 'ownerScope=?', (digest(scope),)
    raise Unbound()


def select(db, table, required, optional='', scope=None, extra=(), where=''):
    # All table/column names are constants below, never input or discovered column names.
    names = columns(db, table)
    if not set(required.split()) <= names:
        raise ValueError('unavailable schema')
    fields = required.split() + [key for key in optional.split() if key in names] + list(extra)
    clause, args = scope_filter(names, scope) if scope else ('1', ())
    sql = f"SELECT {','.join(fields)} FROM {table} WHERE {clause} {where}"
    return [dict(row) for row in db.execute(sql, args)]


def read_approvals(db, scope, now):
    # Do not fetch payloads, callback data or form fields. Even the title is read only for pending rows.
    names = columns(db, 'approval_tasks')
    if 'status' not in names:
        raise ValueError('no approval status')
    clause, args = scope_filter(names, scope)
    title = next((k for k in ('titleSummary', 'title', 'approvalName', 'name') if k in names), None)
    at = next((k for k in ('autoHandledAt', 'autoApprovedAt', 'handledAt', 'decidedAt', 'completedAt', 'updatedAt')
               if k in names), None)
    if not title or not at:
        raise ValueError('incomplete approval summary')
    pending = "lower(status) IN ('pending','open','pending_owner','awaiting_owner','waiting_owner','needs_review')"
    auto = ["lower(status) IN ('auto_approved','auto_rejected','auto_handled','auto_completed','auto_passed')"]
    for key in ('autoHandled', 'isAuto', 'autoApproved'):
        if key in names:
            auto.append(f'{key}=1')
    for key in ('decisionMode', 'actionMode', 'handlingMode', 'handledBy'):
        if key in names:
            auto.append(f"lower({key}) IN ('auto','automatic')")
    if at.startswith('auto'):
        auto.append(f'{at} IS NOT NULL')
    base = f'FROM approval_tasks WHERE {clause}'
    count = db.execute(f'SELECT count(*) {base} AND {pending}', args).fetchone()[0]
    titles = db.execute(f'SELECT {title} {base} AND {pending} ORDER BY {at} DESC LIMIT 5', args)
    items = [{'title': clean(row[0], 64)} for row in titles]
    # Aggregate inside the snapshot. A missing or unusable time cannot establish today's count.
    day = f"""CASE WHEN typeof({at}) IN ('integer','real')
              THEN date({at}/1000.0,'unixepoch','+8 hours') ELSE date({at},'+8 hours') END"""
    result = db.execute(f"""SELECT count(*) AS total, count(day) AS dated, count(CASE WHEN day=? THEN 1 END) AS n
        FROM (SELECT {day} AS day {base} AND NOT ({pending}) AND ({' OR '.join(auto)}))""",
                        (business_day(now).isoformat(), *args)).fetchone()
    if result['dated'] != result['total']:
        raise ValueError('missing decision time')
    today_count = result['n']
    return dict(available=True, pendingCount=count, todayAutoCount=today_count, items=items)


def read_commitments(db, binding):
    if columns(db, 'metadata') >= {'key', 'value'}:
        rows = db.execute("SELECT value FROM metadata WHERE key='binding' LIMIT 2").fetchall()
        if len(rows) != 1 or rows[0][0] != binding:
            raise Unbound()
    else:
        raise Unbound()
    names = columns(db, 'work_commitments')
    fields = 'sourceWorkId waitingFor completionCriteria version createdAt sourceKind counterparty trackingVersion ' \
             'followState escalationRef goal sourceChannel businessDeadlineAt nextCheckAt nextReviewAt nextActionType ' \
             'scheduleVersion deliveryState'
    extra = []
    if 'ownerSource' in names:
        for key in ('counterparty', 'kind', 'sourceAgent'):
            extra.append(f"CASE WHEN json_valid(ownerSource) THEN json_extract(ownerSource,'$.{key}') END AS src_{key}")
    tasks = select(db, 'work_commitments', 'id status title updatedAt', fields, extra=extra)
    tracking = {}
    if columns(db, 'work_commitment_tracking'):
        rows = select(db, 'work_commitment_tracking', 'commitmentId',
                      'parentId followState goal parkReason escalationRef trackingVersion nextActionType '
                      'nextReviewAt nextCheckAt businessDeadlineAt sourceChannel escalatedAt updatedAt')
        tracking = {row['commitmentId']: row for row in rows}
    by_id = {row['id']: row for row in tasks}
    for task in tasks:
        track = tracking.get(task['id'], {})
        base_updated = stamp(task.get('updatedAt'))
        track_updated = stamp(track.get('updatedAt'))
        task.update({k: v for k, v in track.items() if k != 'updatedAt' and v is not None})
        if base_updated is not None and track_updated is not None:
            task['updatedAt'] = max(base_updated, track_updated)
        task['events'] = []
    for task in tasks:
        parent = by_id.get(task.get('parentId'), {})
        task['goal'] = task.get('goal') or parent.get('goal')
        task['parentDeadline'] = parent.get('businessDeadlineAt') or parent.get('nextCheckAt')
    events = columns(db, 'work_commitment_events')
    if {'commitmentId', 'sequence', 'kind', 'recordedAt'} <= events:
        extra = []
        if 'body' in events:
            for key in ('deliveryStatus', 'scheduleVersion', 'classification', 'signalKind'):
                extra.append(f"CASE WHEN json_valid(body) THEN json_extract(body,'$.{key}') END AS {key}")
        for event in select(db, 'work_commitment_events', 'commitmentId sequence kind recordedAt',
                            extra=extra, where='ORDER BY sequence'):
            task = by_id.get(event['commitmentId'])
            if task is None:
                continue
            if event['kind'] == 'occurrence' and task.get('scheduleVersion') == event.get('scheduleVersion'):
                task['deliveryState'] = event.get('deliveryStatus')
            task['events'].append(event)
    return tasks


PEER_LABELS = {'resolved': '同事已反馈完成，等你确认', 'clarification': '同事反馈了卡点或追问', 'in_progress': '同事已更新进展'}


def read_peers(db, scope):
    if not {'id', 'ownerWorkId', 'status'} <= columns(db, 'peer_followups'):
        return {}
    peers = select(db, 'peer_followups', 'id ownerWorkId status', 'peerName createdAt businessDeadlineAt nextCheckAt', scope)
    peers.sort(key=lambda p: stamp(p.get('createdAt')) or 0)
    by_work = {p['ownerWorkId']: p for p in peers if p['ownerWorkId']}
    receipt = columns(db, 'peer_followup_receipts')
    if {'followupId', 'classification', 'createdAt'} <= receipt:
        clause, args = scope_filter(columns(db, 'peer_followups'), scope)
        summary = 'replySummary' if 'replySummary' in receipt else 'NULL'
        rows = db.execute(f'''SELECT followupId,classification,createdAt,{summary} AS summary
            FROM peer_followup_receipts WHERE followupId IN (SELECT id FROM peer_followups WHERE {clause})
            ORDER BY createdAt''', args)
        by_id = {p['id']: p for p in by_work.values()}
        for row in rows:
            peer = by_id.get(row['followupId'])
            if peer:
                label = PEER_LABELS.get(row['classification'], '同事已回复')
                peer.update(replyCount=peer.get('replyCount', 0) + 1, lastReplyAt=iso(row['createdAt']),
                            lastClassification=clean(row['classification'], 40),
                            lastReplySummary=clean(row['summary'], 160) or label)
    return by_work


def read_works(db, scope):
    names = columns(db, 'works')
    extra = []
    # 3094 keeps delivery outcomes on actions for a specific input revision. Never read payloads.
    if 'inputRevision' in names and {'workId', 'inputRevision', 'state'} <= columns(db, 'actions'):
        extra.append('''(SELECT min(CASE state WHEN 'unknown' THEN 1 WHEN 'executing' THEN 2
                       WHEN 'failed' THEN 3 WHEN 'authorized' THEN 4 WHEN 'prepared' THEN 4
                       WHEN 'succeeded' THEN 5 END) FROM actions
                       WHERE workId=works.id AND inputRevision=works.inputRevision) AS deliveryRank''')
    if {'provider', 'family'} <= names:
        extra.append("""(coalesce(family,'') NOT GLOB 'frank-control|*' AND (provider='feishu'
                        OR family='wbr-analysis' OR (provider='local' AND family IN ('scheduled-work','business-review'))))
                        AS workbenchVisible""")
    if {'provider', 'family'} <= names and {'workId', 'revision', 'eventId'} <= columns(db, 'inputs'):
        extra.append("""(provider='local' AND family='scheduled-work' AND EXISTS
                        (SELECT 1 FROM inputs WHERE workId=works.id AND revision=1
                         AND eventId GLOB 'commitment-checkpoint:*')) AS checkpoint""")
    rows = select(db, 'works', 'id goal state updatedAt',
                  'title version createdAt sourceChannel deliveryState resultSummary dueAt', scope, extra)
    for row in rows:
        rank = row.get('deliveryRank')
        if rank and row.get('deliveryState') != 'unknown':
            row['deliveryState'] = {1: 'unknown', 2: 'sending', 3: 'failed', 4: 'none', 5: 'succeeded'}[rank]
    return rows


def read_escalations(db, scope):
    rows = select(db, 'owner_escalations', 'code status questionSummary updatedAt contentVersion',
                  'reason requesterName suggestedReply createdAt', scope, where="AND status='open'")
    return {row['code']: row for row in rows}


def public_escalation(row):
    if not row:
        return None
    return dict(code=clean(row['code'], 64), reason=clean(row.get('reason'), 64),
                requesterName=clean(row.get('requesterName'), 64), questionSummary=clean(row['questionSummary']),
                suggestedReply=clean(row.get('suggestedReply')), createdAt=iso(row.get('createdAt')),
                contentVersion=version(row.get('contentVersion')))


def origin(row):
    channel = row.get('sourceChannel') or row.get('src_kind') or row.get('sourceKind')
    if row.get('src_sourceAgent') or str(row.get('sourceWorkId')).startswith('outbound__') or \
            channel in ('agent', 'agent_outbound', 'outbound_dispatch'):
        return 'agent'
    if channel in ('feishu', 'feishu_dm', 'feishu_group', 'native_feishu'):
        return 'feishu'
    if channel in ('scheduled', 'schedule', 'scheduler'):
        return 'schedule'
    return channel if channel in ('bean', 'app_text') else 'other'


WORK_STATES = {
    'queued': 'queued', 'pending': 'queued', 'accepted': 'queued', 'created': 'queued',
    'running': 'running', 'executing': 'running', 'claimed': 'running', 'processing': 'running',
    'ready': 'ready', 'completed': 'ready', 'succeeded': 'ready', 'delivered': 'ready', 'awaiting_acceptance': 'ready',
    'waiting_input': 'waiting_input', 'awaiting_input': 'waiting_input', 'blocked': 'blocked',
    'failed': 'failed', 'cancelled': 'cancelled',
}
LABELS = {'active': (2, '推进中', 'frank', 'tracking'), 'decision': (3, '等你拍板', 'owner', 'needs_decision'),
          'waiting': (3, '等待回复', 'colleague', 'waiting_peer'), 'parked': (3, '已暂缓', 'none', 'parked'),
          'completed': (4, '已办结', 'none', 'none'), 'ignored': (4, '已忽略', 'none', 'ignored')}
EVENTS = {'corrected': '已更新跟进要求', 'owner_evidence': '已补充进展', 'evidence_recorded': '已补充进展',
          'verified_reply': '已核实回复', 'verified_reply_expanded': '已更新回复', 'owner_closed': '本人已办结',
          'verified_complete': '已核实完成', 'ignored': '已忽略', 'cancelled': '已取消', 'closure_signal': '收到新进展'}


def bucket_for(row, status, escalation, peer):
    if status in ('ignored', 'cancelled'):
        return 'ignored'
    if status in CLOSED or status in ('completed', 'succeeded', 'delivered', 'done'):
        return 'completed'
    if row.get('followState') == 'parked' or status == 'parked':
        return 'parked'
    if escalation or row.get('followState') == 'owner_review' or status in REVIEW or \
            status == 'awaiting_input' or peer.get('lastClassification') in ('resolved', 'clarification'):
        return 'decision'
    if status in ('waiting', 'waiting_peer', 'awaiting_reply') or row.get('nextActionType') == 'await_peer':
        return 'waiting'
    return 'active'


def timeline(row, title, label, peer, esc):
    nodes = []

    def add(at, actor, badge, heading, text):
        if at is not None:
            nodes.append(dict(id='m' + str(len(nodes) + 1), at=iso(at), actor=actor, badge=badge,
                              title=heading, detail=clean(text), state='done'))

    add(row.get('createdAt'), 'Frank', '发起', '已登记', title)
    for event in row.get('events', []):
        kind = event['kind']
        if kind in EVENTS:
            add(event['recordedAt'], '你' if kind.startswith('owner_') else 'Frank', '进展更新',
                EVENTS[kind], PEER_LABELS.get(event.get('classification'), ''))
    if peer:
        add(peer.get('lastReplyAt'), '同事', '同事回复', '同事已回复', peer.get('lastReplySummary'))
    if esc:
        add(esc.get('createdAt'), 'Frank', '请示', '等待你确认', esc['questionSummary'])
    add(row['updatedAt'], 'Frank', '进展更新', label, '')
    return sorted(nodes, key=lambda node: node['at'])


def work_id(work):
    key = work.get('id')
    if isinstance(key, str) and re.fullmatch(r'[a-zA-Z0-9_-]{1,100}', key) and clean(key) == key:
        return key


def allowed_actions(item, work, status, open_feishu):
    actions = ['open_feishu'] if open_feishu else []
    kind, versions = item['kind'], item['versions']
    if kind == 'escalation':
        if status == 'open' and versions['contentVersion']:
            actions.extend(['resolve', 'cancel_escalation'])
        return actions
    if kind == 'commitment':
        if status in CLOSED:
            if status != 'superseded' and versions['businessVersion']:
                actions.append('reopen')
            return actions
        if versions['businessVersion']:
            actions.extend(['complete', 'ignore'])
        if versions['trackingVersion'] is not None:
            actions.append('resume' if item['bucket'] == 'parked' else 'park')
    if work.get('workbenchVisible', True) and work_id(work) and version(work.get('version')):
        state = work.get('state')
        if kind == 'work' and state in ('queued', 'running'):
            actions.append('cancel_work')
        if not work.get('checkpoint'):
            if state in ('ready', 'failed', 'blocked', 'waiting_input', 'cancelled'):
                actions.append('supplement')
            if kind == 'work' and state in ('failed', 'blocked') and work.get('deliveryState') != 'unknown' \
                    and work.get('deliveryRank') != 2:
                actions.append('retry_work')
    return actions


def project_item(kind, row, now, work=None, escalation=None, peer=None):
    work = row if kind == 'work' else work or {}
    peer = peer or {}
    prefix = {'commitment': 'cm', 'work': 'wk', 'escalation': 'esc'}[kind]
    key = row['code'] if kind == 'escalation' else row['id']
    if not isinstance(key, str) or not re.fullmatch(r'[a-zA-Z0-9._-]{1,160}', key) or clean(key) != key:
        raise ValueError('unsafe ref')
    ref = prefix + ':' + key
    status = row.get('status') or row.get('state')
    bucket = 'decision' if kind == 'escalation' else bucket_for(row, status, escalation, peer)
    stage, label, actor, closure = LABELS[bucket]
    if status in CLOSED:
        closure = 'none' if status == 'superseded' else status
        if status == 'cancelled':
            label = '已取消'
    state = WORK_STATES.get(work.get('state'), 'none')
    delivery = row.get('deliveryState') or work.get('deliveryState')
    delivery = 'succeeded' if delivery == 'sent' else delivery
    if delivery not in ('sending', 'succeeded', 'unknown', 'failed', 'quiet'):
        delivery = 'none'
    deadline = stamp(row.get('businessDeadlineAt') or row.get('nextCheckAt') or row.get('dueAt'))
    deadline = max(deadline or 0, stamp(row.get('parentDeadline')) or 0,
                   stamp(peer.get('businessDeadlineAt') or peer.get('nextCheckAt')) or 0) or None
    review = stamp(row.get('nextReviewAt'))
    if bucket in ('completed', 'ignored'):
        deadline = None
    elif bucket == 'parked':
        deadline = max(deadline or 0, review) if review else None
    else:
        deadline = deadline or review
    overdue = deadline is not None and now >= deadline
    due = None
    if deadline is not None:
        due = '已逾期' if overdue else '今天到期' if business_day(deadline) == business_day(now) else \
            business_day(deadline).isoformat() + ' 到期'
    attention = bucket == 'decision' or overdue or (bucket in ('active', 'waiting') and delivery in ('unknown', 'failed'))
    if bucket == 'parked' and row.get('escalatedAt'):
        attention = True
    esc = public_escalation(escalation)
    contact = row.get('counterparty') or row.get('src_counterparty') or peer.get('peerName') or row.get('requesterName')
    goal = clean(row.get('goal') or work.get('goal') or row.get('completionCriteria') or row.get('questionSummary')
                 or row.get('title'), 100000)
    title = clean(row.get('title') or row.get('questionSummary') or goal, 64) or '待明确事项'
    latest = clean(peer.get('lastReplySummary') or row.get('resultSummary') or work.get('resultSummary')) or None
    summary = (esc or {}).get('questionSummary') or latest or row.get('waitingFor') or row.get('summary') or label
    if bucket == 'parked':
        summary = label
    updated_at = iso(row.get('updatedAt'))
    if not updated_at:
        raise ValueError('missing updatedAt')
    item = dict(itemRef=ref, kind=kind, bucket=bucket, title=title, summary=clean(summary, 120), origin=origin(row),
                nextActor=actor, counterparty=clean(contact, 64) or None, dueText=due, overdue=overdue,
                needsAttention=attention, statusStages=dict(audioState='none', workState=state,
                deliveryState=delivery, closureState=closure), progressStage=stage, progressLabel=label,
                versions=dict(businessVersion=version(row.get('version')), trackingVersion=version(row.get('trackingVersion')),
                              contentVersion=version((escalation or row).get('contentVersion'))),
                linkedCommandIds=[], authority='frank', syncState='synced', updatedAt=updated_at)
    item['allowedActions'] = allowed_actions(item, work, status, kind == 'escalation' or origin(row) == 'feishu' or esc)
    follow = None
    if peer:
        follow = dict(status=clean(peer.get('status'), 40), replyCount=version(peer.get('replyCount')),
                      lastReplyAt=peer.get('lastReplyAt'), lastClassification=peer.get('lastClassification'),
                      lastReplySummary=peer.get('lastReplySummary'))
    linked = work_id(work) if kind == 'commitment' else None
    detail = dict(goal=goal, latestReply=latest, milestones=timeline(row, title, label, peer, esc),
                  linkedEscalation=esc, peerFollowup=follow, linkedWorkId=linked,
                  linkedWorkVersion=version(work.get('version')) if linked else None)
    item['versions']['viewRevision'] = digest([item, detail])[:16]
    return item, detail


def project(state_dir, owner_actor_id, owner_audience_id, now=None, temp_dir=None):
    now = int(time.time() * 1000) if now is None else now
    scope = (owner_actor_id, owner_audience_id)
    statuses = dict.fromkeys(('commitments', 'works', 'escalations', 'approvals'), 'unavailable')
    unavailable = dict(available=False, pendingCount=None, todayAutoCount=None, items=[])
    result = dict(sourceStatus=statuses, items=[], details={}, approvalSummary=unavailable)
    if not state_dir:
        return result
    if not all(isinstance(value, str) and value.strip() for value in scope):
        statuses.update(dict.fromkeys(statuses, 'unauthorized'))
        return result
    root = Path(state_dir)
    binding = digest(scope)

    def read(name, fn, fallback):
        try:
            value = fn()
            statuses[name] = 'fresh'
            return value
        except Unbound:
            statuses[name] = 'unauthorized'
        except ERRORS:
            statuses[name] = 'unavailable'
        return fallback

    def continuity():
        with snapshot(root / 'continuity' / binding / 'state.sqlite', root, temp_dir) as db:
            return read_commitments(db, binding)

    tasks = read('commitments', continuity, [])
    works, peers, escalations = {}, {}, {}
    try:
        with snapshot(root / 'work.sqlite', root, temp_dir) as db:
            rows = read('works', lambda: read_works(db, scope), [])
            works = {row['id']: row for row in rows}
            escalations = read('escalations', lambda: read_escalations(db, scope), {})
            result['approvalSummary'] = read('approvals', lambda: read_approvals(db, scope, now), unavailable)
            if tasks:
                try:
                    peers = read_peers(db, scope)
                except (Unbound,) + ERRORS:
                    pass
    except ERRORS:
        pass

    # Project commitments FIRST. Only dedupe linked works/escalations if commitments succeed cleanly,
    # and never downgrade an open commitment whose linked escalation source is unavailable.
    work_ids, claimed = set(), set()
    if statuses['commitments'] == 'fresh':
        try:
            projected, seen_refs = [], set()
            for row in tasks:
                work_id = row.get('sourceWorkId')
                esc_ref = row.get('escalationRef')
                if row.get('status') not in CLOSED and esc_ref and statuses['escalations'] != 'fresh':
                    raise ValueError('escalation dependency unavailable')
                work = works.get(work_id)
                esc = escalations.get(esc_ref) if row.get('status') not in CLOSED else None
                item, detail = project_item('commitment', row, now, work, esc, peers.get(work_id))
                if item['itemRef'] in seen_refs:
                    raise ValueError('duplicate itemRef')
                seen_refs.add(item['itemRef'])
                projected.append((item, detail))
            for item, detail in projected:
                result['items'].append(item)
                result['details'][item['itemRef']] = detail
            work_ids = {row.get('sourceWorkId') for row in tasks if row.get('sourceWorkId')}
            claimed = {row.get('escalationRef') for row in tasks if row.get('status') not in CLOSED and row.get('escalationRef')}
        except ERRORS:
            statuses['commitments'] = 'unavailable'

    groups = (
        ('works', 'work', [row for key, row in works.items() if key not in work_ids]),
        ('escalations', 'escalation', [row for key, row in escalations.items() if key not in claimed]),
    )
    for source, kind, rows in groups:
        if statuses[source] != 'fresh':
            continue
        try:
            projected, seen_refs = [], set()
            for row in rows:
                work = row if kind == 'work' else None
                item, detail = project_item(kind, row, now, work, None, None)
                if item['itemRef'] in seen_refs:
                    raise ValueError('duplicate itemRef')
                seen_refs.add(item['itemRef'])
                projected.append((item, detail))
            for item, detail in projected:
                result['items'].append(item)
                result['details'][item['itemRef']] = detail
        except ERRORS:
            statuses[source] = 'unavailable'
    return result


def main():
    try:
        data = json.loads(sys.stdin.buffer.read(16384))
        result = project(data.get('stateDir'), data.get('ownerActorId'), data.get('ownerAudienceId'),
                         data.get('now'), data.get('tempDir'))
        print(json.dumps(result, ensure_ascii=False, separators=(',', ':')))
    except Exception:
        # No traceback, paths, private identifiers or database text on either stream.
        print('{}')
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
