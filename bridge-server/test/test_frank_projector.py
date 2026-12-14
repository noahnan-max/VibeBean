import hashlib
import importlib.util
import json
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import unittest


HERE = Path(__file__).resolve().parent
SCRIPT = HERE.parent / 'python' / 'frank_projector.py'
SPEC = importlib.util.spec_from_file_location('projector', SCRIPT)
p = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(p)

ACTOR, AUDIENCE = 'ou_demo_actor', 'oc_demo_room'
BINDING = hashlib.sha256(b'["ou_demo_actor","oc_demo_room"]').hexdigest()
NOW = 1797214000000
TASK = 'commitment_' + '1' * 32
DIRTY = ('ou_actor oc_chat om_message cli_app Drucker Buffett Linus Clara Orson 负责搭档 '
         'Authorization: Bearer DUMMYKEY sk-x ghp_hello transportSecret=hidden1 voiceBridgeSecret=hidden2 '
         'deviceSecret=hidden3 /Users/sample/file，/private/sample/tmp。file:///sample/a')
DENIED = (r'(?i)ou_|oc_|om_|cli_|Drucker|Buffett|Linus|Clara|Orson|负责搭档|Bearer|DUMMYKEY|sk-|ghp_|secret|'
          r'hidden[123]|/Users/|/private/|file://|RAW_FORM|RAW_TEXT|TOKEN_DATA|other-owner|internal-field')


class ProjectionTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix='.projection-test-', dir=HERE)
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.work_path = self.root / 'work.sqlite'
        self.state_path = self.root / 'continuity' / BINDING / 'state.sqlite'
        self.state_path.parent.mkdir(parents=True)

    def open(self, path):
        db = sqlite3.connect(path)
        self.addCleanup(db.close)
        db.execute('PRAGMA journal_mode=WAL')
        db.execute('PRAGMA wal_autocheckpoint=0')
        return db

    def populate(self):
        self.work = self.open(self.work_path)
        self.state = self.open(self.state_path)
        self.work.executescript('''
          CREATE TABLE works(id TEXT,actorId TEXT,audienceId TEXT,goal TEXT,state TEXT,version INTEGER,
                             createdAt INTEGER,updatedAt INTEGER, resultSummary TEXT);
          CREATE TABLE owner_escalations(code TEXT,ownerActorId TEXT,ownerAudienceId TEXT,status TEXT,
            questionSummary TEXT,requesterName TEXT,suggestedReply TEXT,contentVersion INTEGER,
            createdAt INTEGER,updatedAt INTEGER);
          CREATE TABLE approval_tasks(ownerActorId TEXT,ownerAudienceId TEXT,status TEXT,title TEXT,
                                      updatedAt INTEGER, formBody TEXT, callback TEXT);
          CREATE TABLE approval_tokens(token TEXT);
          INSERT INTO approval_tokens VALUES('TOKEN_DATA');
          CREATE TABLE peer_followups(id TEXT,ownerActorId TEXT,ownerAudienceId TEXT,ownerWorkId TEXT,
            peerName TEXT,status TEXT,createdAt INTEGER);
          CREATE TABLE peer_followup_receipts(followupId TEXT,classification TEXT,replySummary TEXT,
            replyText TEXT,createdAt INTEGER);
        ''')
        self.state.executescript('''
          CREATE TABLE metadata(key TEXT, value TEXT);
          CREATE TABLE work_commitments(id TEXT,status TEXT,title TEXT,version INTEGER,sourceWorkId TEXT,
            updatedAt INTEGER, createdAt INTEGER,sourceChannel TEXT,scheduleVersion INTEGER,ownerSource TEXT);
          CREATE TABLE work_commitment_tracking(commitmentId TEXT,followState TEXT,trackingVersion INTEGER,
            escalationRef TEXT, goal TEXT, nextReviewAt INTEGER);
          CREATE TABLE work_commitment_events(commitmentId TEXT,kind TEXT,sequence INTEGER,recordedAt INTEGER,body TEXT);
        ''')
        self.state.execute("INSERT INTO metadata VALUES ('binding',?)", (BINDING,))
        for ix, (status, follow) in enumerate([('open', 'owner_review'), ('waiting', 'parked'),
                                                ('verified_complete', 'parked'), ('waiting', 'active'),
                                                ('ignored', 'active'), ('open', 'active')]):
            cid = TASK if not ix else 'commitment_' + str(ix + 1) * 32
            source = json.dumps(dict(counterparty='同事 ' + DIRTY, quote='RAW_TEXT', sourceConversationId='internal-field'))
            self.state.execute('INSERT INTO work_commitments VALUES(?,?,?,?,?,?,?,?,?,?)',
                               (cid, status, '跟进' + str(ix) + ' ' + DIRTY, ix + 12, 'work1' if not ix else None,
                                NOW, NOW - 200, 'feishu', 4, source))
            self.state.execute('INSERT INTO work_commitment_tracking VALUES(?,?,?,?,?,?)',
                               (cid, follow, ix + 4, 'E001' if not ix else None, '目标 ' + DIRTY, NOW + 3600000))
        self.state.executemany('INSERT INTO work_commitment_events VALUES(?,?,?,?,?)', [
            (TASK, 'occurrence', 1, NOW - 100, '{"deliveryStatus":"succeeded","scheduleVersion":4}'),
            (TASK, 'occurrence', 2, NOW - 80, '{"deliveryStatus":"failed","scheduleVersion":1}'),
            (TASK, 'owner_evidence', 3, NOW - 50, '{"quote":"RAW_TEXT"}')])
        self.work.executemany('INSERT INTO works VALUES(?,?,?,?,?,?,?,?,?)', [
            ('work1', ACTOR, AUDIENCE, '目标1', 'ready', 32, NOW - 500, NOW, '进展'),
            ('work2', ACTOR, AUDIENCE, '目标2 ' + DIRTY, 'running', 8, NOW - 500, NOW, None),
            ('work3', ACTOR, 'oc_wrong', 'other-owner', 'running', 1, NOW - 500, NOW, None)])
        self.work.executemany('INSERT INTO owner_escalations VALUES(?,?,?,?,?,?,?,?,?,?)', [
            ('E001', ACTOR, AUDIENCE, 'open', '确认时间 ' + DIRTY, '林晨', '建议 ' + DIRTY, 73, NOW - 50, NOW),
            ('E002', ACTOR, AUDIENCE, 'open', '独立问题 ' + DIRTY, '林晨', '', 86, NOW - 50, NOW),
            ('E003', 'ou_wrong', AUDIENCE, 'open', 'other-owner', '', '', 99, NOW, NOW),
            ('E004', ACTOR, AUDIENCE, 'resolved', '已关闭', '', '', 99, NOW, NOW)])
        for actor, status, title, at in [
            (ACTOR, 'pending', '待审 ' + DIRTY, NOW), ('ou_wrong', 'pending', 'other-owner', NOW),
            (ACTOR, 'auto_approved', '自动', NOW), (ACTOR, 'approved', '人工', NOW),
            (ACTOR, 'auto_rejected', '上日', NOW - 86400000)]:
            self.work.execute('INSERT INTO approval_tasks VALUES(?,?,?,?,?,?,?)',
                              (actor, AUDIENCE, status, title, at, 'RAW_FORM', 'TOKEN_DATA'))
        self.work.execute('INSERT INTO peer_followups VALUES(?,?,?,?,?,?,?)',
                          ('p', ACTOR, AUDIENCE, 'work1', '同事', 'replied', NOW - 30))
        self.work.execute('INSERT INTO peer_followup_receipts VALUES(?,?,?,?,?)',
                          ('p', 'in_progress', '反馈 ' + DIRTY, 'RAW_TEXT', NOW - 10))
        self.work.commit()
        self.state.commit()

    def read(self):
        return p.project(self.root, ACTOR, AUDIENCE, NOW, self.root)

    def fingerprint(self):
        return {str(f.relative_to(self.root)): (f.stat().st_mtime_ns, hashlib.sha256(f.read_bytes()).hexdigest())
                for f in self.root.rglob('*') if f.is_file()}

    def test_stable_readonly_snapshot_reads_wal_without_touching_original_database_or_sidecars(self):
        self.populate()
        before = self.fingerprint()
        self.assertTrue(before['work.sqlite-wal'])
        with p.snapshot(self.work_path, self.root, self.root) as db:
            self.assertEqual(db.execute('PRAGMA query_only').fetchone()[0], 1)
            self.assertEqual(db.execute('SELECT count(*) FROM works').fetchone()[0], 3)
            with self.assertRaises(sqlite3.DatabaseError):
                db.execute("UPDATE works SET state='failed'")
        first = self.read()
        self.assertEqual(first, self.read())
        self.assertEqual(set(first['sourceStatus'].values()), {'fresh'})
        self.assertEqual(before, self.fingerprint())

    def test_four_states_distinct_versions_peer_timeline_and_exclusive_buckets(self):
        self.populate()
        result = self.read()
        items = {i['itemRef']: i for i in result['items']}
        self.assertEqual(len(items), 8)
        counts = [i['bucket'] for i in items.values()]
        self.assertEqual([counts.count(k) for k in ('parked', 'completed', 'ignored', 'active', 'waiting', 'decision')],
                         [1, 1, 1, 2, 1, 2])
        task = items['cm:' + TASK]
        self.assertEqual(task['statusStages'], dict(audioState='none', workState='ready',
                         deliveryState='succeeded', closureState='needs_decision'))
        versions = task['versions']
        self.assertEqual([versions[k] for k in ('businessVersion', 'trackingVersion', 'contentVersion')], [12, 4, 73])
        self.assertEqual(items['esc:E002']['versions']['contentVersion'], 86)
        self.assertIsNone(items['wk:work2']['versions']['trackingVersion'])
        detail = result['details']['cm:' + TASK]
        self.assertEqual(detail['linkedEscalation']['contentVersion'], 73)
        self.assertTrue(detail['latestReply'].startswith('反馈'))
        self.assertTrue(any(m['actor'] == '同事' for m in detail['milestones']))
        self.assertNotRegex(json.dumps(result, ensure_ascii=False), DENIED)
        self.work.execute("UPDATE owner_escalations SET contentVersion=74 WHERE code='E001'")
        self.work.commit()
        updated = next(i for i in self.read()['items'] if i['itemRef'] == 'cm:' + TASK)
        self.assertNotEqual(updated['versions']['viewRevision'], versions['viewRevision'])
        self.assertEqual(updated['versions']['businessVersion'], 12)

    def test_actions_follow_current_versions_and_linked_work_is_independently_versioned(self):
        self.populate()
        result = self.read()
        ref = 'cm:' + TASK
        items = {i['itemRef']: i for i in result['items']}
        actions = {k: set(v['allowedActions']) for k, v in items.items()}
        self.assertEqual(actions[ref], {'open_feishu', 'complete', 'ignore', 'park', 'supplement'})
        self.assertEqual(actions['cm:commitment_' + '2' * 32], {'open_feishu', 'complete', 'ignore', 'resume'})
        for n in ('3', '5'):
            self.assertEqual(actions['cm:commitment_' + n * 32], {'open_feishu', 'reopen'})
        self.assertEqual(actions['esc:E002'], {'open_feishu', 'resolve', 'cancel_escalation'})
        self.assertEqual(actions['wk:work2'], {'cancel_work'})
        detail = result['details'][ref]
        self.assertEqual((detail['linkedWorkId'], detail['linkedWorkVersion']), ('work1', 32))
        self.assertEqual(items[ref]['versions']['businessVersion'], 12)
        self.work.execute("UPDATE works SET version=33 WHERE id='work1'")
        self.work.commit()
        fresh = self.read()
        updated = next(i for i in fresh['items'] if i['itemRef'] == ref)
        self.assertNotEqual(updated['versions']['viewRevision'], items[ref]['versions']['viewRevision'])
        self.assertEqual(fresh['details'][ref]['linkedWorkVersion'], 33)
        self.work.execute("UPDATE works SET audienceId='foreign' WHERE id='work1'")
        self.work.execute("UPDATE owner_escalations SET contentVersion=NULL WHERE code='E002'")
        self.work.commit()
        self.state.execute('UPDATE work_commitments SET version=NULL WHERE id=?', (TASK,))
        self.state.execute('UPDATE work_commitment_tracking SET trackingVersion=NULL WHERE commitmentId=?', (TASK,))
        self.state.commit()
        fresh = self.read()
        self.assertIsNone(fresh['details'][ref]['linkedWorkId'])
        self.assertIsNone(fresh['details'][ref]['linkedWorkVersion'])
        for item in fresh['items']:
            if item['itemRef'] in (ref, 'esc:E002'):
                self.assertEqual(item['allowedActions'], ['open_feishu'])

    def test_work_action_matrix_for_standalone_and_linked_work(self):
        self.populate()
        self.work.execute('ALTER TABLE works ADD COLUMN deliveryState TEXT')
        for state, expected in (
                ('queued', {'cancel_work'}), ('running', {'cancel_work'}),
                ('ready', {'supplement'}), ('waiting_input', {'supplement'}),
                ('failed', {'supplement', 'retry_work'}), ('blocked', {'supplement', 'retry_work'}),
                ('cancelled', {'supplement'}), ('completed', set()), ('pending', set())):
            for delivery in ('none', 'unknown'):
                with self.subTest(state=state, delivery=delivery):
                    self.work.execute('UPDATE works SET state=?,deliveryState=?', (state, delivery))
                    self.work.commit()
                    actions = {i['itemRef']: set(i['allowedActions']) for i in self.read()['items']}
                    self.assertEqual(actions['wk:work2'], expected - ({'retry_work'} if delivery == 'unknown' else set()))
                    self.assertEqual('supplement' in actions['cm:' + TASK], 'supplement' in expected)
                    self.assertFalse({'cancel_work', 'retry_work'} & actions['cm:' + TASK])
        self.work.execute("UPDATE works SET version=NULL,state='failed'")
        self.work.commit()
        actions = {i['itemRef']: i['allowedActions'] for i in self.read()['items']}
        self.assertEqual(actions['wk:work2'], [])
        self.assertNotIn('supplement', actions['cm:' + TASK])

    def test_live_work_schema_reads_current_revision_outcomes_and_checkpoint_restrictions(self):
        self.populate()
        self.work.executescript("""
          ALTER TABLE works ADD COLUMN inputRevision INTEGER DEFAULT 2;
          ALTER TABLE works ADD COLUMN provider TEXT DEFAULT 'local';
          ALTER TABLE works ADD COLUMN family TEXT DEFAULT 'scheduled-work';
          CREATE TABLE actions(workId TEXT,inputRevision INTEGER,state TEXT,payload TEXT);
          CREATE TABLE inputs(workId TEXT,revision INTEGER,eventId TEXT);
          UPDATE works SET state='blocked';
          INSERT INTO actions VALUES('work2',1,'unknown','RAW_TEXT'),('work2',2,'failed','RAW_TEXT'),
            ('work3',2,'unknown','RAW_TEXT');
        """)

        def current():
            snapshot = self.read()
            self.assertNotRegex(json.dumps(snapshot, ensure_ascii=False), DENIED)
            return next(i for i in snapshot['items'] if i['itemRef'] == 'wk:work2')

        self.assertIn('retry_work', current()['allowedActions'])
        for status in ('unknown', 'executing'):
            self.work.execute('UPDATE actions SET state=? WHERE inputRevision=2', (status,))
            self.work.commit()
            self.assertEqual(current()['statusStages']['deliveryState'], 'unknown' if status == 'unknown' else 'sending')
            self.assertEqual(current()['allowedActions'], ['supplement'])
        self.work.execute("UPDATE actions SET state='failed'")
        self.work.execute("INSERT INTO inputs VALUES('work2',1,'commitment-checkpoint:sample')")
        self.work.commit()
        self.assertEqual(current()['allowedActions'], [])
        self.work.execute("UPDATE works SET provider='feishu',family='frank-control|cancel'")
        self.work.commit()
        self.assertEqual(current()['allowedActions'], [])

    def test_approval_authorizer_forbids_any_form_token_or_unrelated_column_access(self):
        self.populate()
        reads = []

        def authorize(op, table, field, *args):
            if op == sqlite3.SQLITE_READ and table not in ('sqlite_master', 'sqlite_schema'):
                reads.append((table, field))
                if table != 'approval_tasks' or field not in ('ownerActorId', 'ownerAudienceId', 'title', 'status', 'updatedAt', ''):
                    return sqlite3.SQLITE_DENY
            return sqlite3.SQLITE_OK
        with p.snapshot(self.work_path, self.root, self.root) as db:
            db.set_authorizer(authorize)
            result = p.read_approvals(db, (ACTOR, AUDIENCE), NOW)
        self.assertTrue(reads)
        self.assertEqual((result['pendingCount'], result['todayAutoCount']), (1, 1))
        self.assertEqual(len(result['items']), 1)
        self.assertEqual(set(result['items'][0]), {'title'})
        self.assertNotRegex(json.dumps(result, ensure_ascii=False), DENIED)

    def test_missing_damaged_and_unbound_are_not_zero_or_cross_owner(self):
        absent = self.read()
        self.assertEqual(set(absent['sourceStatus'].values()), {'unavailable'})
        self.assertIsNone(absent['approvalSummary']['pendingCount'])
        self.populate()
        self.state.execute("UPDATE metadata SET value='wrong'")
        self.state.commit()
        self.work.execute('ALTER TABLE approval_tasks RENAME COLUMN ownerAudienceId TO unrelated')
        self.work.commit()
        result = self.read()
        self.assertEqual(result['sourceStatus']['commitments'], 'unauthorized')
        self.assertEqual(result['sourceStatus']['approvals'], 'unauthorized')
        self.assertEqual(result['sourceStatus']['works'], 'fresh')
        self.assertFalse(result['approvalSummary']['available'])
        self.assertFalse(any(i['kind'] == 'commitment' for i in result['items']))
        self.assertEqual(set(p.project(self.root, '', AUDIENCE)['sourceStatus'].values()), {'unauthorized'})
        self.work.close()
        self.work_path.write_bytes(b'not a ledger')
        bad = self.read()
        self.assertEqual(bad['sourceStatus']['works'], 'unavailable')
        self.assertIsNone(bad['approvalSummary']['todayAutoCount'])

    def test_auto_summary_uses_beijing_midnight_and_rejects_undated_decisions(self):
        self.populate()
        midnight = (NOW + 8 * 3600000) // 86400000 * 86400000 - 8 * 3600000
        self.work.execute("UPDATE approval_tasks SET updatedAt=? WHERE status='auto_approved'", (midnight,))
        self.work.execute("UPDATE approval_tasks SET updatedAt=? WHERE status='auto_rejected'", (midnight - 1,))
        self.work.commit()
        self.assertEqual(self.read()['approvalSummary']['todayAutoCount'], 1)
        self.work.execute("UPDATE approval_tasks SET updatedAt=NULL WHERE status='auto_approved'")
        self.work.commit()
        result = self.read()
        self.assertEqual(result['sourceStatus']['approvals'], 'unavailable')
        self.assertIsNone(result['approvalSummary']['todayAutoCount'])

    def test_symlinks_fail_closed_and_subprocess_does_not_print_diagnostics(self):
        self.state_path.symlink_to(self.root / 'elsewhere')
        self.work_path.symlink_to(self.root / 'elsewhere')
        result = self.read()
        self.assertEqual(set(result['sourceStatus'].values()), {'unavailable'})
        proc = subprocess.run([sys.executable, '-I', '-B', str(SCRIPT)], input='{"bad": "ou_private" ',
                              capture_output=True, text=True, check=False)
        self.assertNotEqual(proc.returncode, 0)
        self.assertEqual(proc.stderr, '')
        self.assertEqual(json.loads(proc.stdout), {})

    def test_redaction_unsafe_tracking_text_and_encoded_paths(self):
        self.assertNotRegex(p.clean(DIRTY), DENIED)
        self.assertEqual(p.clean('先看 /Users/demo/Work space/test 接着处理'), '先看 〔已隐藏〕 接着处理')
        for value in ['同事原话：RAW_TEXT', 'form_data=RAW_FORM', 'approval_tokens=TOKEN_DATA',
                      '%2FUsers%2Fx%2FRAW_TEXT', 'o\u200bu_private', 'cookie: a=b; c=TOKEN_DATA']:
            self.assertNotRegex(p.clean(value), DENIED)

    def test_commitment_failure_preserves_linked_works_and_escalations(self):
        self.populate()
        # Add a malformed commitment row with an unsafe ref so commitment projection fails.
        self.state.execute(
            "INSERT INTO work_commitments(id,status,title,version,sourceWorkId,updatedAt,createdAt,sourceChannel,scheduleVersion,ownerSource) "
            "VALUES (?,?,?,?,?,?,?,?,?,?)",
            ('bad/ref', 'open', '异常记录', 1, None, NOW, NOW, 'feishu', 1, '{}'),
        )
        self.state.commit()
        result = self.read()
        self.assertEqual(result['sourceStatus']['commitments'], 'unavailable')
        self.assertEqual(result['sourceStatus']['works'], 'fresh')
        self.assertEqual(result['sourceStatus']['escalations'], 'fresh')
        refs = {item['itemRef'] for item in result['items']}
        self.assertIn('wk:work1', refs)
        self.assertIn('esc:E001', refs)
        self.assertIn('wk:work2', refs)
        self.assertIn('esc:E002', refs)

    def test_unavailable_escalations_cannot_downgrade_decision_commitment(self):
        self.populate()
        # Drop owner_escalations so escalations source becomes unavailable.
        self.work.execute('DROP TABLE owner_escalations')
        self.work.commit()
        result = self.read()
        self.assertEqual(result['sourceStatus']['escalations'], 'unavailable')
        self.assertEqual(result['sourceStatus']['commitments'], 'unavailable')
        self.assertFalse(any(i['itemRef'] == 'cm:' + TASK for i in result['items']))

    def test_null_updated_at_marks_source_unavailable_without_emitting_null(self):
        self.populate()
        self.work.execute("UPDATE works SET updatedAt=NULL WHERE id='work2'")
        self.work.commit()
        result = self.read()
        self.assertEqual(result['sourceStatus']['works'], 'unavailable')
        self.assertFalse(any(i['kind'] == 'work' for i in result['items']))
        self.assertTrue(all(isinstance(i['updatedAt'], str) and i['updatedAt'] for i in result['items']))

    def test_production_snapshot_authorizer_blocks_sensitive_columns_and_writes(self):
        self.populate()
        with p.snapshot(self.work_path, self.root, self.root) as db:
            with self.assertRaises(sqlite3.DatabaseError):
                db.execute('SELECT formBody FROM approval_tasks').fetchall()
            with self.assertRaises(sqlite3.DatabaseError):
                db.execute('SELECT token FROM approval_tokens').fetchall()
            with self.assertRaises(sqlite3.DatabaseError):
                db.execute('SELECT replyText FROM peer_followup_receipts').fetchall()
            with self.assertRaises(sqlite3.DatabaseError):
                db.execute("UPDATE works SET state='done'")


    def test_duplicate_commitment_id_preserves_linked_works_and_escalations(self):
        self.populate()
        self.state.execute(
            "INSERT INTO work_commitments(id,status,title,version,sourceWorkId,updatedAt,createdAt,sourceChannel,scheduleVersion,ownerSource) "
            "VALUES (?,?,?,?,?,?,?,?,?,?)",
            (TASK, 'open', '重复记录', 2, 'work1', NOW, NOW, 'feishu', 1, '{}'),
        )
        self.state.commit()
        result = self.read()
        self.assertEqual(result['sourceStatus']['commitments'], 'unavailable')
        self.assertEqual(result['sourceStatus']['works'], 'fresh')
        self.assertEqual(result['sourceStatus']['escalations'], 'fresh')
        refs = {item['itemRef'] for item in result['items']}
        self.assertIn('wk:work1', refs)
        self.assertIn('esc:E001', refs)

    def test_tracking_updated_at_advances_commitment_timestamp_without_masking_null_base(self):
        self.populate()
        self.state.execute('ALTER TABLE work_commitment_tracking ADD COLUMN updatedAt INTEGER')
        newer = NOW + 5000
        self.state.execute(
            'UPDATE work_commitment_tracking SET followState=?, trackingVersion=?, updatedAt=? WHERE commitmentId=?',
            ('parked', 5, newer, TASK),
        )
        self.state.commit()
        result = self.read()
        task = next(i for i in result['items'] if i['itemRef'] == 'cm:' + TASK)
        self.assertEqual(task['versions']['trackingVersion'], 5)
        self.assertEqual(task['updatedAt'], p.iso(newer))
        # A populated tracking.updatedAt must not mask a corrupt NULL work_commitments.updatedAt.
        self.state.execute('UPDATE work_commitments SET updatedAt=NULL WHERE id=?', (TASK,))
        self.state.commit()
        broken = self.read()
        self.assertEqual(broken['sourceStatus']['commitments'], 'unavailable')
        self.assertFalse(any(i['itemRef'] == 'cm:' + TASK for i in broken['items']))


if __name__ == '__main__':
    unittest.main()
