import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import tarfile
import tempfile
import time
import unittest
from datetime import datetime, timezone
from types import SimpleNamespace
from unittest.mock import Mock, patch

BIN = Path(__file__).resolve().parents[1] / 'bin'
runner = runpy.run_path(str(BIN / 'fm-boat-run.py'))
delta = runpy.run_path(str(BIN / 'fm-boat-delta.py'))
Delta = delta['Delta']
Failure = runner['Failure']
git = runner['git']


class Slot:
    def __init__(self):
        self.held = False
        self.taken = 0

    def acquire(self, deadline):
        assert not self.held
        self.held = True
        self.taken += 1

    def drop_archive(self):
        assert self.held

    def release(self):
        assert self.held
        self.held = False


class Boat:
    def __init__(self, root):
        self.root = root
        self.slot = Slot()
        self.account = SimpleNamespace(environment='')
        self.corrupt = self.cleanup_error = self.transfer_error = False
        self.sends = []
        self.commands = []

    def upload(self, vm, directory, timeout):
        assert self.slot.held
        self.sends.append(directory)
        if self.transfer_error and len(self.sends) == 1:
            raise Failure('failed transfer')
        self.root.mkdir(exist_ok=True)
        path = self.root / 'source.tar.gz'
        shutil.copyfile(directory / path.name, path)
        if self.corrupt and len(self.sends) == 1:
            path.write_bytes(b'wrong')

    def command(self, vm, argv, **kwargs):
        assert not self.slot.held
        self.commands.append(argv[2])
        if self.cleanup_error and argv[2] == delta['CLEAN']:
            raise Failure('cleanup failed')
        result = subprocess.run(argv, capture_output=True)
        if result.returncode:
            raise Failure(result.stderr.decode())
        return result.stdout


class DeltaTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        self.root = self.home / 'core'
        self.root.mkdir()
        self.remote = self.home / 'vm'
        self.remote.mkdir()
        self.job = self.remote / 'fm-job'
        self.base = self.remote / '.heavy-run-base.git'
        self.upload = self.home / 'full'
        self.short = self.home / 'delta'
        self.short.mkdir()
        self.upload.mkdir()
        self.archive = self.upload / 'source.tar.gz'
        git(self.root, 'init', '-q', '-b', 'main')
        self.public_file = '.github/scripts/workforce/pgdg-ACCC4CF8.asc'
        (self.root / self.public_file).parent.mkdir(parents=True)
        (self.root / self.public_file).write_bytes(b'public fixture')
        (self.root / 'large').write_bytes(os.urandom(100000))
        (self.root / 'remove').write_text('gone')
        (self.root / 'edit').write_text('original')
        (self.root / '.gitignore').write_text('ignored\n')
        git(self.root, 'add', '.')
        git(self.root, '-c', 'user.name=test', '-c', 'user.email=test@example.org', 'commit', '-qm', 'base')
        git(self.root, 'update-ref', 'refs/remotes/origin/main', 'HEAD')
        git(self.root, 'clone', '--bare', '-q', '.', str(self.base))
        head = git(self.root, 'rev-parse', 'HEAD').decode().strip()
        stamp = datetime.now(timezone.utc).isoformat()
        self.row = dict(main=head, commit=head, name=f'heavy-run-{head[:12]}-{head[:12]}-pnpm',
                        snapshotId='id', sourceSandboxId='source', createdAt=stamp, recordedAt=stamp)
        self.boat = Boat(self.job)
        self.boat.call = lambda *a, **kw: dict(named=[self.row])
        self.boat.records = [self.row]
        def bridge(home, repo, **request):
            if 'names' in request:
                return [name for name in request['names'] if name.endswith('.asc')]
            if 'listing' in request:
                return request['listing']['named']
            return self.boat.records

        mock = patch.dict(Delta.__init__.__globals__, heavy_run=bridge)
        mock.start()
        self.addCleanup(mock.stop)
        path = runner['REMOTE_ROOT']
        mock = patch.dict(runner['prepare_source'].__globals__, REMOTE_ROOT=str(self.job),
                          SYNTHETIC_GIT=runner['SYNTHETIC_GIT'].replace(path, str(self.job)))
        mock.start()
        self.addCleanup(mock.stop)

    def build(self, dirty=False):
        inputs = []
        if dirty:
            (self.root / 'edit').write_text('changed')
            (self.root / 'large').chmod(0o755)
            (self.root / 'remove').unlink()
            (self.root / 'ignored').write_text('explicit')
            (self.root / 'link').symlink_to('large')
            (self.root / 'secrets').mkdir()
            (self.root / 'secrets/filtered').write_text('excluded fixture')
            git(self.root, 'add', 'link', 'secrets/filtered')
            inputs = ['ignored']
        _, self.digest, _ = runner['source'](self.root, inputs, self.archive, set())
        self.delta = Delta(self.home, self.root, git, self.archive, self.short)
        self.assertTrue(self.delta.select(self.boat))

    def send(self, use_delta=True, ttl=2000):
        args = SimpleNamespace(timeout=30, history_depth=None, history_input=None, swap_gib=0)
        job = dict(vm_id='vm', hard_expires=time.time() + ttl, expires=time.time() + ttl + 180)
        runner['prepare_source'](self.boat, job, args, self.upload, self.digest, 300, False,
                                 self.boat.slot, self.delta if use_delta else None)
        self.assertFalse(self.boat.slot.held)
        return git(self.job / 'source', 'rev-parse', 'HEAD^{tree}')

    def compare(self, dirty):
        self.build(dirty)
        for n in ('node_modules', '.cache', '.local/share/pnpm/store', '.local/share/heavy-run/corepack', 'heavy-run-warm', 'push'):
            (self.remote / n).mkdir(parents=True)
        tree = self.send()
        self.assertEqual(self.boat.sends, [self.short])
        self.assertEqual(list(self.remote.rglob('node_modules')), [])
        for n in ('.heavy-run-base.git', '.cache', '.local/share/pnpm/store', '.local/share/heavy-run/corepack', 'heavy-run-warm', 'push'):
            self.assertFalse((self.remote / n).exists())
        if dirty:
            src = self.job / 'source'
            self.assertEqual((src / 'edit').read_text(), 'changed')
            self.assertFalse((src / 'remove').exists())
            self.assertTrue(os.access(src / 'large', os.X_OK))
            self.assertEqual(os.readlink(src / 'link'), 'large')
            self.assertEqual((src / 'ignored').read_text(), 'explicit')
            self.assertFalse((src / 'secrets').exists())
        shutil.rmtree(self.job)
        self.assertEqual(self.send(False), tree)

    def test_clean(self):
        self.compare(False)

    def test_dirty(self):
        self.compare(True)

    def fallback(self, kind):
        self.send()
        self.assertEqual(self.delta.result['delta_failure_kind'], kind)
        self.assertEqual(self.boat.sends, [self.short, self.upload])
        self.assertEqual(self.boat.slot.taken, 2)
        self.assertFalse(self.base.exists())
        self.assertEqual(self.boat.commands[-1], runner['prepare_source'].__globals__['SYNTHETIC_GIT'])

    def test_corruption(self):
        self.build()
        self.boat.corrupt = True
        self.fallback('delta-check')

    def test_transfer(self):
        self.build()
        self.boat.transfer_error = True
        self.fallback('transfer')

    def test_tree_mismatch(self):
        self.build()
        self.delta.tree = '0' * 64
        self.fallback('tree-check')

    def test_swapped_base(self):
        self.build()
        self.delta.row['commit'] = '0' * 40
        self.fallback('base-check')

    def test_cleanup_failure(self):
        self.build()
        self.boat.cleanup_error = True
        with self.assertRaisesRegex(runner['RestartFullUpload'], 'cleanup'):
            self.send()
        self.assertEqual(self.boat.commands[-1], delta['CLEAN'])

    def test_timeout(self):
        self.build()
        self.boat.corrupt = True
        with self.assertRaisesRegex(runner['RestartFullUpload'], 'insufficient-ttl'):
            self.send(ttl=200)
        self.assertEqual(len(self.boat.sends), 1)

    def test_transfer_timeout_requires_fresh_machine(self):
        self.build()
        self.boat.upload = Mock(side_effect=runner['UploadTimedOut']('timeout'))
        with self.assertRaisesRegex(runner['RestartFullUpload'], 'transfer-timeout'):
            self.send()
        self.assertFalse(self.boat.slot.held)
        self.assertEqual(self.boat.commands, [])
        self.assertEqual(self.delta.result['delta_failure_kind'], 'transfer-timeout')

    def test_fallback_slot_timeout(self):
        self.build()
        self.boat.transfer_error = True
        acquire = self.boat.slot.acquire

        def wait(deadline):
            if self.boat.sends:
                raise runner['UploadSlotTimeout']('expired')
            acquire(deadline)

        self.boat.slot.acquire = wait
        with self.assertRaisesRegex(runner['RestartFullUpload'], 'slot-timeout'):
            self.send()
        self.assertFalse(self.boat.slot.held)

    def retry(self, fail_full):
        boat = self.boat
        boat.state = self.home / 'state/boat-offload'
        (boat.state / 'jobs').mkdir(parents=True)
        boat.account.types = ('large',)
        boat.account.key_file = self.home / 'unused'
        args = SimpleNamespace(worktree=self.root, output=self.home / 'out', secret_file=None,
                               reuse_only=False, history_depth=None, history_input=None, swap_gib=0,
                               type='large', upload_priority='preflight', boat_account=None,
                               artifact=[], input=[], timeout=30, command=['true'])
        events = []
        command = boat.command
        upload = boat.upload

        def build(home, root, archive, directory, result):
            candidate = Delta(home, root, git, archive, directory)
            candidate.result = result
            return candidate

        def admit(eligible, job, record, candidate):
            self.assertTrue(boat.slot.held)
            if not events:
                self.assertTrue(candidate.select(boat))
                job.update(vm_id='first', hard_expires=time.time() + 100)
            else:
                self.assertEqual(events, ['first', 'deleted-first'])
                self.assertIsNone(candidate)
                job.update(vm_id='second')
            job.update(create_started=True)
            events.append(job['vm_id'])
            return boat

        def cleanup(job, record):
            events.append('deleted-' + job['vm_id'])
            job['cleanup'] = 'deleted'

        def send(vm, directory, timeout):
            self.assertTrue(boat.slot.held)
            if vm == 'first':
                raise Failure('private transfer detail')
            self.assertEqual(directory, args.output / 'upload')
            if fail_full:
                raise Failure('full upload failed')
            upload(vm, directory, timeout)

        def execute(vm, argv, **kwargs):
            if 'capture_path' in kwargs:
                events.append('execute-' + vm)
                return b''
            if argv[0] == 'cat':
                return b'0'
            return command(vm, argv, **kwargs)

        boat.cleanup, boat.command, boat.upload = cleanup, execute, send
        with patch.dict(os.environ, HEAVY_RUN_UPLOAD_GATE_DIR=str(self.home / 'gate'),
                        HEAVY_RUN_UPLOAD_SLOTS='1'), patch('signal.signal'):
            boat.slot = runner['UploadSlot']('preflight', 'core')
            with patch.dict(runner['run'].__globals__, UploadSlot=Mock(return_value=boat.slot),
                            check_start=Mock(), execution_owner=Mock(return_value=None),
                            delta_home=Mock(return_value=self.home), build_delta=build, admit=admit):
                runner['run'](args, [boat])
        result = json.loads((args.output / 'result.json').read_text())
        self.assertNotIn('private transfer detail', str(result))
        self.assertEqual(result['creates'], 2)
        self.assertEqual(result['delta_failure_kind'], 'transfer')
        self.assertEqual(result['delta_restart_reason'], 'insufficient-ttl')
        self.assertEqual(result['upload_mode'], 'full')
        self.assertEqual(result['adapter_exit'] == 0, not fail_full)
        expected = ['first', 'deleted-first', 'second']
        if not fail_full:
            expected.append('execute-second')
        self.assertEqual(events, expected + ['deleted-second'])

    def test_restart_full(self):
        self.retry(False)

    def test_restart_only_once(self):
        self.retry(True)

    def test_recheck(self):
        self.build()
        for listing in ({}, {'named': []}, {'named': [dict(self.row, snapshotId='other')]}):
            self.boat.call = lambda *a, **kw: listing
            self.assertFalse(self.delta.select(self.boat))
        self.boat.account.environment = 'custom'
        self.assertFalse(self.delta.select(self.boat))
        for field in ('createdAt', 'recordedAt'):
            for offset in (-49 * 3600, 60):
                stamp = datetime.fromtimestamp(time.time() + offset, timezone.utc).isoformat()
                self.assertFalse(delta['fresh'](dict(self.row, **{field: stamp}), time.time()))

    def test_no_base(self):
        self.boat.records = []
        with self.assertRaisesRegex(ValueError, 'no recent'):
            self.build()

    def test_rollout_modes(self):
        with patch.object(runner['pwd'], 'getpwuid', return_value=SimpleNamespace(pw_dir=str(self.home))):
            for mode in ('', '0', 'yes', 'other', '1'):
                for priority in ('other', 'preflight', 'push', 'live-fix'):
                    with self.subTest(mode=mode, priority=priority), patch.dict(os.environ, FM_BOAT_DELTA=mode):
                        enabled = mode == '1' or mode == priority == 'other'
                        probe = Mock(wraps=git)
                        with patch.dict(runner['delta_home'].__globals__, git=probe):
                            setting, source = runner['delta_setting'](self.home)
                            self.assertEqual(source, 'environment')
                            home = runner['delta_home'](self.root, True, False, priority, dict(delta_setting=setting))
                        self.assertEqual(home, self.home if enabled else None)
                        self.assertEqual(probe.called, enabled)

    def test_file_switch(self):
        path = self.home / 'config/boat-delta'
        path.parent.mkdir()
        with patch.dict(os.environ):
            os.environ.pop('FM_BOAT_DELTA', None)
            self.assertEqual(runner['delta_setting'](self.home), ('0', 'default'))
            for data, setting in [(b'1', '1'), (b'other\n', 'other'), (b'1\r\n', '1'), (b'', '0'),
                                  (b'0', '0'), (b' OTHER ', '0'), (b'1\nother', '0'), (b'1\n\n', '0'),
                                  (b'other ', '0'), (b'other\nmore', '0'), (b'\xff', '0')]:
                with self.subTest(data=data):
                    path.write_bytes(data)
                    self.assertEqual(runner['delta_setting'](self.home), (setting, 'file'))
            with patch('os.open', side_effect=PermissionError):
                self.assertEqual(runner['delta_setting'](self.home), ('0', 'default'))
            path.unlink()
            os.mkfifo(path)
            self.assertEqual(runner['delta_setting'](self.home), ('0', 'default'))

    def test_variable_prevents_file_read(self):
        for raw, expected in [('', '0'), ('0', '0'), ('unknown', '0'), ('1', '1'), ('other', 'other')]:
            with patch.dict(os.environ, FM_BOAT_DELTA=raw), patch('os.open', side_effect=AssertionError):
                self.assertEqual(runner['delta_setting'](self.home), (expected, 'environment'))

    def test_ineligible_runs(self):
        with patch.dict(os.environ, FM_BOAT_DELTA='1'):
            for root, prebuild, reuse_only in ((self.root, False, False), (self.root, True, True),
                                               (self.remote, True, False)):
                result = dict(delta_setting='1')
                self.assertIsNone(runner['delta_home'](root, prebuild, reuse_only, 'other', result))
                self.assertEqual(result['upload_mode'], 'full')
                self.assertTrue(result['upload_fallback_reason'])
        self.assertEqual(runner['select_delta'](self.boat, None, {}), [])

    def test_refused_name_travels_verbatim_without_base_object(self):
        self.install_bridge()
        oid = git(self.root, 'rev-parse', 'HEAD:' + self.public_file).decode().strip()
        (self.base / 'objects' / oid[:2] / oid[2:]).unlink()
        with patch.dict(Delta.__init__.__globals__, heavy_run=delta['heavy_run']):
            self.build()
            checks = runner['check_snapshots']([self.boat], self.delta)
            runner['select_delta'](self.boat, self.delta, checks)
        original = self.archive.read_bytes()
        tree = self.send()
        self.assertEqual(self.boat.sends, [self.short])
        self.assertEqual(self.delta.result['upload_mode'], 'delta')
        self.assertEqual(self.delta.result['delta_inline_name_count'], 1)
        self.assertNotIn('upload_fallback_reason', self.delta.result)
        with tarfile.open(self.archive) as packed:
            self.assertIn(self.public_file, packed.getnames())
            for member in packed:
                self.assertEqual((self.job / 'source' / member.name).read_bytes(), packed.extractfile(member).read())
        self.assertEqual(self.archive.read_bytes(), original)
        shutil.rmtree(self.job)
        self.assertEqual(self.send(False), tree)

    def test_content_refusal_preserves_full_archive(self):
        self.install_bridge()
        (self.root / self.public_file).write_bytes(b'fixture')
        runner['source'](self.root, [], self.archive, set())
        original = self.archive.read_bytes()
        result = {}
        with patch('runpy.run_path', return_value=delta), patch.dict(
                Delta.__init__.__globals__, heavy_run=delta['heavy_run']):
            self.assertIsNone(runner['build_delta'](self.home, self.root, self.archive, self.short, result))
        self.assertEqual(result['upload_mode'], 'full')
        self.assertIn('content', result['upload_fallback_reason'])
        self.assertEqual(self.archive.read_bytes(), original)

    def test_unreadable_registry(self):
        for exc in (OSError(), ValueError(), subprocess.TimeoutExpired('listing', 1)):
            with patch('runpy.run_path', side_effect=exc):
                self.assertIsNone(runner['build_delta'](self.home, self.root, self.archive, self.short, {}))

    def test_base_environment_and_recheck_failure(self):
        self.build()
        registry = self.home / '.local/state/heavy-run/bases.json'
        registry.parent.mkdir(parents=True)
        registry.write_text('[]')
        self.boat.account.environment = 'base'
        checks = runner['check_snapshots']([self.boat], self.delta)
        self.assertFalse(self.delta.selected)
        self.assertEqual(runner['select_delta'](self.boat, self.delta, checks), ['--from', self.row['name']])
        self.assertEqual(self.delta.result['upload_mode'], 'delta')
        checks = runner['check_snapshots']([self.boat], self.delta)
        registry.unlink()
        self.assertEqual(runner['select_delta'](self.boat, self.delta, checks), [])
        self.assertIn('registry changed', self.delta.result['upload_fallback_reason'])
        registry.write_text('[]')
        self.boat.call = Mock(side_effect=Failure('listing unavailable'))
        checks = runner['check_snapshots']([self.boat], self.delta)
        self.assertEqual(runner['select_delta'](self.boat, self.delta, checks), [])
        self.assertFalse(self.delta.selected)
        self.assertEqual(self.delta.result['upload_fallback_reason'], 'snapshot recheck failed')
        self.send()
        self.assertEqual(self.boat.sends, [self.upload])

    def test_invalid_record(self):
        for field in self.row:
            self.assertFalse(delta['fresh'](dict(self.row, **{field: ''}), time.time()))
        self.assertFalse(delta['fresh'](dict(self.row, name='heavy-run-other'), time.time()))

    def test_missing_objects(self):
        self.build()
        shutil.rmtree(self.base)
        self.fallback('restore')

    def test_no_matching_members(self):
        self.build()
        with self.assertRaisesRegex(ValueError, 'no usable'):
            delta['pack'](self.archive, self.short / 'other', {}, set(), lambda names: [])

    def test_delta_too_large(self):
        self.build()
        def larger(archive, path, blobs, published, inline_names):
            shutil.copyfile(archive, path)
            return '', 0, []
        with patch.dict(Delta.__init__.__globals__, pack=larger):
            with self.assertRaisesRegex(ValueError, 'no smaller'):
                Delta(self.home, self.root, git, self.archive, self.short)

    def test_changed_record_during_pack(self):
        self.build()
        with patch.dict(Delta.__init__.__globals__, heavy_run=Mock(side_effect=[[self.row], [], []])):
            with self.assertRaisesRegex(ValueError, 'changed during packing'):
                Delta(self.home, self.root, git, self.archive, self.short)

    def install_bridge(self):
        registry = self.home / '.local/state/heavy-run/bases.json'
        registry.parent.mkdir(parents=True)
        repo = str(self.root / '.git')
        registry.write_text(json.dumps([dict(self.row, repo=repo)]))
        registry.chmod(0o600)
        launcher = self.home / '.local/share/heavy-run/heavy-run'
        pin = launcher.parent / 'pin-local'
        lib = pin / 'tools/heavy-run/lib'
        lib.mkdir(parents=True)
        node = self.home / '.local/bin/node'
        node.parent.mkdir(parents=True)
        node.symlink_to(shutil.which('node'))
        (lib / 'backends.js').write_text("""
exports.readRecord = () => JSON.parse(require('fs').readFileSync(process.env.HOME + '/.local/state/heavy-run/bases.json'));
exports.savedBases = (listing, rows) => rows.filter(r => JSON.parse(listing).named.some(s => s.snapshotId === r.snapshotId));
""")
        (lib / 'screen.js').write_text("""
exports.nameReason = name => name.endsWith('.asc');
exports.contentReason = data => data === 'fixture';
exports.SCAN_LIMIT = 100;
""")
        git(pin, 'init', '-q')
        git(pin, 'add', '.')
        git(pin, '-c', 'user.name=test', '-c', 'user.email=test@example.org', 'commit', '-qm', 'fixture')
        commit = git(pin, 'rev-parse', 'HEAD').decode().strip()
        launcher.write_text(f'pin={pin}\ntest "$(/usr/bin/git -C "$pin" rev-parse HEAD)" = {commit}\n')
        return registry

    def test_installed_bridge(self):
        registry = self.install_bridge()
        repo = str(self.root / '.git')
        read = delta['heavy_run']
        self.assertEqual(read(self.home, repo), [self.row])
        self.assertEqual(read(self.home, repo, listing=dict(named=[self.row])), [self.row])
        self.assertEqual(read(self.home, repo, listing=dict(named=[self.row, self.row])), [])
        self.assertEqual(read(self.home, repo, listing=dict(named=[])), [])
        self.assertEqual(read(self.home, 'other'), [])
        self.assertEqual(read(self.home, repo, names=[self.public_file, 'new']), [self.public_file])
        with self.assertRaises(subprocess.CalledProcessError) as failure:
            read(self.home, repo, changes=['Zml4dHVyZQ=='])
        self.assertEqual(failure.exception.returncode, 3)
        registry.chmod(0o666)
        with self.assertRaisesRegex(ValueError, 'untrusted'):
            read(self.home, repo)

    def test_non_core(self):
        with self.assertRaisesRegex(ValueError, 'not a core'):
            Delta(self.remote, self.root, git, self.archive, self.short)


if __name__ == '__main__':
    unittest.main(verbosity=2)
