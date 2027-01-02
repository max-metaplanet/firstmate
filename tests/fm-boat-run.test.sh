#!/usr/bin/env bash
# Boat offload lifecycle, clean source transfer, failure/fallback boundaries,
# explicit artifacts, provider budgets, interrupts, lost responses and reaping.
set -euo pipefail
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
CASE_ROOT=$(fm_test_tmproot fm-boat-run)
export CASE_ROOT
python3 - "$ROOT" "$@" <<'PY'
import datetime
import fcntl
import hashlib
import json
import os
import random
import re
from decimal import Decimal
import runpy
from pathlib import Path
import signal
import stat
import shlex
import shutil
import subprocess
import sys
import tarfile
import time

repo = Path(sys.argv[1])
base = Path(os.environ['CASE_ROOT'])
fixture = repo / 'tests/fixtures/boat-cli.py'

def python39():
    system_python = '/usr/bin/python3'
    if shutil.which(system_python):
        version_probe = subprocess.run(
            [system_python, '-c',
             'import sys; sys.exit(sys.version_info[:2] != (3, 9))'],
            capture_output=True)
        if version_probe.returncode == 0:
            return system_python
    found = shutil.which('python3.9')
    if found:
        return found
    raise RuntimeError('Python 3.9 is required for the boat import probe')

import_probe = subprocess.run(
    [python39(), '-c',
     'import importlib.util, sys\n'
     'assert sys.version_info[:2] == (3, 9), sys.version\n'
     'from decimal import Decimal\n'
     'from pathlib import Path\n'
     'spec = importlib.util.spec_from_file_location("fm_boat_run", sys.argv[1])\n'
     'module = importlib.util.module_from_spec(spec)\n'
     'sys.modules[spec.name] = module\n'
     'spec.loader.exec_module(module)\n'
     'plain = module.Account(Path("/no/such/boat-key"))\n'
     'assert plain.paid_daily_usd is None and plain.types == ("default",)\n'
     'priced = module.Account(Path("/no/such/boat-key"), paid_daily_usd=Decimal("1.25"))\n'
     'assert priced.paid_daily_usd == Decimal("1.25")\n'
     'print(sys.version.split()[0])\n',
     str(repo / 'bin/fm-boat-run.py')],
    capture_output=True, text=True)
assert import_probe.returncode == 0, import_probe.stderr
print('ok - boat adapter imports and builds unpaid and priced accounts on '
      + import_probe.stdout.strip())

def git(root, *args):
    return subprocess.run(['git', '-C', str(root), *args], check=True,
                          capture_output=True)

def case(name, settings=None, clean_history=False):
    p = base / name
    p.mkdir()
    work = p / 'work'
    work.mkdir()
    git(work, 'init', '-q')
    git(work, 'config', 'user.name', 'Fixture')
    git(work, 'config', 'user.email', 'fixture@example.invalid')
    (work / 'tracked.txt').write_text('committed\n')
    (work / 'deleted.txt').write_text('delete me\n')
    if not clean_history:
        (work / '.env').write_text('never upload\n')
        (work / '.npmrc').write_text('token=never upload\n')
    git(work, 'add', '.')
    git(work, 'commit', '-qm', 'fixture')
    (work / 'tracked.txt').write_text('working edit\n')
    (work / 'deleted.txt').unlink()
    (work / 'input.txt').write_text('extra\n')
    (work / 'unselected.txt').write_text('not requested\n')
    state = p / 'home/state/boat-offload'
    (state / 'jobs').mkdir(parents=True)
    (state / 'fixture.json').write_text(json.dumps(settings or {}))
    wrapper = p / 'boat'
    wrapper.write_text('#!/bin/sh\nexec python3 ' + shlex.quote(str(fixture)) + ' ' +
                       shlex.quote(str(state)) + ' "$@"\n')
    wrapper.chmod(0o755)
    user = p / 'user'
    (user / '.config/boat').mkdir(parents=True)
    (user / '.config/boat/api-key').write_text('boat_fixture_secret')
    env = dict(os.environ, HOME=str(user), FM_HOME=str(p / 'home'),
               FM_BOAT_BIN=str(wrapper), DEV_SECRET='host-only',
               NODE_OPTIONS='--require=/should/not/travel.js')
    env.pop('FM_BOAT_EARLY_SLOT', None)
    env.pop('FM_BOAT_DELTA', None)
    env.pop('FM_BOAT_REUSE_ONLY', None)
    env.pop('FM_BOAT_UPLOAD_PRIORITY', None)
    # Older retention cases test the seven-day sweep of a kept archive; the shed cases turn this off.
    env.update(FM_TEST_SEAM='1', FM_BOAT_TEST_KEEP_ARCHIVE='1')
    # A private gate per case; only the upload-gate cases exercise the limit.
    env.update(HEAVY_RUN_UPLOAD_GATE_DIR=str(p / 'upload-gate'), HEAVY_RUN_UPLOAD_SLOTS='64')
    return p, state, env

def launch(p, env, command='exit 0', options=(), wait=True):
    argv = ['bash', str(repo / 'bin/fm-boat-run.sh'), 'run',
            '--worktree', str(p / 'work'), '--output', str(p / 'output'),
            *options, '--', 'bash', '-c', command]
    if wait:
        return subprocess.run(argv, env=env, capture_output=True, timeout=30)
    return subprocess.Popen(argv, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

def result(p):
    return json.loads((p / 'output/result.json').read_text())

def empty(state):
    assert json.loads((state / 'fake-vms.json').read_text()) == []
    assert all(json.loads(p.read_text())['cleanup'] == 'deleted' for p in (state / 'jobs').glob('*.json'))

def reap(env):
    return subprocess.run(['bash', str(repo / 'bin/fm-boat-run.sh'), 'reap'],
                          env=env, capture_output=True, timeout=20)

def managed(p, env, task='reuse-task', generation='generation-1'):
    (p / 'home/state' / (task + '.meta')).write_text(
        'endpoint_task_id=' + task + '\nkind=ship\nspawn_gen=' + generation +
        '\nworktree=' + str(p / 'work') + '\n')
    return dict(env, FM_TASK_ID=task, FM_TASK_GENERATION=generation)

def next_run(p, env, command='exit 0', options=(), wait=True):
    output = p / 'output'
    if output.exists():
        output.rename(p / ('output-' + str(len(list(p.glob('output*'))))))
    return launch(p, env, command, options, wait)

def cleanup_task(env, task='reuse-task', generation='generation-1'):
    return subprocess.run(['bash', str(repo / 'bin/fm-boat-run.sh'), 'cleanup-task',
                           '--task', task, '--generation', generation],
                          env=env, capture_output=True, timeout=20)

def bookkeeping_holders(record):
    lockfile = record.parent.parent / (record.stem + '.lock')
    identity = lockfile.stat()
    holders = []
    for line in Path('/proc/locks').read_text().splitlines():
        fields = line.split()
        if '->' in fields:
            continue
        major, minor, inode = fields[5].split(':')
        if (int(major, 16), int(minor, 16), int(inode)) != (
                os.major(identity.st_dev), os.minor(identity.st_dev), identity.st_ino):
            continue
        process = Path('/proc') / fields[4]
        try:
            command = (process / 'cmdline').read_bytes().split(b'\0')
        except FileNotFoundError:
            continue
        expected = os.fsencode(repo / 'bin/fm-boat-run.py')
        assert command[1:5] == [expected, b'expire', b'--lease', record.stem.encode()] or (
            command[1:3] == [expected, b'reap']), ('unexpected fixture lock holder', fields[4], command)
        matching_fds = []
        try:
            descriptors = list((process / 'fd').iterdir())
        except FileNotFoundError:
            continue
        for fd in descriptors:
            try:
                target = fd.stat()
                if (target.st_dev, target.st_ino) == (identity.st_dev, identity.st_ino):
                    matching_fds.append((process / 'fdinfo' / fd.name).read_text())
            except FileNotFoundError:
                pass
        if not matching_fds:
            continue
        holders.append(dict(pid=int(fields[4]), kernel=line, fds=matching_fds))
    return holders


def wait_for_expiry_cleanup(record):
    lockfile = record.parent.parent / (record.stem + '.lock')
    seen = []
    for _ in range(200):
        seen.extend(bookkeeping_holders(record))
        with lockfile.open('r') as handle:
            try:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                pass
            else:
                assert json.loads(record.read_text())['cleanup'] == 'deleted'
                (record.parent.parent / 'expiry-holder-proof.json').write_text(json.dumps(seen))
                return
        time.sleep(.1)
    raise AssertionError('identified fixture expiry holder did not finish cleanup')


def creates(state):
    return sum(json.loads(line)[0] == 'new' for line in (state / 'calls.jsonl').read_text().splitlines())

HEAVY_GATE = r'''
# Python port of heavy-run's uploadGate (mp-ai tools/heavy-run/lib/gate.js).
import os, re, secrets, shutil, sys, time
from pathlib import Path
gate, rank, hold, marks = Path(sys.argv[1]), sys.argv[2], float(sys.argv[3]), Path(sys.argv[4])
TICKET = re.compile(r'([012])-(\d{15})-(\d+)-[0-9a-f]{8}')
slots = int(os.environ.get('HEAVY_RUN_UPLOAD_SLOTS', '2'))
def alive(pid):
    try:
        os.kill(pid, 0)
    except PermissionError:
        return True
    except ProcessLookupError:
        return False
    return True
def lock_dead(lock):
    try:
        if time.time() - lock.stat().st_mtime > 30:
            return True
        owner = (lock / 'owner').read_text()
    except OSError:
        return False
    return bool(owner) and not alive(int(owner.split(' ')[0]))
def locked(work):
    lock, token = gate / 'lock', f'{os.getpid()} {secrets.token_hex(8)}'
    while True:
        try:
            lock.mkdir()
            (lock / 'owner').write_text(token)
            break
        except FileExistsError:
            if lock_dead(lock):
                aside = gate / ('lock.stale-' + secrets.token_hex(4))
                try:
                    lock.rename(aside)
                    if not lock_dead(aside):
                        aside.rename(lock)
                except OSError:
                    pass
                continue
            time.sleep(0.005)
    try:
        return work()
    finally:
        try:
            if (lock / 'owner').read_text() == token:
                shutil.rmtree(lock, ignore_errors=True)
        except OSError:
            pass
def write(path, text):
    staged = path.with_name(path.name + '.' + secrets.token_hex(4) + '.tmp')
    staged.write_text(text)
    os.replace(staged, path)
gate.mkdir(parents=True, exist_ok=True)
name = f'{rank}-{int(time.time() * 1000):015d}-{os.getpid()}-{secrets.token_hex(4)}'
mine = gate / name
write(mine, str(os.getpid()))
def attempt():
    if not mine.exists():
        write(mine, str(os.getpid()))
    now, live = time.time() * 1000, []
    for entry in os.listdir(gate):
        if entry.startswith('lock.stale-'):
            shutil.rmtree(gate / entry, ignore_errors=True)
            continue
        match = TICKET.fullmatch(entry)
        if not match:
            continue
        try:
            text, modified = (gate / entry).read_text(), (gate / entry).stat().st_mtime * 1000
        except OSError:
            continue
        held = text.endswith('held')
        if entry != name and (not alive(int(match[3])) or (not held and now - modified > 60000)):
            (gate / entry).unlink(missing_ok=True)
            continue
        try:
            if held and now - float(text.split(' ')[1]) > 20 * 60000:
                continue
        except ValueError:
            pass
        live.append((entry, held))
    live.sort()
    waiting = [entry for entry, held in live if not held]
    place = waiting.index(name) if name in waiting else -1
    if place != -1 and place < slots - sum(held for _, held in live):
        write(mine, f'{os.getpid()} {int(time.time() * 1000)} held')
        return True
    os.utime(mine)
    return False
while not locked(attempt):
    time.sleep(0.2)
(marks / ('heavy-' + str(os.getpid()))).write_text('heavy')
time.sleep(hold)
(marks / ('heavy-' + str(os.getpid()))).unlink()
mine.unlink()
'''


def upload_slot_cases():
    import contextlib
    import io
    import importlib.util
    import threading
    spec = importlib.util.spec_from_file_location('fm_boat_run_gate', repo / 'bin/fm-boat-run.py')
    adapter = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = adapter
    spec.loader.exec_module(adapter)
    heavy_script = base / 'heavy-gate.py'
    heavy_script.write_text(HEAVY_GATE)
    children = []

    def gate_world(name, slots):
        world = base / ('gate-' + name)
        (world / 'marks').mkdir(parents=True)
        return world, world / 'gate', world / 'marks', dict(
            HEAVY_RUN_UPLOAD_GATE_DIR=str(world / 'gate'), HEAVY_RUN_UPLOAD_SLOTS=str(slots))

    def direct(world, label, gate_env, seconds=0, priority=None, extra=None, settings=None):
        p, state, env = case('gate-' + world.name + '-' + label, {
            'upload_marks': str(world / 'marks'), 'upload_label': label, 'upload_seconds': seconds,
            **(settings or {})})
        env.update(gate_env, **(extra or {}))
        if priority:
            env['FM_BOAT_UPLOAD_PRIORITY'] = priority
        argv = ['bash', str(repo / 'bin/fm-boat-run.sh'), 'run', '--worktree', str(p / 'work'),
                '--output', str(p / 'output'), '--', 'bash', '-c', 'exit 0']
        log = (p / 'stderr.log').open('wb')
        child = subprocess.Popen(argv, env=env, stdout=subprocess.DEVNULL, stderr=log)
        children.append(child)
        return p, child

    def heavy(world, gate_env, rank, hold):
        child = subprocess.Popen([sys.executable, str(heavy_script), str(world / 'gate'), str(rank),
                                  str(hold), str(world / 'marks')], env=dict(os.environ, **gate_env))
        children.append(child)
        return child

    def tickets(gate):
        return sorted(t for t in os.listdir(gate) if adapter.UPLOAD_TICKET.fullmatch(t)) if gate.exists() else []

    def until(check, seconds=40, what='condition'):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            if check():
                return
            time.sleep(.05)
        raise AssertionError('timed out waiting for ' + what)

    def held(gate):
        count = 0
        for name in tickets(gate):
            with contextlib.suppress(FileNotFoundError):
                count += (gate / name).read_text().endswith('held')
        return count

    class Peak:
        def __init__(self, gate, marks):
            self.gate, self.marks, self.held, self.uploads = gate, marks, 0, 0
            self.done = threading.Event()
            self.thread = threading.Thread(target=self.watch, daemon=True)
            self.thread.start()

        def watch(self):
            while not self.done.is_set():
                self.held = max(self.held, held(self.gate))
                self.uploads = max(self.uploads, sum(
                    1 for m in os.listdir(self.marks) if m.startswith(('direct-', 'heavy-'))))
                time.sleep(.01)

        def stop(self):
            self.done.set()
            self.thread.join()
            return self.held, self.uploads

    def finished(child, seconds=60):
        return child.wait(timeout=seconds)

    def ticket(gate, pid, start, label, rank='0', held_at=None):
        gate.mkdir(parents=True, exist_ok=True)
        now = int(time.time() * 1000)
        path = gate / f'{rank}-{now:015d}-{pid}-0badc0de'
        path.write_text(f'{pid} {held_at or now} {start} {label} held')
        return path

    def sleeper():
        child = subprocess.Popen(['sleep', '120'])
        children.append(child)
        return child, adapter.process_info([child.pid])[child.pid][1]

    def archives(gate):
        return sorted(m for m in os.listdir(gate) if m.startswith('archive-')) if gate.exists() else []

    def capped(gate):
        return sorted(m for m in os.listdir(gate) if m.startswith('capped-')) if gate.exists() else []

    def built(gate, count):
        owner, start = sleeper()
        gate.mkdir()
        for i in range(count):
            (gate / f'archive-{owner.pid}-0000000{i}').write_text(f'{owner.pid} {start} built archive')
        return owner

    def provider_calls(state):
        path = state / 'calls.jsonl'
        return [json.loads(line)[0] for line in path.read_text().splitlines()] if path.exists() else []

    try:
        for label, setting, priority, override, expected, source, attempted in [
                ('file-other', 'other', 'other', None, 'other', 'file', True),
                ('file-preflight', 'other', 'preflight', None, 'other', 'file', False),
                ('file-all', '1', 'push', None, '1', 'file', True),
                ('empty-override', '1', 'other', '', '0', 'environment', False),
                ('off-override', '1', 'other', '0', '0', 'environment', False),
                ('on-override', '0', 'push', '1', '1', 'environment', True),
                ('no-switch', None, 'other', None, '0', 'default', False)]:
            p, state, env = case('delta-' + label)
            if setting is not None:
                config = p / 'home/config'
                config.mkdir(exist_ok=True)
                (config / 'boat-delta').write_text(setting + '\n')
            if override is not None:
                env['FM_BOAT_DELTA'] = override
            r = launch(p, env, options=('--upload-priority', priority))
            assert r.returncode == 0, (label, r.stderr)
            evidence = result(p)
            assert (evidence['delta_setting'], evidence['delta_setting_source']) == (expected, source), evidence
            assert (evidence.get('upload_fallback_reason') == 'not a core worktree') == attempted, evidence
            empty(state)
        print('ok - delta switch uses the selected home, priority and explicit environment overrides')

        # Two heavy-run holders, two direct runs and two heavy-run waiters share 2 slots.
        world, gate, marks, gate_env = gate_world('mixed', 2)
        peak = Peak(gate, marks)
        first = [heavy(world, gate_env, 2, 2) for _ in range(2)]
        until(lambda: held(gate) == 2, what='heavy-run holders')
        runs = [direct(world, 'direct-' + str(i), gate_env, seconds=1) for i in range(2)]
        later = [heavy(world, gate_env, 1, 1) for _ in range(2)]
        for child in first + later:
            assert finished(child) == 0
        for p, child in runs:
            assert finished(child) == 0, (p / 'stderr.log').read_text()
            assert result(p)['upload_priority'] == 'other'
        assert peak.stop() == (2, 2), (peak.held, peak.uploads)
        assert tickets(gate) == [], tickets(gate)
        print('ok - upload gate: two direct runs and four heavy-run tickets never exceed 2 active uploads')

        # Live fix, push, preflight, other: everyone waits, in that order.
        world, gate, marks, gate_env = gate_world('priority', 1)
        blocker = subprocess.Popen(['sleep', '120'])
        children.append(blocker)
        holder = ticket(gate, blocker.pid, adapter.process_info([blocker.pid])[blocker.pid][1], 'blocker', '2')
        queued = []
        for priority in ('other', 'preflight', 'push', 'live-fix'):
            queued.append(direct(world, priority, gate_env, priority=priority))
            until(lambda: len(tickets(gate)) == len(queued) + 1, what=priority + ' ticket')
        for p, child in queued:
            until(lambda: b'waiting for an upload slot' in (p / 'stderr.log').read_bytes(),
                  what='waiting report')
            report = (p / 'stderr.log').read_text()
            assert f'pid {blocker.pid} (blocker, other)' in report, report
            assert 'place ' in report and '1/1 slots held' in report, report
            assert child.poll() is None
        assert not (marks / 'order.log').exists()
        blocker.kill()
        blocker.wait()
        for p, child in queued:
            assert finished(child) == 0, (p / 'stderr.log').read_text()
        assert (marks / 'order.log').read_text().split() == ['live-fix', 'push', 'preflight', 'other']
        assert not holder.exists()
        print('ok - upload gate: live fix, push, preflight, other upload in that order and waiters report holders')

        # SIGKILL of a holder frees its slot.
        world, gate, marks, gate_env = gate_world('sigkill', 1)
        p_a, a = direct(world, 'killed', gate_env, seconds=60)
        until(lambda: any(m.startswith('direct-') for m in os.listdir(marks)), what='killed upload')
        fake, = (m for m in os.listdir(marks) if m.startswith('direct-'))
        p_b, b = direct(world, 'next', gate_env)
        until(lambda: len(tickets(gate)) == 2, what='second ticket')
        a.kill()
        a.wait()
        os.kill(int(fake.split('-')[1]), signal.SIGKILL)
        (marks / fake).unlink()
        assert finished(b) == 0, (p_b / 'stderr.log').read_text()
        assert 'rebuilding full upload' not in (p_b / 'stderr.log').read_text()
        assert tickets(gate) == []
        print('ok - upload gate: a SIGKILLed holder frees its slot for the next run')

        # The held text never changes, so heavy-run's 20-minute cutoff still applies.
        world, gate, marks, gate_env = gate_world('signals', 1)
        p, child = direct(world, 'terminated', gate_env, seconds=60)
        until(lambda: any(m.startswith('direct-') for m in os.listdir(marks)), what='held upload')
        mine, = tickets(gate)
        first, first_mtime = (gate / mine).read_text(), (gate / mine).stat().st_mtime
        time.sleep(6)
        assert (gate / mine).read_text() == first and (gate / mine).stat().st_mtime > first_mtime
        fake, = (m for m in os.listdir(marks) if m.startswith('direct-'))
        child.send_signal(signal.SIGTERM)
        assert finished(child) == 143, (p / 'stderr.log').read_text()
        with contextlib.suppress(ProcessLookupError):
            os.kill(int(fake.split('-')[1]), signal.SIGKILL)
        (marks / fake).unlink(missing_ok=True)
        assert tickets(gate) == [] and archives(gate) == []
        blocker, start = sleeper()
        ticket(gate, blocker.pid, start, 'blocker')
        p, child = direct(world, 'interrupted', gate_env)
        until(lambda: b'waiting for an upload slot' in (p / 'stderr.log').read_bytes(), what='waiter')
        child.send_signal(signal.SIGINT)
        assert finished(child) == 130, (p / 'stderr.log').read_text()
        assert len(tickets(gate)) == 1 and archives(gate) == []
        blocker.kill()
        blocker.wait()
        stuck, start = sleeper()
        old = ticket(gate, stuck.pid, start, 'stuck', held_at=int(time.time() * 1000) - 21 * 60000)
        p, child = direct(world, 'after-held-max', gate_env)
        assert finished(child) == 0, (p / 'stderr.log').read_text()
        assert old.exists() and result(p)['upload_wait_seconds'] < 5
        stuck.kill()
        stuck.wait()
        print('ok - upload gate: SIGTERM and SIGINT free slots; held text is fixed and ignored after 20 minutes')

        # After a slow sandbox start, the upload wait stops before it eats the
        # sandbox's transfer and command TTL.
        world, gate, marks, gate_env = gate_world('ttl', 1)
        holder, start = sleeper()
        now = int(time.time() * 1000)
        block = gate / f'2-{now:015d}-{holder.pid}-0badc0de'
        p, state, env = case('gate-ttl-home', {'new_seconds': 2, 'gate_block_on_new': {
            'path': str(block), 'text': f'{holder.pid} {now} {start} late-holder held'}})
        env.update(gate_env, FM_TEST_SEAM='1', FM_BOAT_TEST_UPLOAD_WAIT_SECONDS='1',
                   FM_BOAT_TEST_ADMISSION_HOLD_SECONDS='1')
        r = launch(p, env)
        assert r.returncode == adapter.UPLOAD_GATE_EXIT, (r.returncode, r.stderr)
        assert result(p)['kind'] == 'upload-slot-timeout' and result(p)['cleanup'] == 'deleted', result(p)
        assert b'gave up the upload slot' in r.stderr
        assert b'no upload slot before the sandbox TTL' in r.stderr
        assert 'scp' not in provider_calls(state) and 'new' in provider_calls(state)
        empty(state)
        check = subprocess.run(['bash', str(repo / 'bin/fm-boat-run.sh'), 'check-result',
                                '--worktree', str(p / 'work'), '--result', str(p / 'output/result.json'),
                                '--exit', str(r.returncode)], env=env, capture_output=True, text=True)
        assert check.stdout.strip() == 'adapter-failure', check
        assert tickets(gate) == [block.name] and archives(gate) == []
        holder.kill()
        holder.wait()
        print('ok - upload gate: a capped upload wait deletes the sandbox and forbids local fallback')

        # A busy gate holds a run back before any Boat call; it then runs normally
        # and keeps the slot through a quick sandbox start.
        world, gate, marks, gate_env = gate_world('before-sandbox', 1)
        blocker, start = sleeper()
        ticket(gate, blocker.pid, start, 'blocker', '2')
        p, child = direct(world, 'patient', gate_env, seconds=1, settings={'new_seconds': 2})
        state = p / 'home/state/boat-offload'
        until(lambda: b'waiting for an upload slot before starting the sandbox' in
              (p / 'stderr.log').read_bytes(), what='wait before the sandbox')
        time.sleep(2)
        report = (p / 'stderr.log').read_text()
        assert child.poll() is None and provider_calls(state) == [], provider_calls(state)
        assert len(archives(gate)) == 1 and held(gate) == 1
        with tarfile.open(p / 'output/upload/source.tar.gz') as packed:
            assert packed.extractfile('tracked.txt').read() == b'working edit\n'
        (p / 'work/tracked.txt').write_text('changed in queue\n')
        assert 'place 1 in line; 1/1 slots held: ' + f'pid {blocker.pid} (blocker, other)' in report, report
        blocker.kill()
        blocker.wait()
        until(lambda: b'took an upload slot' in (p / 'stderr.log').read_bytes(), what='slot taken')
        later = heavy(world, gate_env, 2, 0)
        until(lambda: len(tickets(gate)) == 2, what='heavy-run waiter during admission')
        until(lambda: any(m.startswith('direct-') for m in os.listdir(marks)), what='upload')
        assert later.poll() is None and not any(m.startswith('heavy-') for m in os.listdir(marks))
        assert finished(child) == 0, (p / 'stderr.log').read_text()
        assert finished(later) == 0
        log = (p / 'stderr.log').read_text()
        assert re.search(r'took an upload slot before starting the sandbox after waiting [0-9]+ s', log), log
        assert 'waiting for an upload slot (other)' not in log and 'gave up' not in log, log
        assert log.count('source changed while waiting; rebuilding full upload') == 1
        with tarfile.open(state / 'pushed.tar.gz') as packed:
            assert packed.extractfile('tracked.txt').read() == b'changed in queue\n'
            assert '.env' not in packed.getnames() and 'deleted.txt' not in packed.getnames()
        evidence = result(p)
        assert evidence['kind'] == 'completed' and creates(state) == 1, evidence
        assert 2 <= evidence['upload_wait_before_sandbox_seconds'] <= evidence['upload_wait_seconds'], evidence
        assert tickets(gate) == [] and archives(gate) == []
        print('ok - upload gate: a run waits for its slot before any sandbox starts, logs the wait and keeps the slot through a quick start')

        # A slow sandbox start gives the slot up but keeps the run's place in line.
        world, gate, marks, gate_env = gate_world('slow-start', 1)
        p, child = direct(world, 'slow-start', gate_env, seconds=1, settings={'new_seconds': 4},
                          extra={'FM_TEST_SEAM': '1', 'FM_BOAT_TEST_ADMISSION_HOLD_SECONDS': '1'})
        until(lambda: b'gave up the upload slot' in (p / 'stderr.log').read_bytes(), what='slot given up')
        assert held(gate) == 0 and child.poll() is None
        blocker, start = sleeper()
        ticket(gate, blocker.pid, start, 'blocker', '2')
        later = heavy(world, gate_env, 2, 1)
        until(lambda: len(tickets(gate)) == 2, what='later heavy-run waiter')
        until(lambda: b'waiting for an upload slot (other)' in (p / 'stderr.log').read_bytes(),
              what='rejoined after the sandbox started')
        assert 'place 1 in line' in (p / 'stderr.log').read_text().split('gave up the upload slot')[1]
        blocker.kill()
        blocker.wait()
        until(lambda: any(m.startswith('direct-') for m in os.listdir(marks)), what='kept place upload')
        assert not any(m.startswith('heavy-') for m in os.listdir(marks)) and later.poll() is None
        assert finished(child) == 0, (p / 'stderr.log').read_text()
        assert finished(later) == 0
        assert result(p)['kind'] == 'completed' and tickets(gate) == []
        print('ok - upload gate: a slow sandbox start frees the slot and the run keeps its place in line')

        # Six archives waiting to upload hold back new builds, except live fixes.
        world, gate, marks, gate_env = gate_world('archives', 2)
        owner, start = sleeper()
        gate.mkdir()
        for i in range(6):
            (gate / f'archive-{owner.pid}-0000000{i}').write_text(f'{owner.pid} {start} built archive')
        p_wait, waiting = direct(world, 'held-back', gate_env)
        until(lambda: b'6 archives waiting to upload; waiting before building' in
              (p_wait / 'stderr.log').read_bytes(), what='archive wait')
        p_live, live = direct(world, 'live', gate_env, priority='live-fix')
        assert finished(live) == 0, (p_live / 'stderr.log').read_text()
        assert waiting.poll() is None and not (p_wait / 'output/upload/source.tar.gz').exists()
        assert len(archives(gate)) == 6
        owner.kill()
        owner.wait()
        assert finished(waiting) == 0, (p_wait / 'stderr.log').read_text()
        assert archives(gate) == [] and tickets(gate) == [] and capped(gate) == []
        print('ok - upload gate: six waiting archives hold back new builds; live fixes and dead owners do not')

        # At the archive cap a push run still builds before other runs that queued first.
        world, gate, marks, gate_env = gate_world('cap-order', 1)
        gate_env['FM_BOAT_EARLY_SLOT'] = '1'
        owner = built(gate, 5)
        blocker, start = sleeper()
        ticket(gate, blocker.pid, start, 'blocker', '2')
        p_first, first = direct(world, 'other-1', gate_env)
        until(lambda: len(tickets(gate)) == 2, what='first other run in line')
        assert not (p_first / 'output/upload/source.tar.gz').exists()
        p_second, second = direct(world, 'other-2', gate_env)
        until(lambda: b'5 archives waiting to upload and 1 earlier runs waiting to build' in
              (p_second / 'stderr.log').read_bytes(), what='second other run held at the cap')
        assert len(tickets(gate)) == 2 and len(capped(gate)) == 1, (tickets(gate), capped(gate))
        p_push, push = direct(world, 'push', gate_env, priority='push')
        until(lambda: len(tickets(gate)) == 3, what='push run in line')
        assert tickets(gate)[0].startswith('0-'), tickets(gate)
        blocker.kill()
        blocker.wait()
        for p, child in ((p_push, push), (p_first, first), (p_second, second)):
            assert finished(child) == 0, (p / 'stderr.log').read_text()
        assert (marks / 'order.log').read_text().split() == ['push', 'other-1', 'other-2']
        assert b'archives waiting to upload' not in (p_push / 'stderr.log').read_bytes()
        assert len(archives(gate)) == 5 and capped(gate) == [] and tickets(gate) == []
        owner.kill()
        owner.wait()
        print('ok - upload gate: at the archive cap a push run builds before earlier other runs')

        # A run held at the cap waits out of line, so it never blocks the upload that frees an archive.
        world, gate, marks, gate_env = gate_world('cap-no-deadlock', 1)
        owner = built(gate, 5)
        p_slow, slow = direct(world, 'slow-start', gate_env, settings={'new_seconds': 5},
                              extra={'FM_TEST_SEAM': '1', 'FM_BOAT_TEST_ADMISSION_HOLD_SECONDS': '1'})
        until(lambda: b'gave up the upload slot' in (p_slow / 'stderr.log').read_bytes(), what='slot given up')
        p_push, push = direct(world, 'push', gate_env, priority='push')
        until(lambda: b'6 archives waiting to upload; waiting before building' in
              (p_push / 'stderr.log').read_bytes(), what='push run held at the cap')
        assert tickets(gate) == [] and len(capped(gate)) == 1
        assert finished(slow) == 0, (p_slow / 'stderr.log').read_text()
        assert finished(push) == 0, (p_push / 'stderr.log').read_text()
        assert (marks / 'order.log').read_text().split() == ['slow-start', 'push']
        assert len(archives(gate)) == 5 and capped(gate) == [] and tickets(gate) == []
        owner.kill()
        owner.wait()
        print('ok - upload gate: a run held at the archive cap never blocks the upload that frees one')

        # A slot kept from the archive build restarts its held time when the upload starts.
        world, gate, marks, gate_env = gate_world('held-refresh', 1)
        saved = {key: os.environ.get(key) for key in gate_env}
        os.environ.update(gate_env)
        try:
            slot = adapter.UploadSlot('other', 'refresh')
            slot.acquire(build=True)
            built_at = int((gate / slot.name).read_text().split(' ')[1])
            time.sleep(.05)
            slot.hold_through_admission()
            slot.acquire(time.time() + 600)
            text = (gate / slot.name).read_text()
            assert text.endswith(' held') and int(text.split(' ')[1]) > built_at, (built_at, text)
            assert slot.held and slot.yielder is None
            slot.finish()
            assert tickets(gate) == [] and archives(gate) == []
        finally:
            for key, value in saved.items():
                os.environ.pop(key, None)
                if value is not None:
                    os.environ[key] = value
        print('ok - upload gate: a slot kept through a quick start restarts its held time at the upload')

        # A live pid whose start time differs from the ticket is a reused pid.
        world, gate, marks, gate_env = gate_world('pid-reuse', 1)
        reused = ticket(gate, os.getpid(), 'not-this-start', 'reused')
        p, child = direct(world, 'after-reuse', gate_env)
        assert finished(child) == 0, (p / 'stderr.log').read_text()
        assert not reused.exists() and result(p)['upload_wait_seconds'] < 5
        print('ok - upload gate: a ticket whose pid now has another start time is freed')

        # A nested run inside a holder's process tree uses the parent's slot.
        world, gate, marks, gate_env = gate_world('nested', 1)
        p, state, env = case('gate-nested-child', {'upload_marks': str(marks), 'upload_label': 'nested'})
        env.update(gate_env)
        parent = base / 'nested-parent.py'
        parent.write_text(
            'import importlib.util, subprocess, sys\n'
            'spec = importlib.util.spec_from_file_location("fm_boat_run", sys.argv[1])\n'
            'module = importlib.util.module_from_spec(spec)\n'
            'sys.modules[spec.name] = module\n'
            'spec.loader.exec_module(module)\n'
            'slot = module.UploadSlot("push", "nested-parent")\n'
            'slot.acquire()\n'
            'code = subprocess.run(sys.argv[2:]).returncode\n'
            'slot.release()\n'
            'sys.exit(code)\n')
        r = subprocess.run([sys.executable, str(parent), str(repo / 'bin/fm-boat-run.py'),
                            'bash', str(repo / 'bin/fm-boat-run.sh'), 'run', '--worktree', str(p / 'work'),
                            '--output', str(p / 'output'), '--', 'bash', '-c', 'exit 0'],
                           env=env, capture_output=True, timeout=60)
        assert r.returncode == 0, r.stderr
        assert r.stderr.count(b'using the upload slot held by parent pid') == 2, r.stderr
        assert b'waiting for an upload slot' not in r.stderr
        assert tickets(gate) == []
        # The same marker from a process outside this tree is not inherited.
        outsider = subprocess.Popen(['sleep', '120'])
        children.append(outsider)
        foreign = ticket(gate, outsider.pid, adapter.process_info([outsider.pid])[outsider.pid][1], 'outsider')
        p, child = direct(world, 'foreign-marker', gate_env, extra={'FM_BOAT_UPLOAD_SLOT': str(foreign)})
        until(lambda: f'pid {outsider.pid} (outsider, push)'.encode() in (p / 'stderr.log').read_bytes(),
              what='foreign marker wait')
        assert child.poll() is None
        outsider.kill()
        outsider.wait()
        assert finished(child) == 0, (p / 'stderr.log').read_text()
        assert b'using the upload slot' not in (p / 'stderr.log').read_bytes()
        print('ok - upload gate: a nested run shares its ancestor slot; a foreign marker still waits')

        # An unusable gate stops before any provider call with its own exit code.
        for label, target in (('missing-parent', '/dev/null/upload-gate'), ('file', str(heavy_script))):
            p, state, env = case('gate-unusable-' + label)
            env['HEAVY_RUN_UPLOAD_GATE_DIR'] = target
            r = launch(p, env)
            assert r.returncode == adapter.UPLOAD_GATE_EXIT, (label, r.returncode, r.stderr)
            assert result(p)['kind'] == 'upload-gate-error', result(p)
            assert b'refusing to upload without the upload limit' in r.stderr
            assert provider_calls(state) == [], provider_calls(state)
            check = subprocess.run(['bash', str(repo / 'bin/fm-boat-run.sh'), 'check-result',
                                    '--worktree', str(p / 'work'), '--result', str(p / 'output/result.json'),
                                    '--exit', str(r.returncode)], env=env, capture_output=True, text=True)
            assert check.stdout.strip() == 'adapter-failure', check
        print('ok - upload gate: an unusable gate folder exits 73 before any Boat call')

        # Reap never takes a slot, even when the gate is full.
        world, gate, marks, gate_env = gate_world('reap', 1)
        busy = subprocess.Popen(['sleep', '120'])
        children.append(busy)
        ticket(gate, busy.pid, adapter.process_info([busy.pid])[busy.pid][1], 'busy')
        p, state, env = case('gate-reap-home')
        env.update(gate_env)
        before = tickets(gate)
        r = reap(env)
        assert r.returncode == 0, r.stderr
        assert tickets(gate) == before
        busy.kill()
        busy.wait()
        print('ok - upload gate: reap runs without a slot while the gate is full')

        # The default folder follows the passwd home, not $HOME.
        saved = {k: os.environ.pop(k, None) for k in ('HEAVY_RUN_UPLOAD_GATE_DIR', 'HOME')}
        os.environ['HOME'] = str(base)
        try:
            import pwd
            assert adapter.upload_gate_dir() == Path(pwd.getpwuid(os.getuid()).pw_dir) / '.local/state/heavy-run/upload-gate'
        finally:
            for k, v in saved.items():
                os.environ.pop(k, None)
                if v is not None:
                    os.environ[k] = v
        print('ok - upload gate: the default folder is in the passwd home, as heavy-run resolves it')

        @contextlib.contextmanager
        def gate_env_set(gate_env):
            saved_env = {k: os.environ.get(k) for k in gate_env}
            os.environ.update(gate_env)
            try:
                yield
            finally:
                for k, v in saved_env.items():
                    os.environ.pop(k, None)
                    if v is not None:
                        os.environ[k] = v

        def aged(path, seconds=50):
            os.utime(path, (time.time() - seconds, time.time() - seconds))
            return path.stat().st_mtime

        def waiter(gate, owner, start, stamp):
            path = gate / f'2-{stamp:015d}-{owner.pid}-0badc0de'
            path.write_text(f'{owner.pid} {start} ahead waiting')
            return path

        # ps runs before the gate lock, never while this run holds it.
        world, gate, marks, gate_env = gate_world('ps-outside', 1)
        gate.mkdir()
        holder, start = sleeper()
        held_ticket = ticket(gate, holder.pid, start, 'holder')
        real_info, calls = adapter.process_info, []
        def watched(pids):
            calls.append((gate / 'lock').exists())
            return real_info(pids)
        adapter.process_info = watched
        try:
            with gate_env_set(gate_env):
                slot = adapter.UploadSlot('other', 'ps-outside')
                slot.nap = lambda seconds: None
                rounds = []
                def step(info):
                    rounds.append(info)
                    slot.scan(info)
                    return True if len(rounds) == 2 else 'waiting'
                with contextlib.redirect_stderr(io.StringIO()):
                    slot.gated(step)
        finally:
            adapter.process_info = real_info
        assert calls and not any(calls), calls
        assert all(held_ticket.name in info for info in rounds), rounds
        assert held_ticket.read_text().endswith('holder held')
        print('ok - upload gate: process start times are read before the lock, not under it')

        # A pid reused while this run waited for the lock is judged by its own entry, not the old one.
        world, gate, marks, gate_env = gate_world('reuse-by-name', 1)
        gate.mkdir()
        owner, start = sleeper()
        with gate_env_set(gate_env):
            slot = adapter.UploadSlot('other', 'reuse-by-name')
            stale = {f'0-{0:015d}-{owner.pid}-deadbeef': (1, 'an-older-start')}
            fresh = ticket(gate, owner.pid, start, 'fresh')
            slot.scan(stale)
        assert fresh.exists(), 'an entry that arrived after the start times were read must survive'
        print('ok - upload gate: start times are matched by entry name, so a reused pid keeps its new ticket')

        # The real acquire polls every second up to place 5 and every 5 s from place 6.
        for ahead_count, expected in ((4, adapter.POLL_NEAR_SECONDS), (5, adapter.POLL_FAR_SECONDS)):
            world, gate, marks, gate_env = gate_world(f'poll-{ahead_count}', 1)
            gate.mkdir()
            owner, start = sleeper()
            ahead = [waiter(gate, owner, start, i + 1) for i in range(ahead_count)]
            naps = []
            with gate_env_set(gate_env):
                slot = adapter.UploadSlot('other', f'poll-{ahead_count}')
                def nap(seconds, ahead=ahead, naps=naps):
                    naps.append(seconds)
                    for path in ahead:
                        path.unlink(missing_ok=True)
                slot.nap = nap
                with contextlib.redirect_stderr(io.StringIO()):
                    slot.acquire()
                slot.finish()
            assert naps == [expected], (ahead_count, naps)
        print('ok - upload gate: place 5 polls every second and place 6 every 5 s through the real acquire')

        # A busy lock gets a second try; waiting marks stay fresh, a held ticket and released files are left alone.
        world, gate, marks, gate_env = gate_world('lock-retry', 1)
        gate.mkdir()
        real_wait, real_touch = adapter.LOCK_WAIT_SECONDS, adapter.LOCK_TOUCH_SECONDS
        adapter.LOCK_WAIT_SECONDS, adapter.LOCK_TOUCH_SECONDS = 2, 0.5
        def busy_lock():
            (gate / 'lock').mkdir()
            (gate / 'lock' / 'owner').write_text(f'{os.getpid()} other')
        try:
            with gate_env_set(gate_env):
                slot = adapter.UploadSlot('other', 'lock-retry')
                slot.start = adapter.process_info([os.getpid()])[os.getpid()][1]
                slot.write(slot.waiting_text())
                slot.write(f'{os.getpid()} {slot.start} lock-retry capped', slot.capped)
                old_ticket, old_capped = aged(slot.path), aged(slot.capped)
                busy_lock()
                freed = threading.Timer(3, lambda: shutil.rmtree(gate / 'lock'))
                freed.start()
                err = io.StringIO()
                with contextlib.redirect_stderr(err):
                    slot.gated(lambda _info: True)
                freed.join()
                assert 'trying once more' in err.getvalue(), err.getvalue()
                assert slot.path.stat().st_mtime > old_ticket + 30
                assert slot.capped.stat().st_mtime > old_capped + 30

                slot.held, slot.held_line = True, slot.held_text()
                slot.write(slot.held_line)
                old_held = aged(slot.path)
                busy_lock()
                freed = threading.Timer(1, lambda: shutil.rmtree(gate / 'lock'))
                freed.start()
                with contextlib.redirect_stderr(io.StringIO()):
                    slot.gated(lambda _info: True)
                freed.join()
                assert slot.path.stat().st_mtime == old_held, 'a held ticket is the heartbeat\'s to touch'

                slot.release()
                busy_lock()
                freed = threading.Timer(1, lambda: shutil.rmtree(gate / 'lock'))
                freed.start()
                with contextlib.redirect_stderr(io.StringIO()):
                    slot.gated(lambda _info: True)
                freed.join()
                assert not slot.path.exists() and not slot.capped.exists(), os.listdir(gate)

                busy_lock()
                slot = adapter.UploadSlot('other', 'lock-stuck')
                with contextlib.redirect_stderr(io.StringIO()):
                    try:
                        slot.gated(lambda _info: True)
                        raise AssertionError('a lock taken through both tries must refuse')
                    except adapter.UploadGateError as exc:
                        assert 'lock stayed taken for 2 s, 2 times' in str(exc), exc
                        assert exc.code == adapter.UPLOAD_GATE_EXIT, exc.code
                shutil.rmtree(gate / 'lock')
        finally:
            adapter.LOCK_WAIT_SECONDS, adapter.LOCK_TOUCH_SECONDS = real_wait, real_touch
        print('ok - upload gate: a busy lock gets a second try that keeps the ticket, then exits 73')
    finally:
        for child in children:
            if child.poll() is None:
                child.kill()
                child.wait()


if sys.argv[2:] in ([], ['--upload-slot']):
    upload_slot_cases()
if sys.argv[2:] == ['--upload-slot']:
    sys.exit(0)


def team_spend_cases():
    today = datetime.datetime.now(datetime.timezone.utc).date().isoformat()
    team = {'team_baseline_usd': '40', 'team_usd': '1', 'team_cap_usd': '300'}
    p, state, env = case('team-spend-run', {'keepGoing': {'usedDollars': 42.5, 'capDollars': 300}})
    (state / 'daily.json').write_text(json.dumps(dict(date=today, attempts=3, paid_usd='0', **team)))
    r = launch(p, env)
    assert r.returncode == 0, r.stderr
    team['team_usd'] = '2.5'
    assert json.loads((state / 'daily.json').read_text()) == dict(date=today, attempts=4, paid_usd='0', **team)
    (state / 'fixture.json').write_text(json.dumps({'keepGoing': {'usedDollars': 'lots'}}))
    r = next_run(p, env)
    assert r.returncode == 0, r.stderr
    assert json.loads((state / 'daily.json').read_text()) == dict(date=today, attempts=5, paid_usd='0', **team)
    print('ok - run admission records the team bill, and an unreadable keepGoing still admits')


if sys.argv[2:] in ([], ['--team-spend']):
    team_spend_cases()
if sys.argv[2:] == ['--team-spend']:
    sys.exit(0)

def start_gate(p, env, body, setting=None):
    gate = p / 'start-gate'
    gate.write_text('#!/bin/sh\n'
                    'n=$(cat "$0.count" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$0.count"\n'
                    'printf "%s\\n" "$FM_BOAT_START_GATE_CALLER $FM_BOAT_UPLOAD_PRIORITY $FM_BOAT_STARTS $(pwd -P) ${GIT_DIR:-no-git-dir}" "$@" > "$0.seen"\n'
                    + body + '\n')
    gate.chmod(0o755)
    (p / 'home/config').mkdir(parents=True, exist_ok=True)
    (p / 'home/config/boat-start-gate').write_text(
        setting if setting is not None else '# local gate\n\n' + str(gate) + ' --from-setting\n')
    env.update(FM_BOAT_START_GATE_WAIT='3', FM_BOAT_START_GATE_RETRY='1')
    env.pop('FM_BOAT_URGENT', None)
    return gate

def gate_asked(gate):
    return int(gate.with_name(gate.name + '.count').read_text()) if gate.with_name(gate.name + '.count').exists() else 0

def start_rows(state):
    path = state / 'starts.jsonl'
    return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

def started(state):
    return [row for row in start_rows(state) if row['event'] == 'started']

def events(state):
    return [row['event'] for row in start_rows(state)]

def made(state):
    return creates(state) if (state / 'calls.jsonl').exists() else 0


def start_gate_cases():
    p, state, env = case('start-gate-absent')
    env['FM_BOAT_URGENT'] = 'not-a-kind'
    r = launch(p, env)
    assert r.returncode == 0 and result(p)['kind'] == 'completed', r.stderr
    assert not (state / 'starts.jsonl').exists() and not (state / 'start-gate-skipped.jsonl').exists()
    assert b'start gate' not in r.stderr and 'start_gate' not in result(p)
    print('ok - without config/boat-start-gate a run starts as before and writes no start log')

    p, state, env = case('start-gate-allows')
    gate = start_gate(p, env, 'echo "spend step clear" >&2; exit 0')
    env['GIT_DIR'] = str(p / 'work/.git')
    r = launch(p, env, 'exit 0', ('--upload-priority', 'preflight'))
    assert r.returncode == 0 and result(p)['kind'] == 'completed', r.stderr
    assert b'boat-offload: start gate: spend step clear' in r.stderr
    seen = gate.with_name('start-gate.seen').read_text().splitlines()
    assert seen[0] == ('fm-boat-run preflight ' + str(state / 'starts.jsonl') + ' ' + str((p / 'work').resolve())
                       + ' no-git-dir'), seen
    assert seen[1:4] == ['--from-setting', 'run', '--worktree'] and seen[-3:] == ['bash', '-c', 'exit 0'], seen
    allowed, begun = start_rows(state)
    assert allowed['event'] == 'allowed' and begun['event'] == 'started', start_rows(state)
    assert allowed['run_id'] == begun['run_id'] and allowed['worktree'] == str((p / 'work').resolve())
    assert allowed['output'] == str((p / 'output').resolve()) and allowed['urgent'] is None
    assert begun['vm_id'] == result(p)['vm_id'] and allowed['upload_priority'] == 'preflight'
    assert begun['provider'] == 'boat'
    assert allowed['command_sha256'] == hashlib.sha256(b"bash -c 'exit 0'").hexdigest()
    assert gate_asked(gate) == 1 and made(state) == 1 and result(p)['start_gate'] == 'allowed'
    r = next_run(p, env)
    assert r.returncode == 0, r.stderr
    assert events(state) == ['allowed', 'started', 'allowed', 'started'], events(state)
    empty(state)
    print('ok - the start gate sees the run arguments and each fresh start is written to starts.jsonl')

    p, state, env = case('start-gate-refuses')
    gate = start_gate(p, env, 'echo "second start within 15 minutes" >&2; exit 3')
    env['FM_BOAT_URGENT'] = 'security'
    r = launch(p, env)
    assert r.returncode == 2 and result(p)['kind'] == 'refused', (r.returncode, r.stderr)
    assert b'start gate: second start within 15 minutes' in r.stderr
    assert b'start gate refused this start' in r.stderr
    assert made(state) == 0 and start_rows(state) == [] and gate_asked(gate) == 1
    assert result(p)['start_gate'] == 'refused' and result(p)['cleanup'] == 'not-created'
    check = subprocess.run(['bash', str(repo / 'bin/fm-boat-run.sh'), 'check-result', '--worktree', str(p / 'work'),
                            '--result', str(p / 'output/result.json'), '--exit', '2'],
                           env=env, capture_output=True, timeout=20)
    assert check.stdout.strip() == b'adapter-failure', check
    print('ok - exit 3 from the start gate refuses even an urgent start with exit 2 and no machine')

    p, state, env = case('start-gate-broken-waits')
    gate = start_gate(p, env, 'exit 1')
    env['FM_BOAT_START_GATE_WAIT'] = '6'
    begun = time.monotonic()
    r = launch(p, env)
    assert r.returncode == 2 and result(p)['kind'] == 'refused', (r.returncode, r.stderr)
    assert time.monotonic() - begun >= 5.5, (time.monotonic() - begun, r.stderr)
    assert b'start gate not answering (exit 1); waiting' in r.stderr, r.stderr
    assert b'after 6 s; nothing was started' in r.stderr and b'FM_BOAT_URGENT=security' in r.stderr, r.stderr
    assert gate_asked(gate) >= 2 and made(state) == 0 and start_rows(state) == [], (gate_asked(gate), r.stderr)
    assert result(p)['start_gate'] == 'not-answering'
    assert not (state / 'start-gate-skipped.jsonl').exists()
    print('ok - a start gate that fails makes a normal start wait and then refuse without a machine')

    p, state, env = case('start-gate-recovers')
    gate = start_gate(p, env, '[ "$n" -ge 2 ] || exit 1; exit 0')
    env['FM_BOAT_START_GATE_WAIT'] = '20'
    r = launch(p, env)
    assert r.returncode == 0 and result(p)['kind'] == 'completed', r.stderr
    assert r.stderr.count(b'start gate not answering') == 1 and gate_asked(gate) == 2
    assert events(state) == ['allowed', 'started']
    empty(state)
    print('ok - a waiting start goes on once the start gate answers again')

    for name, setting, urgent, options, problem in [
        ('unreadable-security', 'start-gate --relative\n', 'security', (), b'must hold one command line'),
        ('missing-live-fix', '/no/such/start-gate\n', None, ('--upload-priority', 'live-fix'), b'cannot run'),
        ('broken-live-fix', None, 'live-fix', (), b'exit 1'),
    ]:
        p, state, env = case('start-gate-urgent-' + name)
        gate = start_gate(p, env, 'exit 1', setting)
        if urgent:
            env['FM_BOAT_URGENT'] = urgent
        r = launch(p, env, 'exit 0', options)
        assert r.returncode == 0 and result(p)['kind'] == 'completed', (name, r.stderr)
        assert b'start gate not answering (' in r.stderr and problem in r.stderr, (name, r.stderr)
        assert b'start goes on, written to ' + str(state / 'start-gate-skipped.jsonl').encode() in r.stderr
        skipped = [json.loads(line) for line in (state / 'start-gate-skipped.jsonl').read_text().splitlines()]
        assert len(skipped) == 1 and skipped[0]['urgent'] == (urgent or 'live-fix'), skipped
        assert skipped[0]['worktree'] == str((p / 'work').resolve()) and problem.decode() in skipped[0]['problem']
        assert result(p)['start_gate_skipped']['urgent'] == skipped[0]['urgent']
        assert result(p)['start_gate'] == 'skipped' and start_rows(state)[0]['urgent'] == skipped[0]['urgent']
        assert skipped[0]['output'] == start_rows(state)[0]['output']
        assert b'waiting' not in r.stderr and events(state) == ['allowed', 'started']
        empty(state)
    print('ok - a live fix or security start goes on past a gate that is not answering and is written down')

    p, state, env = case('start-gate-bad-urgent')
    gate = start_gate(p, env, 'exit 0')
    env['FM_BOAT_URGENT'] = 'soon'
    r = launch(p, env)
    assert r.returncode == 2 and b'FM_BOAT_URGENT must be live-fix or security' in r.stderr
    assert result(p)['kind'] == 'refused' and result(p)['start_gate'] == 'refused'
    assert gate_asked(gate) == 0 and made(state) == 0 and start_rows(state) == []
    print('ok - an unknown FM_BOAT_URGENT value refuses before the start gate is asked')

    p, state, env = case('start-gate-reuse-only')
    gate = start_gate(p, env, 'exit 3')
    r = launch(p, env, 'exit 0', ('--reuse-only',))
    assert r.returncode == 70 and b'boat-offload: reuse-only ' in r.stderr, r.stderr
    assert gate_asked(gate) == 0 and start_rows(state) == [] and 'start_gate' not in result(p)
    print('ok - a reuse-only run, which cannot start a machine, does not ask the start gate')

    p, state, env = case('start-gate-timeout')
    gate = start_gate(p, env, 'echo "checking spend"; (sleep 30; touch "$0.orphan") & sleep 30; exit 0')
    env.update(FM_BOAT_START_GATE_TIMEOUT='1', FM_BOAT_START_GATE_WAIT='0', GIT_DIR=str(p / 'not-a-repo'))
    begun = time.monotonic()
    r = launch(p, env)
    assert r.returncode == 2 and result(p)['start_gate'] == 'not-answering', r.stderr
    assert time.monotonic() - begun < 10, time.monotonic() - begun
    assert b'start gate: checking spend' in r.stderr and b'(no answer in 1 s)' in r.stderr, r.stderr
    time.sleep(1)
    assert not gate.with_name('start-gate.orphan').exists() and made(state) == 0
    print('ok - a start gate that does not answer in time is killed with its children and refuses')

    if shutil.which('setsid'):
        p, state, env = case('start-gate-escaped-child')
        gate = start_gate(p, env, 'setsid sleep 12 & sleep 12')
        env.update(FM_BOAT_START_GATE_TIMEOUT='1', FM_BOAT_START_GATE_WAIT='0')
        begun = time.monotonic()
        r = launch(p, env)
        assert r.returncode == 2 and result(p)['start_gate'] == 'not-answering', r.stderr
        assert time.monotonic() - begun < 15, time.monotonic() - begun
        print('ok - a gate child outside its process group cannot hold a run past the timeout')

    p, state, env = case('start-gate-lock-held')
    gate = start_gate(p, env, 'exit 0')
    env['FM_BOAT_START_GATE_TIMEOUT'] = '1'
    with (state / 'start-gate.lock').open('a') as holder:
        fcntl.flock(holder, fcntl.LOCK_EX)
        begun = time.monotonic()
        r = launch(p, dict(env, FM_BOAT_URGENT='security'))
        assert r.returncode == 0 and result(p)['start_gate'] == 'skipped', r.stderr
        assert time.monotonic() - begun < 20, time.monotonic() - begun
        assert b'start gate not answering (another run is asking it); security start goes on' in r.stderr, r.stderr
        r = next_run(p, dict(env, FM_BOAT_START_GATE_WAIT='2'))
        assert r.returncode == 2 and result(p)['start_gate'] == 'not-answering', r.stderr
    assert gate_asked(gate) == 0 and events(state) == ['allowed', 'started'], events(state)
    empty(state)
    print('ok - a held start-gate lock delays an urgent start by at most the gate timeout and a normal one by the wait')

    p, state, env = case('start-gate-interrupted')
    gate = start_gate(p, env, 'exit 1')
    env['FM_BOAT_START_GATE_WAIT'] = '60'
    child = launch(p, env, wait=False)
    for _ in range(100):
        if gate_asked(gate):
            break
        time.sleep(.1)
    time.sleep(.5)
    child.send_signal(signal.SIGTERM)
    child.communicate(timeout=30)
    assert child.returncode != 0 and result(p)['kind'] == 'interrupted', result(p)
    assert result(p)['start_gate'] == 'asking' and made(state) == 0 and start_rows(state) == []
    print('ok - a run stopped while it waits for the start gate records start_gate asking')

    p, state, env = case('start-gate-lost-create', {'lost_create': True})
    gate = start_gate(p, env, 'exit 0')
    r = launch(p, env)
    assert r.returncode == 69 and events(state) == ['allowed', 'create-uncertain'], (r.stderr, events(state))
    empty(state)
    p, state, env = case('start-gate-admission-refused')
    gate = start_gate(p, env, 'exit 0')
    (state / 'STOP').write_text('')
    r = launch(p, env)
    assert r.returncode == 75 and events(state) == ['allowed', 'no-start'], (r.stderr, events(state))
    assert made(state) == 0
    print('ok - starts.jsonl closes a run without a confirmed VM as create-uncertain or no-start')

    if sys.platform.startswith('linux'):
        p, state, env = case('start-gate-reuse')
        env = managed(p, env)
        gate = start_gate(p, env, 'exit 0')
        try:
            r = launch(p, env)
            assert r.returncode == 0 and result(p)['cleanup'] == 'retained', r.stderr
            r = next_run(p, env)
            assert r.returncode == 0 and result(p)['reused'] is True, r.stderr
            assert events(state) == ['allowed', 'started', 'allowed', 'no-start'], events(state)
            assert gate_asked(gate) == 2 and made(state) == 1
        finally:
            assert cleanup_task(env).returncode == 0
        print('ok - a run that reuses an idle lease asks the gate but is recorded as no-start')


if sys.argv[2:] in ([], ['--start-gate']):
    start_gate_cases()
if sys.argv[2:] == ['--start-gate']:
    sys.exit(0)


def shed_case(name, kind, settings=None):
    p, state, env = case('shed-' + name, settings)
    env.pop('FM_BOAT_TEST_KEEP_ARCHIVE', None)
    work = p / 'work'
    if kind != 'dirty':
        git(work, 'checkout', '--', '.')
        (work / 'deleted.txt').write_text('delete me\n')
        git(work, 'update-ref', 'refs/remotes/origin/main', 'HEAD')
    if kind == 'unpushed-commit':
        (work / 'tracked.txt').write_text('unpushed commit\n')
        git(work, 'commit', '-qam', 'unpushed')
    return p, state, env

def shed_index(state):
    return [json.loads(path.read_text()) for path in (state / 'uploads').glob('*.json')]

def uploaded(state, evidence):
    copies = list(state.glob('bx_*/fm-job/source.tar.gz'))
    return [hashlib.sha256(copy.read_bytes()).hexdigest() for copy in copies]

def shed_cases():
    for kind, outcome in (('clean-pushed', 'deleted'), ('unpushed-commit', 'salvaged'),
                          ('dirty', 'salvaged')):
        p, state, env = shed_case('pass-' + kind, kind)
        archive = p / 'output/upload/source.tar.gz'
        r = launch(p, env, 'test ! -e ' + shlex.quote(str(archive)) + ' && echo shed-before-command')
        evidence = result(p)
        assert r.returncode == 0 and r.stdout == b'shed-before-command\n', (kind, r.stdout, r.stderr)
        assert evidence['kind'] == 'completed' and evidence['remote_exit'] == 0, evidence
        assert evidence['upload_archive'] == outcome, (kind, evidence)
        assert evidence['upload_reason'] == ('uncommitted-edits' if kind == 'dirty' else kind), evidence
        assert uploaded(state, evidence) == [evidence['source_sha256']], (kind, evidence)
        assert not archive.exists() and (p / 'output/result.json').exists()
        assert (p / 'output/command.log').exists()
        if outcome == 'salvaged':
            index, = shed_index(state)
            destination = Path(index['salvaged'])
            note = json.loads((p / 'output/upload/salvaged.json').read_text())
            saved = json.loads((destination / 'MANIFEST.json').read_text())
            assert note['salvaged'] == str(destination) and saved['archive_sha256'] == evidence['source_sha256']
            assert destination.parent == state / 'salvaged' and saved['reason'] == evidence['upload_reason']
            assert bool(saved['files']) == (kind == 'dirty') and saved['bundle'], saved
            assert saved['worktree'] == str((p / 'work').resolve()), saved
            for entry in [destination, *destination.rglob('*')]:
                assert stat.S_IMODE(entry.stat().st_mode) == (0o700 if entry.is_dir() else 0o600), entry
            assert not any(entry.name in ('.env', '.npmrc') for entry in destination.rglob('*'))
            assert (p / 'output/upload/.fm-boat-claim').exists()
            assert reap(env).returncode == 0 and shed_index(state) == [index]
            assert not (state / 'salvage-held.json').exists() or json.loads(
                (state / 'salvage-held.json').read_text())['uploads'] == []
        else:
            assert not (p / 'output/upload').exists() and shed_index(state) == []
        empty(state)
    print('ok - a confirmed upload deletes its own archive before the command, salvaging a kept one first')

    for name, settings, code in (('transport', {'transport_failed': True}, 74),
                                 ('push', {'push_failed': True}, 74)):
        for kind, outcome in (('clean-pushed', 'deleted'), ('dirty', 'salvaged')):
            p, state, env = shed_case(name + '-' + kind, kind, settings)
            r = launch(p, env, 'echo ran')
            evidence = result(p)
            assert r.returncode == code and evidence['kind'] in ('adapter-error', 'execution-unknown'), (
                name, kind, r.stderr, evidence)
            assert evidence['upload_archive'] == outcome, (name, kind, evidence)
            assert not (p / 'output/upload/source.tar.gz').exists()
            assert evidence['source_sha256'] and evidence['upload_bytes'] > 0
            empty(state)
    p, state, env = shed_case('stopped', 'dirty')
    (state / 'STOP').write_text('')
    r = launch(p, env)
    evidence = result(p)
    assert r.returncode == 75 and evidence['kind'] == 'unavailable', (r.stderr, evidence)
    assert evidence['upload_archive'] == 'salvaged' and not (p / 'output/upload/source.tar.gz').exists()
    print('ok - failed runs delete or salvage their own archive as they end, with their result unchanged')

    p, state, env = shed_case('interrupted', 'unpushed-commit', {'new_seconds': 20})
    child = launch(p, env, wait=False)
    archive = p / 'output/upload/source.tar.gz'
    for _ in range(300):
        if (state / 'calls.jsonl').exists() and any(
                json.loads(line)[0] == 'new' for line in (state / 'calls.jsonl').read_text().splitlines()):
            break
        time.sleep(.1)
    assert archive.exists()
    child.send_signal(signal.SIGTERM)
    child.communicate(timeout=60)
    evidence = result(p)
    assert child.returncode != 0 and evidence['kind'] != 'completed', evidence
    assert evidence['upload_archive'] == 'salvaged' and not archive.exists(), evidence
    assert (p / 'output/upload/salvaged.json').exists()
    print('ok - a run stopped before its upload salvages and deletes its archive as it ends')

    p, state, env = shed_case('salvage-fails', 'dirty')
    (state / 'salvaged').write_text('not a directory')
    r = launch(p, env, 'echo ran')
    evidence = result(p)
    assert r.returncode == 0 and evidence['kind'] == 'completed' and r.stdout == b'ran\n', (r.stderr, evidence)
    assert evidence['upload_archive'] == 'kept' and (p / 'output/upload/source.tar.gz').exists(), evidence
    assert r.stderr.count(b'boat-offload: kept upload archive ') == 1, r.stderr
    assert not shed_index(state)[0].get('salvaged')
    empty(state)
    print('ok - a kept archive whose salvage cannot be made stays for the sweep with one warning')

    p, state, env = shed_case('delete-fails', 'clean-pushed', {'new_seconds': 3})
    child = launch(p, env, 'exit 0', wait=False)
    upload = p / 'output/upload'
    for _ in range(300):
        if (upload / 'source.tar.gz').exists() and (upload / '.fm-boat-claim').exists():
            break
        time.sleep(.05)
    upload.chmod(0o500)
    try:
        out, err = child.communicate(timeout=60)
    finally:
        upload.chmod(0o700)
    evidence = result(p)
    assert child.returncode == 0 and evidence['kind'] == 'completed', (err, evidence)
    assert evidence['upload_archive'] == 'delete-failed', evidence
    assert err.count(b'boat-offload: could not delete upload archive ') == 1, err
    assert (upload / 'source.tar.gz').exists()
    print('ok - a failed archive delete warns and leaves the run result as it was')

    p, state, env = shed_case('leftover', 'dirty')
    assert launch(p, env).returncode == 0 and result(p)['upload_archive'] == 'salvaged'
    (p / 'output/upload/source.tar.gz').write_bytes(b'left behind')
    assert reap(env).returncode == 0 and not (p / 'output/upload/source.tar.gz').exists()
    print('ok - a sweep removes an archive whose salvage exists but whose own delete failed')

    def backdate(state, days=15):
        stamp = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(days=days)
        for manifest in sorted((state / 'salvaged').glob('*/MANIFEST.json'))[:1]:
            saved = json.loads(manifest.read_text())
            saved['saved_at'] = stamp.isoformat(timespec='seconds')
            manifest.write_text(json.dumps(saved))
            return manifest.parent
        raise AssertionError('no salvage')

    def expire(env, state):
        (state / 'salvage-expiry.stamp').unlink(missing_ok=True)
        return reap(env)

    p, state, env = shed_case('expire-newer', 'dirty')
    assert launch(p, env).returncode == 0
    old = backdate(state)
    assert next_run(p, env).returncode == 0
    assert len(list((state / 'salvaged').iterdir())) == 2
    r = expire(env, state)
    assert r.returncode == 0 and not old.exists() and len(list((state / 'salvaged').iterdir())) == 1, r.stderr
    assert not (state / 'uploads' / (old.name + '.json')).exists()
    assert json.loads((state / 'salvage-old.json').read_text())['salvages'] == [] if (
        state / 'salvage-old.json').exists() else True

    p, state, env = shed_case('expire-github', 'dirty')
    assert launch(p, env).returncode == 0
    old = backdate(state)
    git(p / 'work', 'update-ref', 'refs/remotes/origin/feature', 'HEAD')
    r = expire(env, state)
    assert r.returncode == 0 and old.exists(), r.stderr
    git(p / 'work', 'commit', '-qam', 'the salvaged edits')
    git(p / 'work', 'update-ref', 'refs/remotes/origin/main', 'HEAD')
    r = expire(env, state)
    assert r.returncode == 0 and not old.exists() and not list((state / 'salvaged').glob('.*')), r.stderr

    p, state, env = shed_case('expire-bundle-ref', 'dirty')
    assert launch(p, env).returncode == 0
    old = backdate(state)
    work = p / 'work'
    git(work, 'commit', '-qam', 'the salvaged edits')
    git(work, 'update-ref', 'refs/remotes/origin/main', 'HEAD')
    git(work, 'checkout', '-qb', 'side')
    (work / 'side.txt').write_text('only on a side branch\n')
    git(work, 'add', 'side.txt')
    git(work, 'commit', '-qm', 'side')
    side = git(work, 'rev-parse', 'HEAD').stdout.decode().strip()
    git(work, 'checkout', '-q', '-')
    manifest = json.loads((old / 'MANIFEST.json').read_text())
    manifest['bundle'] = dict(manifest.get('bundle') or {}, refs={'refs/heads/side': side})
    (old / 'MANIFEST.json').write_text(json.dumps(manifest))
    r = expire(env, state)
    assert r.returncode == 0 and old.exists() and (old / '.pushed-check').exists(), r.stderr

    p, state, env = shed_case('expire-git-error', 'dirty')
    assert launch(p, env).returncode == 0
    old = backdate(state)
    manifest = json.loads((old / 'MANIFEST.json').read_text())
    manifest['git_dir'] = str(p / 'missing-repository')
    (old / 'MANIFEST.json').write_text(json.dumps(manifest))
    r = expire(env, state)
    assert r.returncode == 0 and old.exists() and not (old / '.pushed-check').exists(), r.stderr
    assert [entry['id'] for entry in json.loads((state / 'salvage-old.json').read_text())['salvages']] == [old.name]

    p, state, env = shed_case('expire-archive-left', 'dirty')
    assert launch(p, env).returncode == 0
    old = backdate(state)
    assert next_run(p, env).returncode == 0
    index = state / 'uploads' / (old.name + '.json')
    record = json.loads(index.read_text())
    record['output'] = str(p / 'output-1')
    index.write_text(json.dumps(record))
    left = p / 'output-1/upload'
    (left / 'source.tar.gz').write_bytes(b'left behind')
    (left / '.fm-boat-claim').write_text('{}')
    r = expire(env, state)
    assert r.returncode == 0 and old.exists() and (state / 'uploads' / (old.name + '.json')).exists(), r.stderr
    assert old.name in [entry['id'] for entry in json.loads((state / 'salvage-old.json').read_text())['salvages']]

    for name, change in (('mode', 'chmod'), ('deletion', 'restore')):
        p, state, env = shed_case('expire-' + name, 'clean-pushed')
        work = p / 'work'
        if change == 'chmod':
            (work / 'tracked.txt').chmod(0o755)
        else:
            (work / 'deleted.txt').unlink()
        assert launch(p, env).returncode == 0 and result(p)['upload_archive'] == 'salvaged', result(p)
        old = backdate(state)
        r = expire(env, state)
        assert r.returncode == 0 and old.exists(), (name, r.stderr)
        assert (old / '.pushed-check').exists()
    print('ok - only the default branch with the same files, modes and deletions counts as pushed')

    p, state, env = shed_case('expire-unsaved', 'dirty')
    assert launch(p, env).returncode == 0
    old = backdate(state)
    git(p / 'work', 'update-ref', 'refs/remotes/origin/feature', 'HEAD')
    r = expire(env, state)
    assert r.returncode == 0 and old.exists(), r.stderr
    listed = json.loads((state / 'salvage-old.json').read_text())['salvages']
    assert [(entry['id'], entry['worktree']) for entry in listed] == [(old.name, str((p / 'work').resolve()))]
    assert listed[0]['bytes'] > 0
    assert b'1 salvages older than 14 days are not on GitHub' in r.stderr, r.stderr
    assert str((p / 'work').resolve()).encode() in r.stderr
    r = expire(env, state)
    assert r.returncode == 0 and old.exists() and b'older than 14 days' not in r.stderr, r.stderr
    print('ok - a salvage older than 14 days goes once a newer one or GitHub covers it; others stay and are listed weekly')

    if sys.platform.startswith('linux'):
        p, state, env = shed_case('reuse-fallback', 'dirty')
        env = managed(p, env)
        try:
            assert launch(p, env).returncode == 0
            (state / 'fixture.json').write_text(json.dumps(dict(push_failed_once=True)))
            r = next_run(p, env, 'echo again')
            evidence = result(p)
            assert r.returncode == 0 and evidence['reuse_fallback'], (r.stderr, evidence)
            assert evidence['upload_archive'] == 'salvaged', evidence
            assert evidence['source_sha256'] in uploaded(state, evidence)
            assert not (p / 'output/upload/source.tar.gz').exists()
        finally:
            assert cleanup_task(env).returncode == 0
        print('ok - a reuse fallback uploads again before the archive is salvaged and deleted')


if sys.argv[2:] in ([], ['--shed-upload']):
    shed_cases()
if sys.argv[2:] == ['--shed-upload']:
    sys.exit(0)

no_git = base / 'remote-without-git'
no_git.mkdir()
for tool in ('bash', 'sh', 'tar', 'gzip', 'stat', 'sha256sum', 'mkdir', 'timeout', 'cat',
             'env', 'rm', 'touch', 'printf'):
    (no_git / tool).symlink_to(shutil.which(tool))
for remote_git in (False, True):
    for history_mode in ('synthetic', 'depth', 'manifest'):
        for wrapper in (False, True):
            p, state, env = case('git-availability-' + str(remote_git) + '-' + history_mode + '-' + str(wrapper),
                                 {} if remote_git else {'remote_path': str(no_git)}, clean_history=True)
            work = p / 'work'
            git(work, 'update-ref', 'refs/remotes/origin/main', 'HEAD')
            options = ()
            if history_mode == 'depth':
                options = ('--history-depth', '1')
            elif history_mode == 'manifest':
                head = git(work, 'rev-parse', 'HEAD').stdout.decode().strip()
                head_ref = git(work, 'symbolic-ref', 'HEAD').stdout.decode().strip()
                history = p / 'history.json'
                history.write_text(json.dumps(dict(schema='fm-boat-history.v1', source=str(work),
                    head=head, head_ref=head_ref, depth=1, objects=[], templates=[],
                    refs={'refs/remotes/origin/main': {'ref': head_ref, 'oid': head}})))
                options = ('--history-input', str(history))
            repository_expected = remote_git or history_mode != 'synthetic'
            command = ('test ' + ('-d' if repository_expected else '! -e') +
                       ' .git && touch command-ran')
            if remote_git:
                command += ' && git rev-parse --verify HEAD && git rev-parse --verify origin/main'
            if wrapper:
                for name in ('FM_BOAT_TEST_HISTORY_DEPTH', 'FM_BOAT_TEST_HISTORY_INPUT', 'FM_BOAT_TYPE'):
                    env.pop(name, None)
                if options:
                    env['FM_BOAT_TEST_HISTORY_' + ('DEPTH' if history_mode == 'depth' else 'INPUT')] = options[1]
                env['FM_BOAT_TEST_LOCAL_FALLBACK'] = '0'
                r = subprocess.run(['bash', str(repo / 'bin/fm-boat-test-wrapper.sh'), command],
                                   cwd=work, env=env, capture_output=True, timeout=30)
                evidence_path, = (p / '.fm-test-scratch').glob('fm-boat-test.*/boat-*/result.json')
                evidence = json.loads(evidence_path.read_text())
            else:
                r = launch(p, env, command, options)
                evidence = result(p)
            assert r.returncode == 0, (remote_git, history_mode, wrapper, r.stderr, evidence)
            assert (state / 'bx_fixture0/fm-job/source/command-ran').exists()
            assert evidence['history'] == ('synthetic' if history_mode == 'synthetic' else 'screened'), evidence
            empty(state)
print('ok - direct and wrapper commands run with or without remote git in synthetic, depth and manifest modes')
if sys.argv[2:] == ['--git-availability']:
    sys.exit(0)

def multi(name, first=None, second=None, caps='live_cap=6 pending_cap=6 daily_cap=170'):
    p, state, env = case(name, first)
    other = state / 'account-2'
    other.mkdir()
    (other / 'fixture.json').write_text(json.dumps(second or {}))
    key1 = Path(env['HOME']) / '.config/boat/api-key'
    key2 = Path(env['HOME']) / 'second-account'
    key2.write_text('boat_fixture_second')
    config = p / 'home/config/boat-keys'
    config.parent.mkdir()
    config.write_text('# Ordered accounts\n~/.config/boat/api-key\n' +
                      shlex.quote(str(key2)) + ' ' + caps + '\n')
    return p, state, other, env, key1, key2, config


def calls(state):
    path = state / 'calls.jsonl'
    return [json.loads(line)[0] for line in path.read_text().splitlines()] if path.exists() else []


for paid_index in (0, 1):
    settings = dict(day_remaining=0, minute_remaining=10, hour_remaining=10,
                    nextStartDollars=0.03)
    p, state, other, env, key1, key2, config = multi(
        'paid-account-aggregation-' + str(paid_index), settings, settings)
    config.write_text(''.join(
        shlex.quote(str(key)) + (' paid_daily_usd=0.03' if index == paid_index else '') + '\n'
        for index, key in enumerate((key1, key2))))
    assert launch(p, env).returncode == 0
    daily_before = {path: path.read_bytes() for path in state.glob('daily*.json')}
    assert len(daily_before) == 1
    assert json.loads(next(iter(daily_before.values())))['paid_usd'] == '0.03'
    r = next_run(p, env)
    assert r.returncode == 75, r.stderr
    body = result(p)
    assert body['kind'] == 'unavailable'
    assert body['error'] == 'paid daily cap reached', body
    assert body['boat_unavailable'] == 'paid daily cap reached', body
    assert b'paid daily cap reached' in r.stderr
    assert {path: path.read_bytes() for path in state.glob('daily*.json')} == daily_before
    assert calls(state).count('new') + calls(other).count('new') == 1
    if paid_index == 0:
        (other / 'fixture.json').write_text(json.dumps({'remaining': 10}))
        r = next_run(p, env)
        assert r.returncode == 0, r.stderr
        assert result(p)['kind'] == 'completed'
        jobs = [json.loads(path.read_text()) for path in (state / 'jobs').glob('*.json')]
        assert any(job.get('vm_id') and job.get('account_key_file') == str(key2)
                   and job['cleanup'] == 'deleted' for job in jobs)
        assert calls(state).count('new') == 1
        assert calls(other).count('new') == 1
print('ok - paid cap reasons survive both account orders and permit later-account fallback')
if sys.argv[2:] == ['--paid-account-aggregation']:
    sys.exit(0)


def reserved(state, key, count):
    for i in range(count):
        (state / 'jobs' / ('reserved-' + str(i) + '.json')).write_text(json.dumps({
            'account_key_file': str(key), 'cleanup': 'pending', 'create_started': False}))


def upstash_case(name, boat_settings=None, upstash_settings=None):
    p, state, env = case('upstash-' + name, boat_settings or {'remaining': 0})
    (state / 'upstash.json').write_text(json.dumps(upstash_settings or {}))
    key = Path(env['HOME']) / '.config/upstash/box-api-key'
    key.parent.mkdir(parents=True)
    key.write_text('upstash_fixture_secret')
    key.chmod(0o600)
    env.update(PYTHONPATH=str(repo / 'tests/fixtures'), FM_UPSTASH_FIXTURE_ROOT=str(state))
    return p, state, env

def upstash_calls(state):
    path = state / 'upstash-calls.jsonl'
    return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

def selected_account_cases():
    def enable_upstash(state, env):
        key = Path(env['HOME']) / '.config/upstash/box-api-key'
        key.parent.mkdir(parents=True)
        key.write_text('upstash_fixture_secret')
        key.chmod(0o600)
        (state / 'upstash.json').write_text('{}')
        env.update(PYTHONPATH=str(repo / 'tests/fixtures'), FM_UPSTASH_FIXTURE_ROOT=str(state))

    for name, settings, expected in [
        ('minute', {'minute_remaining': 0}, 75),
        ('hour', {'hour_remaining': 0}, 75),
        ('day', {'day_remaining': 0}, 75),
        ('paid', {'nextStartDollars': 1}, 75),
        ('disabled', {'canStart': False}, 75),
        ('offline', {'unreachable': True}, 69),
        ('malformed-limits', {'malformed_limits': True}, 69),
        ('pending', {}, 75),
        ('live', {}, 75),
        ('daily', {}, 75),
        ('missing-key', {}, 69),
    ]:
        p, state, other, env, key1, key2, config = multi('selected-refusal-' + name, settings)
        enable_upstash(state, env)
        if name == 'pending':
            reserved(state, key1, 2)
        elif name == 'live':
            (state / 'fake-vms.json').write_text(json.dumps([
                {'id': 'bx_foreign1'}, {'id': 'bx_foreign2'}]))
        elif name == 'daily':
            today = datetime.datetime.now(datetime.timezone.utc).date().isoformat()
            (state / 'daily.json').write_text(json.dumps({'date': today, 'attempts': 75}))
        elif name == 'missing-key':
            key1.unlink()
        r = launch(p, env, 'echo must-not-run', options=('--boat-account', str(key1)))
        assert r.returncode == expected, (name, r.stderr)
        assert result(p)['kind'] == 'refused' and result(p)['remote_exit'] is None
        assert b'must-not-run' not in r.stdout
        assert 'new' not in calls(state) and not calls(other) and not upstash_calls(state)
        check = subprocess.run(['bash', str(repo / 'bin/fm-boat-run.sh'), 'check-result',
                                '--worktree', str(p / 'work'), '--result', str(p / 'output/result.json'),
                                '--exit', str(r.returncode)], env=env, capture_output=True, timeout=10)
        assert check.returncode == 0 and check.stdout.strip() == b'adapter-failure', check.stderr
    print('ok - selected-account budget, capacity and availability refusals never probe another account or Upstash and forbid local fallback')

    for selected in ('', 'relative-key', 'unknown', 'disallowed-type'):
        p, state, other, env, key1, key2, config = multi('selected-invalid-' + selected)
        enable_upstash(state, env)
        value = str(key1) if selected == 'disallowed-type' else (
            str(p / 'unknown-key') if selected == 'unknown' else selected)
        options = ('--boat-account', value) + (('--type', 'large') if selected == 'disallowed-type' else ())
        r = launch(p, env, options=options)
        assert r.returncode == 2, (selected, r.stderr)
        assert not calls(state) and not calls(other) and not upstash_calls(state)
        assert not list((state / 'jobs').glob('*.json'))
    print('ok - malformed, unknown and type-ineligible selections fail before allocation')

    p, state, other, env, key1, key2, config = multi('selected-second')
    enable_upstash(state, env)
    tracked_key = p / 'work/tracked.txt'
    tracked_key.write_text(key1.read_text())
    config.write_text(str(tracked_key) + '\n' + str(key2) + '\n')
    r = launch(p, env, 'test ! -e tracked.txt; echo selected', options=('--boat-account', str(key2)))
    assert r.returncode == 0, r.stderr
    assert not calls(state) and creates(other) == 1 and not upstash_calls(state)
    assert json.loads((other / 'uploaded.json').read_text()) == []
    empty(other)
    print('ok - selecting the second configured account skips the first while screening every configured key')

    for selected in (False, True):
        p, state, other, env, key1, key2, config = multi('selected-control-' + str(selected), {'remaining': 0})
        enable_upstash(state, env)
        options = ('--boat-account', str(key1)) if selected else ()
        r = launch(p, env, options=options)
        assert r.returncode == (75 if selected else 0), r.stderr
        assert ('new' in calls(other)) == (not selected)
        assert not upstash_calls(state)
        if not selected:
            empty(other)
    p, state, env = upstash_case('selected-control')
    r = launch(p, env)
    assert r.returncode == 0 and result(p)['provider'] == 'upstash', r.stderr
    assert [x['operation'] for x in upstash_calls(state)].count('create') == 1
    print('ok - omitting selection preserves ordered Boat account and Upstash fallback')

    p, state, env = upstash_case('selected-lost-create', {'lost_create': True})
    key = Path(env['HOME']) / '.config/boat/api-key'
    r = launch(p, env, options=('--boat-account', str(key)))
    assert r.returncode != 0 and result(p)['kind'] == 'adapter-error', r.stderr
    assert creates(state) == 1 and not upstash_calls(state)
    empty(state)
    print('ok - selected-account unknown create preserves exact cleanup and never retries another provider')

    if sys.platform.startswith('linux'):
        p, state, other, env, key1, key2, config = multi('selected-owned')
        env = managed(p, env)
        options = ('--boat-account', '~/.config/boat/api-key')
        try:
            r = launch(p, env, options=options)
            assert r.returncode == 0 and result(p)['cleanup'] == 'retained', r.stderr
            first = result(p)
            record = next((state / 'jobs').glob('task-*.json'))
            job = json.loads(record.read_text())
            assert job['owner']['generation'] == 'generation-1' and job['ttl'] == 7200
            before = calls(state)
            r = next_run(p, env, options=('--boat-account', str(key2)))
            assert r.returncode == 70 and b'differs from existing lease' in r.stderr
            assert calls(state) == before and not calls(other)
            assert json.loads(record.read_text()) == job
            r = next_run(p, env, options=options + ('--reuse-only',))
            assert r.returncode == 0 and result(p)['reused'], r.stderr
            assert result(p)['vm_id'] == first['vm_id'] and creates(state) == 1
            stale = dict(env, FM_TASK_GENERATION='stale')
            before = calls(state)
            r = next_run(p, stale, options=options)
            assert r.returncode == 70 and calls(state) == before and not calls(other)
        finally:
            assert cleanup_task(env).returncode == 0
            empty(state)
        print('ok - selected-account owned reuse preserves generation, finite TTL and cleanup; a foreign account lease refuses untouched')

    p, state, other, env, key1, key2, config = multi('selected-no-local', {'remaining': 0})
    enable_upstash(state, env)
    consumer = p / 'consumer'
    consumer.mkdir()
    (consumer / 'fm-boat-test-wrapper.sh').write_bytes((repo / 'bin/fm-boat-test-wrapper.sh').read_bytes())
    adapter = consumer / 'fm-boat-run.sh'
    adapter.write_text('#!/bin/bash\nif [[ $1 == run ]]; then shift; exec bash ' +
                       shlex.quote(str(repo / 'bin/fm-boat-run.sh')) + ' run --boat-account ' +
                       shlex.quote(str(key1)) + ' "$@"; fi\nexec bash ' +
                       shlex.quote(str(repo / 'bin/fm-boat-run.sh')) + ' "$@"\n')
    adapter.chmod(0o755)
    local = consumer / 'fm-build-lock.py'
    local.write_text('#!/bin/sh\ntouch ' + shlex.quote(str(p / 'local-fallback')) + '\nexit 99\n')
    local.chmod(0o755)
    r = subprocess.run(['bash', str(consumer / 'fm-boat-test-wrapper.sh'), 'echo must-not-run'],
                       cwd=p / 'work', env=env, capture_output=True, timeout=30)
    assert r.returncode == 75 and not (p / 'local-fallback').exists(), r.stderr
    assert not calls(other) and not upstash_calls(state)
    print('ok - the real Test wrapper refuses selected-account failure without local execution')


selected_account_cases()
if sys.argv[2:] == ['--selected-account']:
    sys.exit(0)


def permission_case(name, boundary, settings=None, reused=False):
    p, state, env = case(name, settings)
    env = managed(p, env)
    if reused:
        assert launch(p, env).returncode == 0
        (p / 'output').rename(p / 'initial-output')
    prefix = '''import errno,json,os,signal,subprocess,sys
original_wait = subprocess.Popen.wait
def waited(self, *args, **kwargs):
    code = original_wait(self, *args, **kwargs)
    if self.args[0] == 'timeout':
        def denied(target, number):
            owned = int((root/'source/child.pid').read_text())
            assert number == signal.SIGKILL
            assert os.getpgid(owned) == target if BOUNDARY == 'killpg' else target == owned
            if BOUNDARY == 'kill':
                assert os.getsid(owned) == os.getpgid(owned) == owned
                assert b'FM_BOAT_RUN_TOKEN=' not in open('/proc/'+str(owned)+'/environ', 'rb').read()
            print(json.dumps(dict(injected=BOUNDARY, target=target,
                effective_uid=os.geteuid(), survivor_uid=os.stat('/proc/'+str(owned)).st_uid)),
                file=sys.stderr, flush=True)
            raise PermissionError(errno.EPERM, 'injected signal permission refusal')
        setattr(os, BOUNDARY, denied)
    return code
subprocess.Popen.wait = waited
'''.replace('BOUNDARY', repr(boundary))
    shim = p / 'signal-cli.py'
    shim.write_text('''import runpy,subprocess,sys
fixture = sys.argv.pop(1)
original_popen = subprocess.Popen
def start(argv, *args, **kwargs):
    if len(argv) > 4 and argv[:2] == ['python3', '-c'] and argv[4] == 'run':
        argv = list(argv)
        argv[2] = PREFIX + argv[2]
    return original_popen(argv, *args, **kwargs)
subprocess.Popen = start
runpy.run_path(fixture, run_name='__main__')
'''.replace('PREFIX', repr(prefix)))
    (p / 'boat').write_text('#!/bin/sh\nexec python3 ' + shlex.join(
        [str(shim), str(fixture), str(state)]) + ' "$@"\n')
    survivor = 'sleep 2 >/dev/null 2>&1 & echo $! > child.pid'
    if boundary == 'kill':
        survivor = ('mkfifo ready; setsid env -i PATH="$PATH" sh -c '
                    "'echo $$ > ready; exec sleep 2' >/dev/null 2>&1 & "
                    'read -r pid < ready; echo "$pid" > child.pid')
    r = launch(p, env, 'echo dispatch >> dispatched; echo preserved-output; ' +
               survivor + '; exit 7')
    remote = state / 'bx_fixture0/fm-job/source'
    assert (remote / 'dispatched').read_text() == 'dispatch\n'
    recorded_calls = [json.loads(line) for line in (state / 'calls.jsonl').read_text().splitlines()]
    assert creates(state) == 1
    assert sum(call[0] == 'exec' and '--stream' in call for call in recorded_calls) == (2 if reused else 1)
    assert all(call[call.index('--ttl') + 1] == '7200' for call in recorded_calls if call[0] == 'new')
    pid = int((remote / 'child.pid').read_text())
    path = Path('/proc') / str(pid) / 'stat'
    deadline = time.monotonic() + 4
    while path.exists() and time.monotonic() < deadline:
        if path.read_text().rsplit(')', 1)[1].split()[0] == 'Z':
            break
        time.sleep(.05)
    assert not path.exists() or path.read_text().rsplit(')', 1)[1].split()[0] == 'Z', pid
    return p, state, env, r

def copy_completeness_cases():
    template = ('COMPANY_NAME="Vercel Inc."\nSITE_NAME="Next.js Commerce"\n'
                'SHOPIFY_STORE_DOMAIN="[your-shopify-store-subdomain].myshopify.com"\n'
                '# bearer token, which core answers 401. Use the origin directly.\n'
                'MAIL_API_URL=https://metaplanet.jp\nREQUIRE_SECRET_IN_DEV=false\n'
                'SHOP_BASE_CURRENCY=JPY\nUSE_IN_MEMORY_TRACKER=false\n'
                'VERBOSE_CART_DISCOUNT_DEBUG=false\nSERVER_LOG_LEVEL=INFO\n'
                'SERVER_LOG_FORMAT=human\nNEXT_PUBLIC_CLIENT_LOG_ENABLED=false\n'
                'NEXT_PUBLIC_CLIENT_LOG_LEVEL=INFO\nNEXT_PUBLIC_CLIENT_LOG_FORMAT=human\n'
                'NEXT_PUBLIC_DEBUG_AUTO_LOG=false\nNEXT_PUBLIC_DEBUG_LOG_INTERVAL=5000\n'
                '# Debug log API secret (required for POST and GET requests to /api/debug-logs, passed as ?secret=)\n'
                'SHOPIFY_STOREFRONT_ACCESS_TOKEN=\n')
    for mode in ('depth', 'input'):
        p, state, env = case('copy-complete-' + mode, clean_history=True)
        work = p / 'work'
        (work / '.env.example').write_text('API_TOKEN=\n')
        target = work / 'apps/planetgear/.env.example'
        target.parent.mkdir(parents=True)
        target.write_text(template)
        git(work, 'add', '--all')
        git(work, 'commit', '-qm', 'reviewed templates')
        common = git(work, 'rev-parse', 'HEAD').stdout.decode().strip()
        git(work, 'checkout', '-qb', 'main-input')
        (work / 'main.txt').write_text('main change\n')
        (work / '.env.example').write_text('API_TOKEN=\nURL=\n')
        git(work, 'add', '--all')
        git(work, 'commit', '-qm', 'main')
        main = git(work, 'rev-parse', 'HEAD').stdout.decode().strip()
        git(work, 'update-ref', 'refs/remotes/origin/main', main)
        git(work, 'checkout', '-qb', 'feature-input', common)
        (work / 'feature.txt').write_text('feature change\n')
        git(work, 'add', '--all')
        git(work, 'commit', '-qm', 'feature')
        head = git(work, 'rev-parse', 'HEAD').stdout.decode().strip()
        value = dict(schema='fm-boat-history.v1', source=str(work), head=head,
                     head_ref='refs/heads/feature-input', refs={'refs/remotes/origin/main':
                     {'ref': 'refs/heads/main-input', 'oid': main}}, depth=1, objects=[], templates=[])
        path = p / 'history.json'
        path.write_text(json.dumps(value))
        options = ('--history-depth', '1') if mode == 'depth' else ('--history-input', str(path))
        refused = launch(p, env, options=options)
        assert refused.returncode == 2 and b'merge ancestry incomplete' in refused.stderr, refused.stderr
        assert not (state / 'calls.jsonl').exists()
        assert not (p / 'output/upload/source.tar.gz').exists()
        value['depth'] = 2
        path.write_text(json.dumps(value))
        options = ('--history-depth', '2') if mode == 'depth' else ('--history-input', str(path))
        check = f"""import pathlib,subprocess
subprocess.run(['git','clone','--quiet','--shared','--no-checkout','.', '../copy'],check=True)
def git(*args): return subprocess.check_output(['git','-C','../copy',*args]).decode().strip()
git('update-ref','refs/remotes/origin/main',{main!r})
git('checkout','--quiet','--detach',{head!r})
git('-c','user.name=Fixture','-c','user.email=fixture@example.invalid','merge','--quiet','--no-ff','--no-edit',{main!r})
assert git('rev-parse','HEAD^1') == {head!r}
assert git('rev-parse','HEAD^2') == {main!r}
assert pathlib.Path('../copy/apps/planetgear/.env.example').read_text() == {template!r}
assert pathlib.Path('../copy/.env.example').read_text() == 'API_TOKEN=\\nURL=\\n'
assert git('status','--porcelain') == ''
assert git('fsck','--full','--no-reflogs') == ''
"""
        r = next_run(p, env, 'python3 -c ' + shlex.quote(check), options)
        assert r.returncode == 0, (r.stdout, r.stderr, result(p))
        assert result(p)['history'] == 'screened'
        assert json.loads((p / 'output/upload/history-exclusions.json').read_text())['objects'] == []
        empty(state)
    print('ok - depth and pinned archives retain reviewed defaults and exact head/main through clone, checkout and merge')

    rejected = [
        ('.env', 'API_TOKEN=never-print-rejected\n'),
        ('.env', 'working edit\n'),
        ('.env.local', 'API_TOKEN=never-print-rejected\n'),
        ('other/.env.example', 'API_TOKEN=\n'),
        ('tests/fixture.env', 'API_SECRET=never-print-rejected\n'),
        ('.env.example', 'UNKNOWN_SECRET=never-print-rejected\n'),
        ('.env.example', '# bearer never-print-rejected\n'),
        ('.env.example', '# -----BEGIN PRIVATE KEY-----\n'),
        ('.env.example', '# ghp_012345678901234567890123\n'),
        ('apps/planetgear/.env.example', 'SERVER_LOG_LEVEL=never-print-rejected\n'),
        ('apps/planetgear/.env.example', template + 'UNKNOWN_SECRET=never-print-rejected\n'),
        ('apps/planetgear/.env.example', template.replace('bearer token,', 'bearer never-print-rejected,')),
        ('apps/planetgear/.env.example', template.replace('?secret=)', '?secret=never-print-rejected)')),
    ]
    for i, (selected, contents) in enumerate(rejected):
        p, state, env = case('copy-refused-' + str(i), clean_history=True)
        work = p / 'work'
        target = work / selected
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(contents)
        git(work, 'add', '--force', '--all')
        git(work, 'commit', '-qm', 'unsafe selected snapshot')
        head = git(work, 'rev-parse', 'HEAD').stdout.decode().strip()
        oid = git(work, 'rev-parse', 'HEAD:' + selected).stdout.decode().strip()
        # Historical bytes must pass independently of the working tree.
        target.unlink()
        git(work, 'update-ref', 'refs/remotes/origin/main', head)
        r = launch(p, env, options=('--history-depth', '1'))
        assert r.returncode == 2, (selected, r.stderr)
        assert not (state / 'calls.jsonl').exists()
        assert not (p / 'output/upload/source.tar.gz').exists()
        evidence = json.loads((p / 'output/upload/history-exclusions.json').read_text())
        assert any(item['oid'] == oid and item['path'] == selected and item['commit'] == head
                   for item in evidence['objects']), evidence
        assert b'never-print-rejected' not in r.stdout + r.stderr + (p / 'output/result.json').read_bytes()
        assert 'never-print-rejected' not in json.dumps(evidence)
    print('ok - incomplete selected closure refuses before any provider call with content-free object/path/commit/rule evidence')


def merge_ancestry_cases():
    for mode in ('depth', 'input'):
        for reverse in (False, True):
            p, state, env = case('concealed-ancestor-' + mode + '-' + str(reverse), clean_history=True)
            work = p / 'work'
            git(work, 'reset', '--hard', 'HEAD')
            a = git(work, 'rev-parse', 'HEAD').stdout.decode().strip()
            original_tree = git(work, 'rev-parse', 'HEAD^{tree}').stdout.decode().strip()
            (work / 'tracked.txt').write_text('ancestor change\n')
            git(work, 'add', 'tracked.txt')
            changed_tree = git(work, 'write-tree').stdout.decode().strip()
            def commit(tree, label, *parents):
                args = [arg for parent in parents for arg in ('-p', parent)]
                return git(work, 'commit-tree', tree, *args, '-m', label).stdout.decode().strip()
            b = commit(changed_tree, 'B', a)
            y = commit(original_tree, 'Y', b)
            x = commit(original_tree, 'X', y)
            m = commit(original_tree, 'M', a, x)
            h = commit(changed_tree, 'H', b)
            head, main = (m, h) if reverse else (h, m)
            assert git(work, 'merge-base', '--all', head, main).stdout.decode().strip() == b
            git(work, 'checkout', '-qB', 'feature-input', head)
            git(work, 'update-ref', 'refs/heads/main-input', main)
            git(work, 'update-ref', 'refs/remotes/origin/main', main)
            manifest = dict(schema='fm-boat-history.v1', source=str(work), head=head,
                            head_ref='refs/heads/feature-input', refs={'refs/remotes/origin/main':
                            {'ref': 'refs/heads/main-input', 'oid': main}}, depth=2, objects=[], templates=[])
            path = p / 'history.json'
            path.write_text(json.dumps(manifest))
            options = ('--history-depth', '2') if mode == 'depth' else ('--history-input', str(path))
            refused = launch(p, env, options=options)
            assert refused.returncode == 2 and b'merge ancestry incomplete' in refused.stderr, refused.stderr
            assert not (state / 'calls.jsonl').exists()
            assert not (p / 'output/upload/source.tar.gz').exists()
            manifest['depth'] = 3
            path.write_text(json.dumps(manifest))
            options = ('--history-depth', '3') if mode == 'depth' else ('--history-input', str(path))
            check = f"""import pathlib,subprocess
subprocess.run(['git','clone','--quiet','--shared','--no-checkout','.', '../copy'],check=True)
def git(*args): return subprocess.check_output(['git','-C','../copy',*args]).decode().strip()
assert git('merge-base','--all',{head!r},{main!r}) == {b!r}
git('checkout','--quiet','--detach',{head!r})
git('-c','user.name=Fixture','-c','user.email=fixture@example.invalid','merge','--quiet','--no-ff','--no-edit',{main!r})
assert pathlib.Path('../copy/tracked.txt').read_text() == 'committed\\n'
assert git('fsck','--full','--no-reflogs') == ''
"""
            completed = next_run(p, env, 'python3 -c ' + shlex.quote(check), options)
            assert completed.returncode == 0, (completed.stdout, completed.stderr, result(p))
            assert result(p)['history'] == 'screened'
            empty(state)
    print('ok - concealed merge ancestors refuse before provider calls; sufficient depth preserves merges in both directions and modes')


def history_screening_cases():
    for mode in ('depth', 'input'):
        for kind in ('commit', 'symlink'):
            for base_only in (False, True):
                p, state, env = case('screen-refusal-' + mode + '-' + kind + '-' + str(base_only), clean_history=True)
                work = p / 'work'
                start = git(work, 'rev-parse', 'HEAD').stdout.decode().strip()
                if kind == 'symlink':
                    (work / 'unsafe-link').symlink_to('../API_SECRET=history-never-print')
                    git(work, 'add', 'unsafe-link')
                git(work, 'commit', '-q', '--allow-empty', '-m',
                    'API_SECRET=history-never-print' if kind == 'commit' else 'unsafe historical link')
                unsafe = git(work, 'rev-parse', 'HEAD').stdout.decode().strip()
                if kind == 'symlink':
                    (work / 'unsafe-link').unlink()
                    git(work, 'add', '--all')
                git(work, 'commit', '-q', '--allow-empty', '-m', 'clean descendant')
                main = git(work, 'rev-parse', 'HEAD').stdout.decode().strip()
                git(work, 'branch', 'main-input', main)
                if base_only:
                    git(work, 'reset', '--hard', start)
                head = git(work, 'rev-parse', 'HEAD').stdout.decode().strip()
                git(work, 'branch', 'feature-input', head)
                git(work, 'update-ref', 'refs/remotes/origin/main', main)
                path = p / 'history.json'
                path.write_text(json.dumps(dict(schema='fm-boat-history.v1', source=str(work), head=head,
                    head_ref='refs/heads/feature-input', refs={'refs/remotes/origin/main':
                    {'ref': 'refs/heads/main-input', 'oid': main}}, depth=3, objects=[], templates=[])))
                options = ('--history-depth', '3') if mode == 'depth' else ('--history-input', str(path))
                refused = launch(p, env, options=options)
                assert refused.returncode == 2, refused.stderr
                assert not (state / 'calls.jsonl').exists()
                assert not (p / 'output/upload/source.tar.gz').exists()
                evidence = json.loads((p / 'output/upload/history-exclusions.json').read_text())
                assert any(item['commit'] == unsafe and item['rule'] ==
                           ('commit-content' if kind == 'commit' else 'symlink-target') for item in evidence['objects'])
                assert b'history-never-print' not in refused.stdout + refused.stderr + (p / 'output/result.json').read_bytes()
                assert 'history-never-print' not in json.dumps(evidence)
    for history_mode in (False, True):
        p, state, env = case('screen-preserved-link-' + str(history_mode), clean_history=True)
        work = p / 'work'
        (work / 'safe-link').symlink_to('tracked.txt')
        git(work, 'add', 'safe-link')
        git(work, 'commit', '-qm', 'safe link')
        git(work, 'update-ref', 'refs/remotes/origin/main', 'HEAD')
        options = ('--history-depth', '2') if history_mode else ()
        completed = launch(p, env, 'test -L safe-link && test "$(readlink safe-link)" = tracked.txt && test -f safe-link', options)
        assert completed.returncode == 0, completed.stderr
        assert result(p)['history'] == ('screened' if history_mode else 'synthetic')
        empty(state)
    print('ok - both history modes refuse unsafe ancestors on either root before provider calls; default synthetic mode and admitted links survive')


if '--history-screening' in sys.argv:
    history_screening_cases()
    merge_ancestry_cases()
    sys.exit(0)
history_screening_cases()


merge_ancestry_cases()
if '--merge-ancestry' in sys.argv:
    sys.exit(0)


copy_completeness_cases()
if '--copy-completeness' in sys.argv:
    sys.exit(0)

if sys.platform.startswith('linux'):
    sentinel = subprocess.Popen(['sleep', '90'])
    try:
        for boundary in ('killpg', 'kill'):
            for reused in (False, True):
                p, state, env, r = permission_case('permission-' + boundary + '-' + str(reused),
                                                  boundary, reused=reused)
                evidence = result(p)
                assert r.returncode == 74 and r.stdout == b'preserved-output\n', (r.stderr, evidence)
                assert evidence['kind'] == 'completed' and evidence['remote_exit'] == 7, evidence
                assert evidence['reused'] == reused and evidence['cleanup'] == 'deleted', evidence
                cleanup = evidence['process_cleanup']
                assert cleanup['state'] == 'refused' and cleanup['operation'] == boundary, cleanup
                assert cleanup['errno'] == 1 and cleanup['effective_uid'] == os.geteuid(), cleanup
                assert cleanup['target'] > 0 and evidence['lease']['state'] != 'idle', evidence
                assert b'injected' in (p / 'output/command.log').read_bytes()
                assert sentinel.poll() is None
                recorded_calls = [json.loads(line) for line in (state / 'calls.jsonl').read_text().splitlines()]
                assert [call[1] for call in recorded_calls if call[0] == 'delete'] == [evidence['vm_id']]
                empty(state)
        print('ok - injected post-wait group and adopted-child signal refusal preserves exit/output, deletes exact leases and never retries', flush=True)

        p, state, env, r = permission_case('permission-no-terminal', 'killpg',
                                           {'missing_terminal': True})
        assert r.returncode == 74 and result(p)['kind'] == 'execution-unknown', (r.stderr, result(p))
        assert result(p)['remote_exit'] is None and result(p)['cleanup'] == 'deleted'
        assert b'preserved-output' in (p / 'output/command.log').read_bytes()
        empty(state)
        print('ok - missing terminal evidence remains unknown after signal refusal and confirmed deletion', flush=True)

        p, state, env, r = permission_case('permission-delete-failed', 'killpg',
                                           {'delete_failed': True})
        evidence = result(p)
        assert r.returncode == 70 and evidence['cleanup'] == 'pending', (r.stderr, evidence)
        assert evidence['kind'] == 'completed' and evidence['remote_exit'] == 7, evidence
        job = json.loads(next((state / 'jobs').glob('*.json')).read_text())
        assert job['lease_state'] != 'idle' and job['ttl'] == 7200, job
        (state / 'fixture.json').write_text('{}')
        assert reap(env).returncode == 0 and creates(state) == 1
        empty(state)
        print('ok - unconfirmed deletion quarantines the lease and reap deletes it without execution', flush=True)
    finally:
        sentinel.terminate()
        sentinel.wait()

def launch_lost_response(p, state, env, fault):
    driver = p / 'lost-response.py'
    driver.write_text('''import importlib.util, pathlib, subprocess, sys, time
spec = importlib.util.spec_from_file_location('adapter', sys.argv.pop(1))
adapter = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = adapter
spec.loader.exec_module(adapter)
state = pathlib.Path(sys.argv.pop(1))
fault = sys.argv.pop(1)
real_popen = subprocess.Popen
class LostResponse(real_popen):
    def communicate(self, *args, timeout=None, **kwargs):
        value = super().communicate(*args, timeout=timeout, **kwargs)
        if timeout is None:
            return value
        upload = self.args[1] == 'scp' and not self.args[2].startswith('bx_')
        verify = self.args[1] == 'exec' and 'sha256sum -c' in self.args[-1]
        command = self.args[1] == 'exec' and '--stream' in self.args
        mkdir = self.args[1] == 'exec' and 'mkdir' in self.args
        prepare = self.args[1] == 'exec' and 'prepare' in self.args
        if prepare and fault.startswith('reset-'):
            marker = state / 'reset-transport-failed'
            if not marker.exists() or fault == 'reset-timeout-persistent':
                marker.touch()
                if fault == 'reset-cli':
                    self.returncode = 1
                    return b'', b'transport unavailable'
                if fault == 'reset-missing':
                    return b'', b''
                raise subprocess.TimeoutExpired(self.args, timeout)
        if fault.startswith('reset-'):
            return value
        if upload and fault != 'mkdir-unknown':
            archive = state / self.args[3].split(':', 1)[0] / 'fm-job/source.tar.gz'
            if fault == 'missing':
                archive.unlink()
            elif fault == 'partial':
                archive.write_bytes(archive.read_bytes()[:10])
            elif fault == 'mismatch':
                data = archive.read_bytes()
                archive.write_bytes(bytes([data[0] ^ 1]) + data[1:])
            elif fault == 'owner-changed':
                meta = state.parent / 'reuse-task.meta'
                meta.write_text(meta.read_text().replace('generation-1', 'generation-2'))
            elif fault == 'expired':
                now = time.time()
                time.time = lambda: now + 7200
        if ((upload and fault != 'mkdir-unknown') or (verify and fault == 'verify-unknown')
                or (command and fault == 'command-unknown') or (mkdir and fault == 'mkdir-unknown')):
            raise subprocess.TimeoutExpired(self.args, timeout, output=b'boat_fixture_secret')
        return value
subprocess.Popen = LostResponse
sys.exit(adapter.main())
''')
    return subprocess.run([sys.executable, str(driver), str(repo / 'bin/fm-boat-run.py'),
                           str(state), fault, 'run', '--worktree', str(p / 'work'),
                           '--output', str(p / 'output'), '--', 'cat', 'tracked.txt'],
                          env=env, capture_output=True, timeout=30)

# Acceptance oracle: reuse-only may execute an exact retained lease, but must
# never issue a new provider allocation, even when preparation cannot recover.
if sys.platform.startswith('linux'):
    p, state, env = case('reuse-only-absent', {'remaining': 0})
    env = managed(p, env)
    key = Path(env['HOME']) / '.config/upstash/box-api-key'
    key.parent.mkdir(parents=True)
    key.write_text('upstash_fixture_secret')
    key.chmod(0o600)
    (state / 'upstash.json').write_text('{}')
    env.update(PYTHONPATH=str(repo / 'tests/fixtures'), FM_UPSTASH_FIXTURE_ROOT=str(state))
    env['FM_BOAT_REUSE_ONLY'] = '1'
    try:
        r = launch(p, env, 'echo forbidden')
        assert r.returncode != 0 and b'forbidden' not in r.stdout, (r.returncode, r.stdout, r.stderr)
        assert not (state / 'calls.jsonl').exists() or creates(state) == 0
        assert not (state / 'upstash-calls.jsonl').exists()
    finally:
        assert cleanup_task(env).returncode == 0

    for context in ('unowned', 'stale', 'foreign-checkout'):
        p, state, env = case('reuse-only-' + context)
        if context != 'unowned':
            env = managed(p, env)
            if context == 'stale':
                env['FM_TASK_GENERATION'] = 'stale-generation'
            else:
                meta = p / 'home/state/reuse-task.meta'
                meta.write_text(meta.read_text().replace(str(p / 'work'), str(p)))
        r = launch(p, env, 'echo forbidden', ('--reuse-only',))
        assert r.returncode != 0 and b'forbidden' not in r.stdout, (context, r.stderr)
        assert not (state / 'calls.jsonl').exists(), context

    for fault in ('none', 'expired', 'hard-expired', 'generation', 'type', 'closing',
                  'busy', 'prepare_failed', 'push_failed', 'transport_failed', 'delete_failed',
                  'reset-timeout', 'reset-cli', 'reset-missing'):
        p, state, env = case('reuse-only-' + fault)
        env = managed(p, env)
        assert launch(p, env).returncode == 0
        initial = result(p)
        record = next((state / 'jobs').glob('task-*.json'))
        old = json.loads(record.read_text())
        if fault == 'expired':
            old['idle_expires'] = time.time() - 1
        elif fault == 'hard-expired':
            old['hard_expires'] = time.time() + 60
        elif fault == 'generation':
            old['owner']['generation'] = 'old-generation'
        elif fault == 'type':
            old['type'] = 'large'
        elif fault == 'closing':
            old['closing'] = old['owner']
        elif fault == 'busy':
            old['lease_state'] = 'busy'
        record.write_text(json.dumps(old))
        settings = {} if fault in ('none', 'expired', 'hard-expired', 'generation', 'type', 'closing', 'busy') else {fault: True}
        if fault == 'delete_failed':
            settings['prepare_failed'] = True
        (state / 'fixture.json').write_text(json.dumps(settings))
        env['FM_BOAT_REUSE_ONLY'] = '1'
        try:
            if fault.startswith('reset-'):
                (p / 'output').rename(p / 'initial-output')
                r = launch_lost_response(p, state, env, fault)
            else:
                r = next_run(p, env, 'echo exact-reuse')
            evidence = result(p)
            assert creates(state) == 1, (fault, r.stderr, evidence)
            if fault == 'none':
                assert r.returncode == 0 and r.stdout == b'exact-reuse\n', (r.stderr, evidence)
                assert evidence['reused'] and evidence['vm_id'] == initial['vm_id'], evidence
            else:
                assert r.returncode != 0 and evidence['remote_exit'] is None, (fault, evidence)
                assert not evidence.get('reuse_fallback'), evidence
        finally:
            (state / 'fixture.json').write_text('{}')
            # Restore only fixture corruption so exact-owner cleanup can run.
            old = json.loads(record.read_text())
            old['owner'] = initial['lease']['owner']
            record.write_text(json.dumps(old))
            assert cleanup_task(env).returncode == 0
    print('ok - reuse-only allows exact-owner execution and zero replacement allocations')

    # Drive the actual prepush attempt -> wrapper -> adapter seam. The provider
    # fixture records starts, while the command emits the public lane protocol.
    p, state, env = case('reuse-only-callers')
    env = managed(p, env)
    assert launch(p, env).returncode == 0
    initial = result(p)
    driver = p / 'prepush.py'
    protocol_command = shlex.join(['printf', '%s\n',
                                  'FM_BOAT_PREPUSH_SUMMARY {"failed": [], "oom": false}'])
    driver.write_text('command = ' + repr(protocol_command) + '\n' + '''import pathlib, runpy, sys
api = runpy.run_path(sys.argv[1])
work, output = map(pathlib.Path, sys.argv[2:4])
output.mkdir()
result = api['attempt'](work, output, 'default', 1800, None, command, reuse_only=True)
assert api['verdict'](result)[0], result
assert result['remote_result']['reused'], result
''')
    try:
        r = subprocess.run([sys.executable, str(driver), str(repo / 'bin/fm-boat-prepush.py'),
                            str(p / 'work'), str(p / 'prepush-output')], env=env,
                           capture_output=True, timeout=30)
        assert r.returncode == 0, (r.stdout, r.stderr)
        assert creates(state) == 1
        assert json.loads(next((state / 'jobs').glob('task-*.json')).read_text())['vm_id'] == initial['vm_id']
    finally:
        assert cleanup_task(env).returncode == 0
    print('ok - prepush and wrapper execute exact-owner reuse without new starts')
    # Expiry children hold this lock until they observe confirmed cleanup.
    # Wait for those disposable children before the harness removes their homes.
    for expiry in base.glob('reuse-only-*/home/state/boat-offload/*.expiry.lock'):
        with expiry.open('r') as handle:
            fcntl.flock(handle, fcntl.LOCK_EX)

if sys.argv[2:] == ['--reuse-only']:
    sys.exit(0)

if sys.platform.startswith('linux'):
    for failure in ('push_failed_once', 'push_failed', 'prepare_failed', 'corrupt_upload'):
        p, state, env = case('fresh-owned-' + failure, {failure: True})
        env = managed(p, env)
        r = launch(p, env, 'echo must-not-run')
        evidence = result(p)
        assert r.returncode == 74, (failure, r.returncode, r.stdout, r.stderr, evidence)
        assert evidence['kind'] == 'adapter-error' and evidence['remote_exit'] is None, evidence
        assert evidence['creates'] == creates(state) == 1, (failure, evidence)
        assert not evidence.get('reuse_fallback'), evidence
        recorded_calls = [json.loads(line) for line in (state / 'calls.jsonl').read_text().splitlines()]
        assert not any('--stream' in call for call in recorded_calls), (failure, recorded_calls)
        assert b'must-not-run' not in r.stdout
        empty(state)
    print('ok - fresh owned source failures preserve the first error and delete without another start', flush=True)

    for ownership in ('fresh', 'reused', 'unowned'):
        p, state, env = case('complete-upload-lost-response-' + ownership)
        if ownership != 'unowned':
            env = managed(p, env)
        if ownership == 'reused':
            assert launch(p, env).returncode == 0
            (p / 'output').rename(p / 'initial-output')
        r = launch_lost_response(p, state, env, 'complete')
        evidence = result(p)
        recorded_calls = [json.loads(line) for line in (state / 'calls.jsonl').read_text().splitlines()]
        commands = sum('--stream' in call for call in recorded_calls)
        assert creates(state) == 1 and not evidence.get('reuse_fallback'), evidence
        assert 'boat_fixture_secret' not in json.dumps(evidence)
        assert b'boat_fixture_secret' not in r.stdout + r.stderr
        if ownership == 'unowned':
            assert r.returncode == 74 and evidence['kind'] == 'adapter-error', (r.stderr, evidence)
            assert evidence['remote_exit'] is None and commands == 0, evidence
        else:
            assert r.returncode == 0 and r.stdout.endswith(b'working edit\n'), (r.stderr, r.stdout, evidence)
            assert evidence['kind'] == 'completed' and evidence['remote_exit'] == 0, evidence
            assert evidence['upload_recovered'] and evidence['cleanup'] == 'retained', evidence
            assert commands == (2 if ownership == 'reused' else 1), recorded_calls
            archive = state / 'pushed.tar.gz'
            assert archive.stat().st_size == evidence['upload_bytes']
            assert hashlib.sha256(archive.read_bytes()).hexdigest() == evidence['source_sha256']
            assert cleanup_task(env).returncode == 0
        empty(state)
    print('ok - a complete exact owned archive survives a lost scp response and executes once', flush=True)

    for fault in ('missing', 'partial', 'mismatch', 'verify-unknown', 'command-unknown',
                  'mkdir-unknown', 'owner-changed', 'expired'):
        p, state, env = case('lost-response-' + fault)
        env = managed(p, env)
        r = launch_lost_response(p, state, env, fault)
        evidence = result(p)
        recorded_calls = [json.loads(line) for line in (state / 'calls.jsonl').read_text().splitlines()]
        assert r.returncode == 74 and evidence['remote_exit'] is None, (fault, r.stderr, evidence)
        assert evidence['kind'] == ('execution-unknown' if fault == 'command-unknown'
                                    else 'adapter-error'), (fault, evidence)
        assert sum('--stream' in call for call in recorded_calls) == (fault == 'command-unknown'), (fault, recorded_calls)
        assert creates(state) == evidence['creates'] == 1 and not evidence.get('reuse_fallback'), evidence
        assert 'TimeoutExpired' in evidence['error'], (fault, evidence)
        assert 'boat_fixture_secret' not in json.dumps(evidence)
        assert b'boat_fixture_secret' not in r.stdout + r.stderr
        empty(state)
    print('ok - incomplete, mismatched, unknown, stale and expired transfers never authorize execution or another start', flush=True)

for history_mode in (False, True):
    for selection in ('untracked', 'committed', 'staged'):
        p, state, env = case('source-selection-' + selection + '-' + str(history_mode),
                             clean_history=True)
        work = p / 'work'
        files = {'new source.ts': b'current new source\n',
                 'tab\tand\nnewline.ts': b'pathname proof\x00\xff\n'}
        for name, data in files.items():
            (work / name).write_bytes(b'index bytes\n' if selection == 'staged' else data)
        if selection != 'untracked':
            git(work, 'add', '--', *files)
        if selection == 'committed':
            git(work, 'commit', '-qm', 'new source fixture')
        if selection == 'staged':
            for name, data in files.items():
                (work / name).write_bytes(data)
        head = git(work, 'rev-parse', 'HEAD').stdout.decode().strip()
        git(work, 'update-ref', 'refs/remotes/origin/main', head)
        options = ('--history-depth', '1') if history_mode else ()
        r = launch(p, env, options=options)
        assert r.returncode == 0, (selection, history_mode, r.stderr)
        with tarfile.open(state / 'pushed.tar.gz') as archive:
            names = set(archive.getnames())
            expected = {'tracked.txt'} | (set(files) if selection != 'untracked' else set())
            actual = {name for name in names if name != '.git' and not name.startswith('.git/')}
            assert actual == expected, (selection, history_mode, actual, expected)
            assert archive.extractfile('tracked.txt').read() == b'working edit\n'
            for name, data in files.items():
                if selection != 'untracked':
                    assert archive.extractfile(name).read() == data, name
        assert result(p)['source_head'] == head
        assert result(p)['history'] == ('screened' if history_mode else 'synthetic')
        assert hashlib.sha256((state / 'pushed.tar.gz').read_bytes()).hexdigest() == result(p)['source_sha256']
        empty(state)
        print('ok - actual archive source selection and bytes for ' + selection +
              ', history=' + str(history_mode), flush=True)

for history_mode in (False, True):
    p, state, env = case('index-changes-' + str(history_mode), clean_history=True)
    work = p / 'work'
    git(work, 'mv', 'tracked.txt', 'renamed.txt')
    (work / 'renamed.txt').write_bytes(b'after staged rename\n')
    (work / 'gone.ts').write_bytes(b'staged then deleted\n')
    (work / '.env.staged').write_bytes(b'never upload\n')
    (work / '.npmrc').write_bytes(b'_authToken=fixture-never-upload\n')
    key = work / 'account-material.txt'
    key.write_bytes(b'boat_fixture_secret')
    (p / 'home/config').mkdir()
    (p / 'home/config/boat-keys').write_text(str(key) + '\n')
    git(work, 'add', '--force', '.')
    (work / 'gone.ts').unlink()
    (work / 'deleted.txt').write_bytes(b'restored after staged deletion\n')
    head = git(work, 'rev-parse', 'HEAD').stdout.decode().strip()
    git(work, 'update-ref', 'refs/remotes/origin/main', head)
    options = ('--history-depth', '1') if history_mode else ()
    r = launch(p, env, options=options)
    assert r.returncode == 0, r.stderr
    with tarfile.open(state / 'pushed.tar.gz') as archive:
        names = {name for name in archive.getnames() if name != '.git' and not name.startswith('.git/')}
        assert names == {'renamed.txt', 'deleted.txt', 'input.txt', 'unselected.txt'}, names
        assert archive.extractfile('deleted.txt').read() == b'restored after staged deletion\n'
        assert archive.extractfile('renamed.txt').read() == b'after staged rename\n'
    assert b'fixture-never-upload' not in r.stdout + r.stderr
    assert result(p)['source_head'] == head
    assert result(p)['history'] == ('screened' if history_mode else 'synthetic')
    empty(state)

    for label, target, accepted in [('inside', 'tracked.txt', True),
                                     ('absolute', '/etc/passwd', False),
                                     ('escape', '../outside', False)]:
        p, state, env = case('staged-link-' + label + '-' + str(history_mode), clean_history=True)
        work = p / 'work'
        (work / 'link').symlink_to(target)
        git(work, 'add', '--', 'link')
        git(work, 'update-ref', 'refs/remotes/origin/main', 'HEAD')
        r = launch(p, env, options=options)
        assert r.returncode == (0 if accepted else 2), (label, r.stderr)
        if accepted:
            with tarfile.open(state / 'pushed.tar.gz') as archive:
                assert archive.getmember('link').issym()
                assert archive.getmember('link').linkname == target
            empty(state)
        else:
            assert not (state / 'calls.jsonl').exists()
print('ok - staged renames/deletions, secret paths, key files and symlinks keep existing screening')

p, state, env = case('archive-file-copy', {'directory_push_refused': True})
(p / 'work/payload').write_bytes(os.urandom(8 * 1024 * 1024))
r = launch(p, env, 'sha256sum payload; cat tracked.txt', ('--input', 'payload'))
assert r.returncode == 0, r.stderr
assert hashlib.sha256((p / 'work/payload').read_bytes()).hexdigest().encode() in r.stdout
assert b'working edit' in r.stdout
assert result(p)['kind'] == 'completed' and result(p)['remote_exit'] == 0
assert result(p)['upload_bytes'] >= 8 * 1024 * 1024
assert hashlib.sha256((state / 'pushed.tar.gz').read_bytes()).hexdigest() == result(p)['source_sha256']
assert json.loads((state / 'uploaded.json').read_text()) == ['payload', 'tracked.txt']
empty(state)
print('ok - prepared source reaches execution when directory synchronization is unavailable')

def claims(state):
    return sorted((state / 'uploads').glob('*.json'))

def snapshot(p, kind):
    """Shape the case's checkout; case() itself leaves uncommitted edits."""
    work = p / 'work'
    if kind == 'dirty':
        return
    git(work, 'checkout', '--', '.')
    git(work, 'update-ref', 'refs/remotes/origin/main', 'HEAD')
    if kind == 'unpushed-commit':
        (work / 'tracked.txt').write_text('unpushed commit\n')
        git(work, 'commit', '-qam', 'unpushed')

def age(state, days=8):
    """Backdate each unsalvaged indexed run's in-directory claim, which starts its retention clock."""
    stamp = time.time() - days * 86400
    for index in claims(state):
        record = json.loads(index.read_text())
        if record.get('salvaged'):
            continue
        claim = Path(record['output']) / 'upload/.fm-boat-claim'
        assert claim.exists(), (index, record)
        os.utime(claim, (stamp, stamp))

def publish(p, *refspecs):
    """Push to a bare remote at p/remote.git, which restore_bundle clones as the only other copy."""
    remote = p / 'remote.git'
    if not remote.exists():
        git(p, 'init', '-q', '--bare', str(remote))
    git(p / 'work', 'push', '-q', str(remote), *refspecs)
    return remote

def held_report(state):
    report = state / 'salvage-held.json'
    return json.loads(report.read_text())['uploads'] if report.exists() else []

def archive_members(archive):
    """sha256 and git mode of every file and symlink in a source archive, by path."""
    members = {}
    with tarfile.open(archive) as tar:
        for member in tar:
            if member.issym():
                members[member.name] = (hashlib.sha256(member.linkname.encode()).hexdigest(), '120000')
            elif member.isreg():
                members[member.name] = (hashlib.sha256(tar.extractfile(member).read()).hexdigest(),
                                        '100755' if member.mode & 0o100 else '100644')
    return members

def salvaged(p, state, output=None):
    """Check a salvaged upload's records agree and its files re-hash; return its manifest."""
    upload = (output or p / 'output') / 'upload'
    assert not (upload / 'source.tar.gz').exists() and not (upload / '.fm-boat-claim').exists()
    note = json.loads((upload / 'salvaged.json').read_text())
    destination = Path(note['salvaged'])
    assert destination == state / 'salvaged' / note['id'], note
    [index] = [json.loads(path.read_text()) for path in claims(state)
               if json.loads(path.read_text())['id'] == note['id']]
    assert index['salvaged'] == str(destination), index
    manifest = json.loads((destination / 'MANIFEST.json').read_text())
    assert manifest['upload'] == str(upload) and manifest['archive_sha256'] == note['archive_sha256']
    for entry in manifest['files']:
        assert hashlib.sha256((destination / 'files' / entry['path']).read_bytes()).hexdigest() == entry['sha256']
    assert sorted(path.name for path in destination.iterdir()) == sorted(
        ['MANIFEST.json'] + (['files'] if manifest['files'] else []) + (['commits.bundle'] if manifest['bundle'] else []))
    return manifest, destination

def restore_bundle(p, destination, manifest):
    """Unbundle into a clone of the bare remote, or an empty repository when nothing was pushed."""
    restore = p / 'restore.git'
    if (p / 'remote.git').exists():
        git(p, 'clone', '-q', '--bare', str(p / 'remote.git'), str(restore))
    else:
        git(p, 'init', '-q', '--bare', str(restore))
    bundle = str(destination / 'commits.bundle')
    git(restore, 'bundle', 'verify', '-q', bundle)
    git(restore, 'fetch', '-q', bundle, 'refs/fm-boat/*:refs/fm-boat/*')
    restored = git(restore, 'rev-parse', 'refs/fm-boat/source-head').stdout.decode().strip()
    assert restored == manifest['source_head'] == manifest['bundle']['refs']['refs/fm-boat/source-head']
    git(restore, 'fsck', '--no-dangling')
    git(restore, 'cat-file', '-e', manifest['source_head'] + '^{tree}')
    assert git(p / 'work', 'for-each-ref', 'refs/fm-boat').stdout == b''
    return restore

def run_to(p, env, output, command='exit 0', options=()):
    return subprocess.run(['bash', str(repo / 'bin/fm-boat-run.sh'), 'run', '--worktree', str(p / 'work'),
                           '--output', str(output), *options, '--', 'bash', '-c', command],
                          env=env, capture_output=True, timeout=30)

for outcome, settings in (('pass', None), ('push-failure', {'push_failed': True}),
                          ('transport-failure', {'transport_failed': True})):
    p, state, env = case('upload-clean-pushed-' + outcome, settings)
    snapshot(p, 'clean-pushed')
    r = launch(p, env, 'echo ran')
    evidence = result(p)
    assert r.returncode == (0 if outcome == 'pass' else 74), (outcome, r.stderr, evidence)
    assert (evidence['upload_kept'], evidence['upload_reason']) == (False, 'clean-pushed'), evidence
    assert evidence['source_sha256'] and evidence['upload_bytes'] > 0, evidence
    assert not (p / 'output/upload').exists() and claims(state) == [], outcome
    assert (p / 'output/result.json').exists() and not (state / 'salvaged').exists()
    if outcome == 'pass':
        assert hashlib.sha256((state / 'pushed.tar.gz').read_bytes()).hexdigest() == evidence['source_sha256']
        assert (p / 'output/command.log').exists()
    empty(state)
print('ok - a clean pushed snapshot deletes upload/ after result.json on pass and failure')

for kind, options, reason in (('dirty', (), 'uncommitted-edits'),
                              ('clean-pushed', ('--input', 'input.txt'), 'uncommitted-edits'),
                              ('unpushed-commit', (), 'unpushed-commit')):
    for outcome, settings in (('pass', None), ('transport-failure', {'transport_failed': True})):
        p, state, env = case('upload-kept-' + kind + '-' + str(len(options)) + '-' + outcome, settings)
        snapshot(p, kind)
        r = launch(p, env, options=options)
        evidence = result(p)
        assert r.returncode == (0 if outcome == 'pass' else 74), (kind, outcome, r.stderr, evidence)
        assert (evidence['upload_kept'], evidence['upload_reason']) == (True, reason), evidence
        archive = p / 'output/upload/source.tar.gz'
        assert hashlib.sha256(archive.read_bytes()).hexdigest() == evidence['source_sha256']
        assert len(claims(state)) == 1
        assert reap(env).returncode == 0 and archive.exists() and len(claims(state)) == 1
        empty(state)
print('ok - uncommitted edits, an untracked input and an unpushed commit keep upload/')

for bit, change, reason in (('--assume-unchanged', 'edit', 'uncommitted-edits'),
                            ('--assume-unchanged', 'absent', 'uncommitted-edits'),
                            ('--assume-unchanged', 'none', 'clean-pushed'),
                            ('--skip-worktree', 'edit', 'uncommitted-edits'),
                            ('--skip-worktree', 'absent', 'clean-pushed')):
    p, state, env = case('upload-hidden' + bit + '-' + change)
    snapshot(p, 'clean-pushed')
    work = p / 'work'
    git(work, 'update-index', bit, 'tracked.txt')
    if change == 'edit':
        (work / 'tracked.txt').write_text('hidden edit\n')
    elif change == 'absent':
        (work / 'tracked.txt').unlink()
    assert git(work, 'status', '--porcelain', '--untracked-files=no').stdout == b''
    r = launch(p, env)
    evidence = result(p)
    assert r.returncode == 0, (bit, change, r.stderr)
    assert evidence['upload_reason'] == reason, (bit, change, evidence)
    assert (p / 'output/upload').exists() == (reason != 'clean-pushed'), (bit, change)
    empty(state)
print('ok - assume-unchanged and skip-worktree edits keep upload/; a sparse absent file does not')

for kind, reason in (('clean-pushed', 'clean-pushed'), ('unpushed-commit', 'unpushed-commit')):
    p, state, env = case('upload-detached-' + kind)
    snapshot(p, kind)
    git(p / 'work', 'checkout', '-q', '--detach')
    r = launch(p, env)
    assert r.returncode == 0 and result(p)['upload_reason'] == reason, (kind, r.stderr, result(p))
    assert (p / 'output/upload').exists() == (reason != 'clean-pushed')
    empty(state)
print('ok - a detached HEAD is classified by its commit like a branch')

real_git = shutil.which('git')
for fault in ('git-fails', 'head-moves', 'bad-object-format'):
    p, state, env = case('upload-unknown-' + fault)
    snapshot(p, 'clean-pushed')
    shim = p / 'git-shim'
    shim.mkdir()
    action = ('exit 1' if fault == 'git-fails' else
              shlex.join([real_git, '-C', str(p / 'work'), '-c', 'user.name=Fixture', '-c',
                          'user.email=fixture@example.invalid', 'commit', '-q', '--allow-empty',
                          '-m', 'moved']) + ' || exit 1')
    if fault == 'bad-object-format':
        git(p / 'work', 'update-index', '--assume-unchanged', 'tracked.txt')
        trigger, action = '--show-object-format', 'echo sha999; exit 0'
    else:
        trigger = '--ignore-submodules=none'
    (shim / 'git').write_text('#!/bin/bash\ncase " $* " in *" ' + trigger + ' "*) ' +
                              action + ' ;; esac\nexec ' + shlex.quote(real_git) + ' "$@"\n')
    (shim / 'git').chmod(0o755)
    r = launch(p, dict(env, PATH=str(shim) + os.pathsep + env['PATH']))
    evidence = result(p)
    assert r.returncode == 0, (fault, r.stderr)
    assert (evidence['upload_kept'], evidence['upload_reason']) == (True, 'snapshot-unknown'), evidence
    assert (p / 'output/upload/source.tar.gz').exists()
    moved = git(p / 'work', 'rev-parse', 'HEAD').stdout.decode().strip() != evidence['source_head']
    assert moved == (fault == 'head-moves'), (fault, evidence)
    empty(state)
print('ok - a git failure, a HEAD that moves or an unknown object format keeps upload/ as snapshot-unknown')

unrecorded = subprocess.run([sys.executable, '-c', '''import importlib.util, json, pathlib, sys
spec = importlib.util.spec_from_file_location('adapter', sys.argv[1])
adapter = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = adapter
spec.loader.exec_module(adapter)
base = pathlib.Path(sys.argv[2])
state, upload = base / 'state', base / 'output/upload'
state.mkdir(parents=True)
upload.mkdir(parents=True)
(upload / 'source.tar.gz').write_bytes(b'archive')
claim = adapter.claim_upload(state, upload)
claim[2]['keep'] = False
adapter.release_upload(upload.parent, claim, False)
assert (upload / 'source.tar.gz').exists()
assert json.loads((upload / '.fm-boat-claim').read_text())['keep'] is True
assert len(list((state / 'uploads').glob('*.json'))) == 1
''', str(repo / 'bin/fm-boat-run.py'), str(base / 'upload-unrecorded')], capture_output=True, text=True)
assert unrecorded.returncode == 0, unrecorded.stderr
print('ok - a clean pushed upload is kept for seven days when result.json could not be written')

replaced = subprocess.run([sys.executable, '-c', '''import importlib.util, json, pathlib, shutil, sys
spec = importlib.util.spec_from_file_location('adapter', sys.argv[1])
adapter = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = adapter
spec.loader.exec_module(adapter)
base = pathlib.Path(sys.argv[2])
state, upload = base / 'state', base / 'output/upload'
state.mkdir(parents=True)
upload.mkdir(parents=True)
first = adapter.claim_upload(state, upload)
first[2]['keep'] = False
shutil.rmtree(upload.parent)
upload.mkdir(parents=True)
(upload / 'source.tar.gz').write_bytes(b'second run archive')
second = adapter.claim_upload(state, upload)
adapter.release_upload(upload.parent, first, True)
assert (upload / 'source.tar.gz').read_bytes() == b'second run archive'
assert json.loads((upload / '.fm-boat-claim').read_text())['id'] == second[2]['id']
assert [p.stem for p in (state / 'uploads').glob('*.json')] == [second[2]['id']]
second[0].close()
''', str(repo / 'bin/fm-boat-run.py'), str(base / 'upload-release-replaced')], capture_output=True, text=True)
assert replaced.returncode == 0, replaced.stderr
print('ok - an ending run never deletes a later run upload that replaced its OUTPUT path')

p, state, env = case('upload-kept-expires-by-reap')
r = launch(p, env)
assert r.returncode == 0 and result(p)['upload_kept'], r.stderr
age(state, 6)
assert reap(env).returncode == 0 and (p / 'output/upload/source.tar.gz').exists()
assert not (state / 'salvaged').exists()
age(state, 8)
assert reap(env).returncode == 0
manifest, destination = salvaged(p, state)
assert result(p)['upload_reason'] == manifest['reason'] == 'uncommitted-edits'
assert len(claims(state)) == 1 and held_report(state) == []

p, state, env = case('upload-kept-expires-by-run')
assert launch(p, env).returncode == 0
age(state)
r = run_to(p, env, p / 'output-next')
assert r.returncode == 0, r.stderr
salvaged(p, state)
assert (p / 'output/result.json').exists()
assert (p / 'output-next/upload/source.tar.gz').exists() and len(claims(state)) == 2
empty(state)
print('ok - a kept upload is salvaged after seven days by reap or the next run, never sooner')

p, state, env = case('upload-salvage-edits')
snapshot(p, 'clean-pushed')
work = p / 'work'
(work / 'tracked.txt').write_text('visible edit\n')
git(work, 'update-index', '--assume-unchanged', 'deleted.txt')
(work / 'deleted.txt').write_text('hidden edit\n')
(work / 'added.txt').write_text('staged addition\n')
git(work, 'add', 'added.txt')
(work / 'script.sh').write_text('#!/bin/sh\n')
(work / 'script.sh').chmod(0o755)
r = launch(p, env, options=('--input', 'input.txt', '--input', 'script.sh'))
assert r.returncode == 0 and result(p)['upload_reason'] == 'uncommitted-edits', (r.stderr, result(p))
members = archive_members(p / 'output/upload/source.tar.gz')
age(state)
r = reap(env)
assert r.returncode == 0 and r.stderr == b'', r.stderr
manifest, destination = salvaged(p, state)
saved = {entry['path']: entry for entry in manifest['files']}
assert {path: entry['reason'] for path, entry in saved.items()} == {
    'tracked.txt': 'content-differs', 'deleted.txt': 'content-differs',
    'added.txt': 'not-in-source-head', 'input.txt': 'not-in-source-head',
    'script.sh': 'not-in-source-head'}, saved
for path, entry in saved.items():
    assert (entry['sha256'], entry['mode']) == members[path], (path, entry, members[path])
assert (destination / 'files/deleted.txt').read_text() == 'hidden edit\n'
assert saved['script.sh']['mode'] == '100755' and manifest['bundle'] is None
assert manifest['source_head'] == result(p)['source_head']
assert (manifest['deleted'], manifest['not_uploaded']) == ([], ['.env', '.npmrc']), manifest
print('ok - expired uncommitted, hidden, staged and untracked-input edits are saved with a manifest and the archive deleted')

p, state, env = case('upload-salvage-deletions')
work = p / 'work'
(work / 'sparse.txt').write_text('outside the sparse checkout\n')
(work / 'link').symlink_to('tracked.txt')
git(work, 'add', 'sparse.txt', 'link')
git(work, 'commit', '-qm', 'sparse file and link')
git(work, 'update-index', '--skip-worktree', 'sparse.txt')
(work / 'sparse.txt').unlink()
(work / 'link').unlink()
(work / 'link').symlink_to('input.txt')
r = launch(p, env, options=('--input', 'input.txt'))
assert r.returncode == 0 and result(p)['upload_reason'] == 'uncommitted-edits', (r.stderr, result(p))
claim = json.loads((p / 'output/upload/.fm-boat-claim').read_text())
assert claim['withheld'] == ['sparse.txt'], claim
age(state)
assert reap(env).returncode == 0
manifest, destination = salvaged(p, state)
assert manifest['deleted'] == ['deleted.txt'], manifest
assert manifest['not_uploaded'] == ['.env', '.npmrc', 'sparse.txt'], manifest
saved = {entry['path']: entry for entry in manifest['files']}
assert sorted(saved) == ['input.txt', 'link', 'tracked.txt'], saved
assert (saved['link']['mode'], saved['link']['reason']) == ('120000', 'content-differs'), saved['link']
assert not (destination / 'files/link').is_symlink() and (destination / 'files/link').read_text() == 'input.txt'
print('ok - a salvage lists real deletions apart from paths never uploaded and saves a retargeted symlink as text')

p, state, env = case('upload-salvage-unpushed')
snapshot(p, 'unpushed-commit')
assert launch(p, env).returncode == 0 and result(p)['upload_reason'] == 'unpushed-commit'
age(state)
assert reap(env).returncode == 0
manifest, destination = salvaged(p, state)
assert manifest['files'] == [] and manifest['bundle']['commits'] == 1, manifest
publish(p, 'refs/remotes/origin/main:refs/heads/main')
main = git(p / 'work', 'rev-parse', 'refs/remotes/origin/main').stdout.decode().strip()
assert manifest['bundle']['base'] == dict(ref='refs/remotes/origin/main', commit=main), manifest['bundle']
restore_bundle(p, destination, manifest)
print('ok - an expired unpushed commit is saved as a verified bundle that restores on the pushed base')

p, state, env = case('upload-salvage-history-unpushed', clean_history=True)
snapshot(p, 'unpushed-commit')
publish(p, 'refs/remotes/origin/main:refs/heads/main')
r = launch(p, env, options=('--history-depth', '2'))
assert r.returncode == 0 and result(p)['upload_reason'] == 'unpushed-commit', (r.stderr, result(p))
age(state)
r = reap(env)
assert r.returncode == 0 and r.stderr == b'', r.stderr
manifest, destination = salvaged(p, state)
assert held_report(state) == [] and manifest['bundle']['refs'] == {
    'refs/fm-boat/source-head': result(p)['source_head']}, manifest['bundle']
restore_bundle(p, destination, manifest)
print('ok - an expired unpushed upload made with --history-depth is bundled, not held')

p, state, env = case('upload-salvage-stale-tracking-ref')
snapshot(p, 'clean-pushed')
work = p / 'work'
publish(p, 'refs/remotes/origin/main:refs/heads/main')
git(work, 'checkout', '-q', '-b', 'topic')
(work / 'tracked.txt').write_text('merged by squash\n')
git(work, 'commit', '-qam', 'topic')
publish(p, 'topic:refs/heads/topic')
git(work, 'update-ref', 'refs/remotes/origin/topic', 'topic')
git(p / 'remote.git', 'update-ref', '-d', 'refs/heads/topic')
(work / 'tracked.txt').write_text('edit on the topic\n')
assert launch(p, env).returncode == 0 and result(p)['upload_reason'] == 'uncommitted-edits'
age(state)
assert reap(env).returncode == 0
manifest, destination = salvaged(p, state)
assert manifest['bundle']['refs'] == {'refs/fm-boat/source-head': manifest['source_head']}, manifest
restored = restore_bundle(p, destination, manifest)
assert git(restored, 'show', manifest['source_head'] + ':tracked.txt').stdout == b'merged by squash\n'
print('ok - a commit only a stale remote-tracking ref holds is bundled and restores from a clone of the remote')

p, state, env = case('upload-salvage-both')
snapshot(p, 'clean-pushed')
git(p / 'work', 'worktree', 'add', '-q', '-b', 'topic', str(p / 'linked'))
linked = p / 'linked'
(linked / 'tracked.txt').write_text('unpushed commit\n')
git(linked, '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', 'commit', '-qam', 'unpushed')
(linked / 'tracked.txt').write_text('edit on top\n')
r = subprocess.run(['bash', str(repo / 'bin/fm-boat-run.sh'), 'run', '--worktree', str(linked),
                    '--output', str(p / 'output'), '--', 'bash', '-c', 'exit 0'],
                   env=env, capture_output=True, timeout=30)
assert r.returncode == 0 and result(p)['upload_reason'] == 'uncommitted-edits', (r.stderr, result(p))
git(p / 'work', 'worktree', 'remove', '--force', str(linked))
assert not linked.exists()
age(state)
assert reap(env).returncode == 0
manifest, destination = salvaged(p, state)
assert [(e['path'], e['reason']) for e in manifest['files']] == [('tracked.txt', 'content-differs')]
assert (destination / 'files/tracked.txt').read_text() == 'edit on top\n'
assert manifest['git_dir'] == str((p / 'work/.git').resolve())
publish(p, 'refs/remotes/origin/main:refs/heads/main')
restore_bundle(p, destination, manifest)
print('ok - edits on an unpushed commit from a since-removed worktree save both the files and a bundle')

p, state, env = case('upload-salvage-survives')
assert launch(p, env).returncode == 0
age(state)
assert reap(env).returncode == 0
manifest, destination = salvaged(p, state)
restore_bundle(p, destination, manifest)
before = {path: path.read_bytes() for path in destination.rglob('*') if path.is_file()}
for days in (8, 400):
    age(state, days)
    assert reap(env).returncode == 0 and run_to(p, env, p / ('output-' + str(days))).returncode == 0
    assert {path: path.read_bytes() for path in destination.rglob('*') if path.is_file()} == before
    assert salvaged(p, state)[0] == manifest
print('ok - saved files, bundle, manifest and records survive later reaps and runs')

p, state, env = case('upload-salvage-unwritable')
assert launch(p, env).returncode == 0
age(state)
(state / 'salvaged').mkdir()
(state / 'salvaged').chmod(0o500)
r = reap(env)
(state / 'salvaged').chmod(0o700)
assert r.returncode == 0 and b'kept expired upload' in r.stderr, r.stderr
assert (p / 'output/upload/source.tar.gz').exists() and (p / 'output/upload/.fm-boat-claim').exists()
[entry] = held_report(state)
assert entry['upload'] == str(p / 'output/upload') and 'PermissionError' in entry['reason'], entry
assert list((state / 'salvaged').iterdir()) == []
assert reap(env).returncode == 0
salvaged(p, state)
assert held_report(state) == []
print('ok - a salvage that cannot write keeps the upload, lists it, and succeeds on a later sweep')

p, state, env = case('upload-salvage-hash-mismatch')
assert launch(p, env).returncode == 0
claim = p / 'output/upload/.fm-boat-claim'
record = json.loads(claim.read_text())
claim.write_text(json.dumps(dict(record, sha256='0' * 64)))
[index] = claims(state)
partial = state / 'salvaged' / ('.' + record['id'] + '.partial')
partial.mkdir(parents=True)
(partial / 'files').mkdir()
(partial / 'files/left-by-a-crash').write_text('x')
age(state)
r = reap(env)
assert r.returncode == 0 and b'no longer matches the sha256' in r.stderr, r.stderr
assert (p / 'output/upload/source.tar.gz').exists() and not partial.exists()
[entry] = held_report(state)
assert 'no longer matches the sha256' in entry['reason'] and entry['retry_after'] > time.time() + 5 * 3600, entry
assert json.loads(index.read_text())['retry_after'] == entry['retry_after']
claim.write_text(json.dumps(record))
age(state)
r = reap(env)
assert r.returncode == 0 and r.stderr == b'' and held_report(state) == [entry], (r.stderr, held_report(state))
assert (p / 'output/upload/source.tar.gz').exists() and list((state / 'salvaged').iterdir()) == []
indexed = json.loads(index.read_text())
index.write_text(json.dumps(dict(indexed, retry_after=time.time() - 1)))
assert reap(env).returncode == 0
salvaged(p, state)
assert held_report(state) == [] and 'retry_after' not in json.loads(index.read_text())
print('ok - an archive that no longer matches its hash is held, not reread for six hours, then salvaged; a crashed .partial is replaced')

p, state, env = case('upload-salvage-no-space')
assert launch(p, env).returncode == 0
age(state)
nospace = subprocess.run([sys.executable, '-c', '''import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location('adapter', sys.argv[1])
adapter = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = adapter
spec.loader.exec_module(adapter)
adapter.SALVAGE_RESERVE_BYTES = 1 << 62
adapter.sweep_uploads(pathlib.Path(sys.argv[2]))
''', str(repo / 'bin/fm-boat-run.py'), str(state)], capture_output=True, text=True)
assert nospace.returncode == 0 and 'not enough free space' in nospace.stderr, nospace.stderr
assert (p / 'output/upload/source.tar.gz').exists()
assert 'not enough free space' in held_report(state)[0]['reason']
assert not (state / 'salvaged').exists() or list((state / 'salvaged').iterdir()) == []
print('ok - a salvage without free space beyond the reserve keeps the upload')

for kind in ('snapshot-unknown', 'legacy-claim', 'legacy-claim-unclassified', 'repository-gone'):
    p, state, env = case('upload-salvage-held-' + kind)
    run_env = env
    if kind == 'snapshot-unknown':
        shim = p / 'git-shim'
        shim.mkdir()
        (shim / 'git').write_text('#!/bin/bash\ncase " $* " in *" --ignore-submodules=none "*) exit 1 ;; esac\n'
                                  'exec ' + shlex.quote(real_git) + ' "$@"\n')
        (shim / 'git').chmod(0o755)
        run_env = dict(env, PATH=str(shim) + os.pathsep + env['PATH'])
    assert launch(p, run_env).returncode == 0
    claim = p / 'output/upload/.fm-boat-claim'
    if kind.startswith('legacy-claim'):
        claim.write_text(json.dumps(dict(id=json.loads(claim.read_text())['id'],
                                         keep=True if kind == 'legacy-claim' else None)))
    if kind == 'repository-gone':
        shutil.rmtree(p / 'work')
    age(state)
    r = reap(env)
    assert r.returncode == 0 and str(p / 'output/upload').encode() in r.stderr, (kind, r.stderr)
    assert (p / 'output/upload/source.tar.gz').exists() and claim.exists(), kind
    [entry] = held_report(state)
    assert entry['upload'] == str(p / 'output/upload'), entry
    assert {'snapshot-unknown': 'upload kept as snapshot-unknown',
            'legacy-claim': 'upload kept as unrecorded (claim predates salvage)',
            'legacy-claim-unclassified': 'claim never classified (run ended before #271 recorded it)',
            'repository-gone': 'is not readable in'}[kind] in entry['reason'], (kind, entry)
    assert not (state / 'salvaged').exists() and len(claims(state)) == 1, kind
    if kind == 'legacy-claim':
        [index] = claims(state)
        with index.open() as locked:
            fcntl.flock(locked, fcntl.LOCK_EX)
            assert reap(env).returncode == 0
        assert held_report(state) == [entry], held_report(state)
print('ok - an expired snapshot-unknown, unclassified, pre-salvage or repository-less upload is kept and listed, also while another sweeper holds its index')

def start_held(p, state, env, output):
    """Start a run whose command waits; markers sit in the fake VM's job directory.

    Relative paths keep them independent of the scratch location, which on a
    Boat VM itself lies under /home/user/fm-job and is rewritten by the fixture.
    """
    for stale in state.glob('*/fm-job/started'):
        stale.unlink()
    command = 'touch ../started; while [ ! -e ../release ]; do sleep 0.05; done'
    argv = ['bash', str(repo / 'bin/fm-boat-run.sh'), 'run', '--worktree', str(p / 'work'),
            '--output', str(output), '--', 'bash', '-c', command]
    proc = subprocess.Popen(argv, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            start_new_session=True)
    deadline = time.monotonic() + 20
    while True:
        started = list(state.glob('*/fm-job/started'))
        if started:
            return proc, started[0].parent / 'release'
        assert proc.poll() is None and time.monotonic() < deadline, proc.communicate()
        time.sleep(0.05)

def held_run(name, kind='clean-pushed'):
    p, state, env = case(name)
    snapshot(p, kind)
    proc, release = start_held(p, state, env, p / 'output')
    return p, state, env, proc, release

def kill(proc, release):
    """SIGKILL the adapter, then release the fake VM command it leaves running."""
    os.killpg(proc.pid, signal.SIGKILL)
    proc.communicate(timeout=30)
    release.touch()

def upstash_leftover(p):
    parts = p / 'output/upload/upstash-parts-killed'
    parts.mkdir()
    (parts / 'source.part').write_bytes(b'x' * 4096)

for kind in ('clean-pushed', 'dirty'):
    p, state, env, proc, release = held_run('upload-kept-while-live-' + kind, kind)
    archive = p / 'output/upload/source.tar.gz'
    assert archive.exists() and len(claims(state)) == 1
    before = archive.read_bytes()
    age(state)
    assert reap(env).returncode == 0
    assert run_to(p, env, p / 'output-other', options=('--type', 'xlarge')).returncode == 2
    assert archive.read_bytes() == before and len(claims(state)) == 1
    assert not (state / 'salvaged').exists() and held_report(state) == []
    release.touch()
    out, err = proc.communicate(timeout=30)
    assert proc.returncode == 0, err
    assert (p / 'output/upload').exists() == (kind == 'dirty') and len(claims(state)) == (kind == 'dirty')
    empty(state)
print('ok - reap and a concurrent run neither delete nor salvage a live run upload past seven days')

p, state, env, proc, release = held_run('upload-swept-after-kill-clean')
kill(proc, release)
upstash_leftover(p)
assert (p / 'output/upload/source.tar.gz').exists() and len(claims(state)) == 1
r = reap(env)
assert r.returncode == 0, r.stderr
assert not (p / 'output/upload').exists() and claims(state) == []
assert not (state / 'salvaged').exists()

p, state, env, proc, release = held_run('upload-swept-after-kill-dirty', 'dirty')
kill(proc, release)
upstash_leftover(p)
assert reap(env).returncode == 0
assert (p / 'output/upload/source.tar.gz').exists() and len(claims(state)) == 1
age(state)
assert reap(env).returncode == 0
salvaged(p, state)
assert sorted(path.name for path in (p / 'output/upload').iterdir()) == ['salvaged.json']
print('ok - a killed run upload, Upstash parts included, is swept by reap: clean pushed deleted at once, dirty salvaged after seven days')

p, state, env, proc, release = held_run('upload-corrupt-claim', 'clean-pushed')
kill(proc, release)
(p / 'output/upload/.fm-boat-claim').write_text('{"id": "trunc')
assert reap(env).returncode == 0
assert (p / 'output/upload/source.tar.gz').exists() and len(claims(state)) == 1
age(state)
r = reap(env)
assert r.returncode == 0 and b'claim is unreadable' in r.stderr, r.stderr
assert (p / 'output/upload/source.tar.gz').exists() and len(claims(state)) == 1
assert [(e['upload'], e['reason']) for e in held_report(state)] == [(str(p / 'output/upload'), 'claim is unreadable')]
assert not (state / 'salvaged').exists()
print('ok - an unreadable claim of a killed run is never deleted; once expired it is kept and listed')

p, state, env, proc, release = held_run('upload-replaced-after-kill')
kill(proc, release)
(p / 'output').rename(p / 'output-killed')
(p / 'output/upload').mkdir(parents=True)
(p / 'output/upload/source.tar.gz').write_bytes(b'unrelated archive')
assert reap(env).returncode == 0
assert (p / 'output/upload/source.tar.gz').read_bytes() == b'unrelated archive'
assert claims(state) == []

p, state, env, proc, release = held_run('upload-replaced-by-live-run')
kill(proc, release)
[stale] = claims(state)
stale_index = stale.read_text()
shutil.rmtree(p / 'output')
proc, release = start_held(p, state, env, p / 'output')
stale.write_text(stale_index)  # as if a sweeper read it before the new run reused the path
assert len(claims(state)) == 2
assert reap(env).returncode == 0
assert (p / 'output/upload/source.tar.gz').exists() and len(claims(state)) == 2
release.touch()
assert proc.wait(timeout=30) == 0
assert not (p / 'output/upload').exists() and len(claims(state)) == 1
assert reap(env).returncode == 0 and claims(state) == []

p, state, env, proc, release = held_run('upload-swapped-for-symlink')
kill(proc, release)
decoy = p / 'decoy'
(p / 'output/upload').rename(decoy)
(p / 'output/upload').symlink_to(decoy)
age(state)
assert reap(env).returncode == 0
assert (decoy / 'source.tar.gz').exists() and claims(state) == []
print('ok - a stale index never deletes a replacement directory, a live run at the same path, or through a symlink')

p, state, env = case('upload-index-staging-leftovers')
(state / 'uploads').mkdir()
old, fresh = state / 'uploads/old.tmp', state / 'uploads/fresh.tmp'
old.write_text('{}')
fresh.write_text('{}')
stamp = time.time() - 7200
os.utime(old, (stamp, stamp))
assert reap(env).returncode == 0
assert not old.exists() and fresh.exists()
print('ok - reap removes abandoned upload index staging files older than an hour')

p, state, env = case('corrupted-archive-copy', {'corrupt_upload': True})
r = launch(p, env, 'echo user-command-ran')
assert r.returncode == 74 and result(p)['remote_exit'] is None, (r.stderr, result(p))
assert b'user-command-ran' not in r.stdout
empty(state)
print('ok - exact archive hash verification refuses corrupted transport before user execution')

if sys.platform.startswith('linux'):
    p, state, env = case('task-reuse')
    env = managed(p, env)
    r = launch(p, env, 'echo dirty > leftover; echo cache > "$HOME/cache"; '
               'sleep 90 >/dev/null 2>&1 & echo $!; setsid sleep 90 >/dev/null 2>&1 & echo $!')
    assert r.returncode == 0, r.stderr
    first = result(p)
    assert first['cleanup'] == 'retained' and not first['reused'], first
    assert first['process_cleanup'] == {'state': 'confirmed'}, first
    pids = [int(line) for line in r.stdout.splitlines()]
    for pid in pids:
        path = Path('/proc') / str(pid) / 'stat'
        assert not path.exists() or path.read_text().split(') ')[1].startswith('Z'), pid
    (p / 'work/tracked.txt').write_text('fresh second source\n')
    (state / 'fixture.json').write_text(json.dumps(dict(remaining=0, canStart=False, nextStartDollars=.03)))
    r = next_run(p, env, 'test ! -e leftover && test ! -e "$HOME/cache" && cat tracked.txt')
    assert r.returncode == 0 and r.stdout == b'fresh second source\n', (r.returncode, r.stderr, r.stdout)
    assert result(p)['reused'] and result(p)['vm_id'] == first['vm_id'], result(p)
    assert result(p)['process_cleanup'] == {'state': 'confirmed'}, result(p)
    assert creates(state) == 1
    assert reap(env).returncode == 0 and json.loads((state / 'fake-vms.json').read_text())
    assert cleanup_task(env).returncode == 0
    assert cleanup_task(env).returncode == 0
    empty(state)
    r = next_run(p, env)
    assert r.returncode == 70 and creates(state) == 1, (r.returncode, r.stderr)
    print('ok - task reuse saves a start despite exhausted start windows, refreshes source/HOME and kills owned sessions')

    for mutation in ('missing-generation', 'stale-generation', 'missing-task', 'duplicate-meta'):
        p, state, env = case('frozen-' + mutation)
        env = managed(p, env)
        if mutation == 'missing-generation':
            env.pop('FM_TASK_GENERATION')
        elif mutation == 'stale-generation':
            env['FM_TASK_GENERATION'] = 'older-launch'
        elif mutation == 'missing-task':
            env.pop('FM_TASK_ID')
        else:
            with (p / 'home/state/reuse-task.meta').open('a') as stream:
                stream.write('spawn_gen=generation-1\n')
        r = launch(p, env)
        if mutation == 'missing-generation':
            assert r.returncode == 0 and result(p)['cleanup'] == 'deleted' and not result(p).get('lease'), r.stderr
            empty(state)
        else:
            assert r.returncode == 70 and not (state / 'calls.jsonl').exists(), r.stderr
    print('ok - legacy missing generation stays one-shot; partial, stale and ambiguous launch context fails before admission')

    p, state, env = case('pipeline-binding')
    env = managed(p, env)
    r = subprocess.run(['bash', str(repo / 'bin/fm-boat-run.sh'), 'caller-origin',
                        '--worktree', str(p / 'work')], env=env, capture_output=True)
    frozen = json.loads(r.stdout)
    assert frozen == dict(namespace='firstmate', home=str(p / 'home'), task='reuse-task', generation='generation-1')
    assert launch(p, env).returncode == 0
    original = result(p)
    execution = p / 'execution'
    subprocess.run(['git', 'clone', '-q', str(p / 'work'), str(execution)], check=True)
    (execution / 'tracked.txt').write_text('pipeline snapshot\n')
    tools = p / 'tools'
    tools.mkdir()
    cli = tools / 'no-mistakes'
    cli.write_text("""#!/usr/bin/env python3
import json,pathlib,sys
args=sys.argv[1:]
assert args[:2]==['axi','execution-origin'], args
value=json.loads((pathlib.Path(__file__).parent/'reply.json').read_text())
assert args[args.index('--checkout')+1]==value['execution']['execution_checkout']
assert args[args.index('--ref')+1]=='opaque-producer-reference'
assert args[args.index('--socket')+1]=='/fixture/producer.sock'
print(json.dumps(value))
""")
    cli.chmod(0o755)
    reply = dict(protocol_version=1, execution=dict(reference='opaque-producer-reference',
        run_id='fixture-run', source_checkout=str(p / 'work'), source_head=original['source_head'],
        execution_checkout=str(execution), caller_origin=frozen, run_status='running'))
    reply_file = tools / 'reply.json'
    reply_file.write_text(json.dumps(reply))
    pipeline_env = dict(env, PATH=str(tools) + os.pathsep + env['PATH'],
        NO_MISTAKES_EXECUTION_REF='opaque-producer-reference',
        NO_MISTAKES_EXECUTION_SOCKET='/fixture/producer.sock')
    pipeline_env.pop('FM_TASK_ID')
    pipeline_env.pop('FM_TASK_GENERATION')
    r = subprocess.run(['bash', str(repo / 'bin/fm-boat-test-wrapper.sh'), 'cat tracked.txt'],
        env=pipeline_env, cwd=execution, capture_output=True, timeout=30)
    assert r.returncode == 0 and r.stdout == b'pipeline snapshot\n', (r.stderr, r.stdout)
    assert creates(state) == 1
    # The same producer may explicitly associate an auxiliary Test-base copy.
    auxiliary = p / 'test-base'
    subprocess.run(['git', 'clone', '-q', str(p / 'work'), str(auxiliary)], check=True)
    reply['execution']['execution_checkout'] = str(auxiliary)
    pipeline_env.update(FM_TASK_ID='stale-ambient-task', FM_TASK_GENERATION='stale-ambient-generation')
    reply_file.write_text(json.dumps(reply))
    r = subprocess.run(['bash', str(repo / 'bin/fm-boat-test-wrapper.sh'), 'cat tracked.txt'],
        env=pipeline_env, cwd=auxiliary, capture_output=True, timeout=30)
    assert r.returncode == 0 and creates(state) == 1, r.stderr
    for mutation in ('stale', 'foreign', 'namespace', 'source', 'finished', 'partial', 'wrong-checkout'):
        bad = json.loads(json.dumps(reply))
        bad_env = dict(pipeline_env)
        if mutation == 'stale':
            bad['execution']['caller_origin']['generation'] = 'old'
        elif mutation == 'foreign':
            bad['execution']['caller_origin']['home'] = '/other/home'
        elif mutation == 'namespace':
            bad['execution']['caller_origin']['namespace'] = 'another-owner'
        elif mutation == 'source':
            bad['execution']['source_checkout'] = str(auxiliary)
        elif mutation == 'finished':
            bad['execution']['run_status'] = 'passed'
        elif mutation == 'partial':
            bad_env.pop('NO_MISTAKES_EXECUTION_SOCKET')
        else:
            bad['execution']['execution_checkout'] = str(execution)
        reply_file.write_text(json.dumps(bad))
        r = subprocess.run(['bash', str(repo / 'bin/fm-boat-test-wrapper.sh'), 'echo must-not-run'],
            env=bad_env, cwd=auxiliary, capture_output=True, timeout=30)
        assert r.returncode == 70 and creates(state) == 1, (mutation, r.returncode, r.stderr)
    reply_file.write_text(json.dumps(reply))
    prepush = runpy.run_path(str(repo / 'bin/fm-boat-prepush.py'))
    prepush_output = p / 'prepush'
    prepush_output.mkdir()
    prior_env = dict(os.environ)
    try:
        os.environ.clear()
        os.environ.update(pipeline_env)
        prepush_run = prepush['attempt'](auxiliary, prepush_output, 'default', 30, None,
            "cat tracked.txt; printf '%s\\n' 'FM_BOAT_PREPUSH_SUMMARY {\"failed\":[\"probe\"],\"oom\":true}'")
        assert prepush_run['adapter_exit'] == 0 and prepush['should_retry_large'](prepush_run), prepush_run
        assert prepush_run['remote_result']['vm_id'] == original['vm_id'] and creates(state) == 1
    finally:
        os.environ.clear()
        os.environ.update(prior_env)
    assert cleanup_task(env).returncode == 0
    r = subprocess.run(['bash', str(repo / 'bin/fm-boat-test-wrapper.sh'), 'echo tombstone-must-hold'],
        env=pipeline_env, cwd=auxiliary, capture_output=True, timeout=30)
    assert r.returncode == 70 and creates(state) == 1, r.stderr
    empty(state)
    print('ok - wrapper consumes producer primary/auxiliary bindings, rejects foreign/stale/partial evidence and respects cleanup tombstones')

    p, state, env = case('reuse-cleared-descendant')
    env = managed(p, env)
    r = launch(p, env, 'setsid env -i PATH="$PATH" sh -c \'sleep 90 >/dev/null 2>&1 & echo $!\'')
    assert r.returncode == 0, r.stderr
    assert result(p)['process_cleanup'] == {'state': 'confirmed'}, result(p)
    pid = int(r.stdout.strip())
    path = Path('/proc') / str(pid) / 'stat'
    alive = path.exists() and not path.read_text().split(') ')[1].startswith('Z')
    if alive:
        os.kill(pid, signal.SIGKILL)
    cleaned = cleanup_task(env)
    assert cleaned.returncode == 0, (cleaned.returncode, cleaned.stderr)
    assert not alive, 'detached env-cleared descendant survived command completion'
    print('ok - detached env-cleared descendants are reaped before retention')

    for mutation in ('idle', 'hard', 'orphan', 'unknown', 'key'):
        p, state, env = case('lease-' + mutation)
        env = managed(p, env)
        assert launch(p, env).returncode == 0
        record = next((state / 'jobs').glob('*.json'))
        job = json.loads(record.read_text())
        if mutation == 'idle':
            job['idle_expires'] = time.time() - 1
        elif mutation == 'hard':
            job['hard_expires'] = time.time() - 1
        elif mutation == 'orphan':
            (p / 'home/state/reuse-task.meta').unlink()
        elif mutation == 'unknown':
            job['lease_state'] = 'busy'
        else:
            (Path(env['HOME']) / '.config/boat/api-key').write_text('repointed')
        record.write_text(json.dumps(job))
        r = reap(env)
        if mutation == 'key':
            assert r.returncode == 0 and json.loads(record.read_text())['cleanup'] == 'retained'
            r = cleanup_task(env)
            assert r.returncode == 70 and json.loads((state / 'fake-vms.json').read_text()), (
                mutation, r.returncode, r.stderr, json.loads(record.read_text()))
            (Path(env['HOME']) / '.config/boat/api-key').write_text('boat_fixture_secret')
            cleaned = cleanup_task(env)
            assert cleaned.returncode == 0, (cleaned.returncode, cleaned.stderr, json.loads(record.read_text()))
        else:
            assert r.returncode == 0, r.stderr
            for _ in range(100):
                if json.loads(record.read_text())['cleanup'] == 'deleted':
                    break
                time.sleep(.1)
        empty(state)
    print('ok - reap expires idle/hard/orphan/crashed leases and exact cleanup refuses repointed credentials')

    for reaped in (False, True):
        p, state, env = case('cleanup-missing-worktree-' + str(reaped))
        env = managed(p, env)
        assert launch(p, env).returncode == 0
        (p / 'work').rename(p / 'removed-work')
        assert cleanup_task(env, generation='wrong-generation').returncode == 70
        if reaped:
            for _ in range(100):
                assert reap(env).returncode == 0
                if all(json.loads(record.read_text())['cleanup'] == 'deleted'
                       for record in (state / 'jobs').glob('*.json')):
                    break
                time.sleep(.1)
            empty(state)
        for _ in range(100):
            cleaned = cleanup_task(env)
            if cleaned.returncode == 0 or b'active' not in cleaned.stderr:
                break
            time.sleep(.1)
        assert cleaned.returncode == 0, (cleaned.returncode, cleaned.stderr)
        assert cleanup_task(env).returncode == 0
        empty(state)
    print('ok - exact-generation cleanup survives missing source before and after orphan reaping')

    p, state, env = case('killed-owned-dispatch')
    env = managed(p, env)
    proc = launch(p, env, 'sleep 3; echo remote-finished', wait=False)
    for _ in range(200):
        records = list((state / 'jobs').glob('*.json'))
        if records and json.loads(records[0].read_text()).get('execution_started'):
            break
        time.sleep(.05)
    else:
        raise AssertionError('owned command never reached dispatch')
    proc.kill()
    proc.communicate(timeout=15)
    evidence = result(p)
    assert evidence['kind'] == 'execution-unknown' and evidence['lease']['state'] == 'busy', evidence
    assert cleanup_task(env).returncode == 0
    empty(state)
    print('ok - SIGKILL after dispatch preserves owned unknown-execution evidence')

    p, state, env = case('reuse-reset-failure')
    env = managed(p, env)
    assert launch(p, env).returncode == 0
    (state / 'fixture.json').write_text(json.dumps(dict(prepare_failed=True)))
    r = next_run(p, env, 'echo fresh-fallback')
    assert r.returncode == 0 and r.stdout == b'fresh-fallback\n', r.stderr
    assert result(p)['reuse_fallback'] and result(p)['cleanup'] == 'deleted' and creates(state) == 2
    empty(state)
    print('ok - proven pre-execution reset failure deletes the old lease before one ephemeral fallback')

    for fault in ('reset-timeout', 'reset-cli', 'reset-missing', 'reset-timeout-persistent'):
        p, state, env = case('reuse-' + fault)
        env = managed(p, env)
        assert launch(p, env).returncode == 0
        original = result(p)['lease']['owner']
        (p / 'output').rename(p / 'initial-output')
        r = launch_lost_response(p, state, env, fault)
        evidence = result(p)
        assert evidence['reuse_fallback'] and creates(state) == 2, (fault, r.stderr, evidence)
        if fault == 'reset-timeout-persistent':
            assert r.returncode == 74 and evidence['remote_exit'] is None, (r.stderr, evidence)
            recorded_calls = [json.loads(line) for line in (state / 'calls.jsonl').read_text().splitlines()]
            assert sum('--stream' in call for call in recorded_calls) == 1, recorded_calls
        else:
            assert r.returncode == 0 and r.stdout == b'working edit\n', (fault, r.stderr, evidence)
            assert evidence['cleanup'] == 'retained' and evidence['lease']['owner'] == original, evidence
            r = next_run(p, env, 'echo after-reset-transport')
            assert r.returncode == 0 and result(p)['reused'] and creates(state) == 2, r.stderr
        assert cleanup_task(env).returncode == 0
        empty(state)
    print('ok - reset transport replacements retain exact ownership only after successful reset')

    p, state, env = case('reuse-transfer-failure')
    env = managed(p, env)
    assert launch(p, env).returncode == 0
    (state / 'fixture.json').write_text(json.dumps(dict(push_failed_once=True)))
    r = next_run(p, env, 'echo fresh-transfer-fallback')
    assert r.returncode == 0 and r.stdout == b'fresh-transfer-fallback\n', r.stderr
    assert result(p)['reuse_fallback'] and creates(state) == 2
    assert result(p)['cleanup'] == 'retained'
    r = next_run(p, env, 'echo after-transfer')
    assert r.returncode == 0 and result(p)['reused'] and creates(state) == 2, r.stderr
    assert cleanup_task(env).returncode == 0
    empty(state)
    print('ok - confirmed transfer replacement retains exact owner for the next command')

    p, state, env = case('reuse-reset-unconfirmed')
    env = managed(p, env)
    assert launch(p, env).returncode == 0
    (state / 'fixture.json').write_text(json.dumps(dict(prepare_failed=True, delete_failed=True)))
    r = next_run(p, env, 'echo must-not-retry')
    assert r.returncode == 70 and creates(state) == 1, (r.returncode, r.stderr)
    (state / 'fixture.json').write_text('{}')
    assert cleanup_task(env).returncode == 0
    empty(state)
    print('ok - unconfirmed reset cleanup never permits fresh allocation')

    p, state, env = case('reuse-no-duplicate')
    env = managed(p, env)
    assert launch(p, env).returncode == 0
    (state / 'fixture.json').write_text(json.dumps(dict(transport_failed=True)))
    r = next_run(p, env, 'echo must-not-retry')
    assert r.returncode == 74 and result(p)['kind'] == 'execution-unknown' and creates(state) == 1, r.stderr
    empty(state)
    print('ok - unknown reused execution never creates a second sandbox')

    p, state, env = case('reuse-serialize')
    env = managed(p, env)
    first = launch(p, env, 'sleep 2; echo first', wait=False)
    for _ in range(100):
        if (state / 'fake-vms.json').exists():
            break
        time.sleep(.1)
    busy = cleanup_task(env)
    assert busy.returncode == 70, busy.stderr
    assert b'active' in busy.stderr and reap(env).returncode == 0
    active = json.loads(next((state / 'jobs').glob('*.json')).read_text())
    assert active['lease_state'] == 'busy' and not active.get('closing'), active
    second = subprocess.Popen(['bash', str(repo / 'bin/fm-boat-run.sh'), 'run', '--worktree', str(p / 'work'),
        '--output', str(p / 'second-output'), '--', 'bash', '-c', 'test ! -e leftover; echo second'],
        env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    out1, err1 = first.communicate(timeout=20)
    out2, err2 = second.communicate(timeout=20)
    assert first.returncode == second.returncode == 0, (err1, err2)
    assert out1 == b'first\n' and out2 == b'second\n' and creates(state) == 1
    assert cleanup_task(env).returncode == 0
    empty(state)
    print('ok - concurrent task calls serialize while cleanup refuses an active holder')

    p, state, env = case('cleanup-bookkeeping-overlap')
    env = managed(p, env)
    assert launch(p, env).returncode == 0
    record = next((state / 'jobs').glob('*.json'))
    entered, release = p / 'delete-entered', p / 'delete-release'
    (p / 'boat').write_text('#!' + sys.executable + '\n' +
        'import os,pathlib,sys,time\n' +
        'if sys.argv[1] == "delete":\n' +
        ' pathlib.Path(' + repr(str(entered)) + ').write_text(str(os.getppid()))\n' +
        ' for _ in range(200):\n' +
        '  if pathlib.Path(' + repr(str(release)) + ').exists(): break\n' +
        '  time.sleep(.1)\n' +
        ' else: sys.exit(1)\n' +
        'os.execv(sys.executable,[sys.executable,' + repr(str(fixture)) + ',' +
        repr(str(state)) + ',*sys.argv[1:]])\n')
    job = json.loads(record.read_text())
    job['idle_expires'] = time.time() - 1
    staged = record.with_suffix('.fixture')
    staged.write_text(json.dumps(job))
    staged.replace(record)
    reaper = subprocess.Popen(['bash', str(repo / 'bin/fm-boat-run.sh'), 'reap'],
        env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    for _ in range(100):
        if entered.exists():
            break
        time.sleep(.1)
    assert entered.exists(), 'fixture deletion did not reach its explicit release gate'
    observed = bookkeeping_holders(record)
    assert any(holder['pid'] == int(entered.read_text()) for holder in observed), observed
    refused = cleanup_task(env)
    assert refused.returncode == 70 and b'task Boat command active' in refused.stderr, refused.stderr
    release.touch()
    wait_for_expiry_cleanup(record)
    out, err = reaper.communicate(timeout=10)
    assert reaper.returncode == 0, err
    assert cleanup_task(env).returncode == 0
    empty(state)
    print('ok - exact kernel PID/FD proves bookkeeping overlap; bounded fixture wait preserves immediate cleanup refusal')

    p, state, env = case('lease-idle-watcher')
    env = managed(p, env)
    assert launch(p, env).returncode == 0
    record = next((state / 'jobs').glob('*.json'))
    job = json.loads(record.read_text())
    job['idle_expires'] = time.time() - 1
    staged = record.with_suffix('.fixture')
    staged.write_text(json.dumps(job))
    staged.replace(record)
    for _ in range(600):
        if json.loads(record.read_text())['cleanup'] == 'deleted':
            break
        time.sleep(.1)
    empty(state)
    print('ok - the local idle watcher confirms deletion without a reap invocation')

    for mismatch in ('task', 'home', 'generation', 'worktree', 'type'):
        p, state, env = case('reuse-separate-' + mismatch)
        env = managed(p, env)
        assert launch(p, env).returncode == 0
        if mismatch == 'task':
            other = managed(p, env, task='other-task')
        elif mismatch == 'home':
            other_home = p / 'other-home'
            (other_home / 'state').mkdir(parents=True)
            (other_home / 'state/reuse-task.meta').write_text((p / 'home/state/reuse-task.meta').read_text())
            other = dict(env, FM_HOME=str(other_home))
        elif mismatch == 'generation':
            other = managed(p, env, generation='generation-2')
        elif mismatch == 'worktree':
            (p / 'home/state/reuse-task.meta').write_text('endpoint_task_id=reuse-task\nkind=ship\n'
                'spawn_gen=generation-1\nworktree=' + str(repo) + '\n')
            other = env
        else:
            (p / 'home/config').mkdir()
            (p / 'home/config/boat-keys').write_text(str(Path(env['HOME']) / '.config/boat/api-key') +
                                                  ' types=default,large\n')
            other = env
        r = next_run(p, other, options=('--type', 'large') if mismatch == 'type' else ())
        if mismatch == 'worktree':
            assert r.returncode == 70 and creates(state) == 1, r.stderr
        else:
            assert r.returncode == 0 and not result(p)['reused'] and creates(state) == 2, r.stderr
        assert reap(other).returncode == 0
        if mismatch == 'home':
            assert cleanup_task(other).returncode == 0
        if mismatch == 'task':
            assert cleanup_task(other, task='other-task').returncode == 0
        if mismatch == 'worktree':
            wait_for_expiry_cleanup(next((state / 'jobs').glob('*.json')))
            env = managed(p, env)
        assert cleanup_task(env, generation='generation-2' if mismatch == 'generation' else 'generation-1').returncode == 0
    print('ok - tasks, homes, worker generations, worktrees and resource requests cannot consume another lease')

else:
    print('skip - local managed-VM fixtures require Linux /proc and child subreaper; Boat executes on Linux')

p, state, env = case('success')
r = launch(p, env, 'cat tracked.txt input.txt; test -z "$DEV_SECRET$BOAT_API_KEY$NODE_OPTIONS"; mkdir -p report; echo proof > report/file',
           ('--input', 'input.txt', '--artifact', 'report'))
assert r.returncode == 0, r.stderr
assert (p / 'output/artifacts/report/file').read_text() == 'proof\n'
assert b'working edit\nextra\n' in r.stdout
assert result(p)['remote_exit'] == 0
names = json.loads((state / 'uploaded.json').read_text())
assert names == ['input.txt', 'tracked.txt'], names
assert b'boat_fixture_secret' not in r.stdout + r.stderr
for home in map(json.loads, (state / 'cli-homes.jsonl').read_text().splitlines()):
    assert not Path(home).exists(), home
empty(state)
print('ok - source edits/deletions, explicit inputs, artifacts, credential isolation and short CLI HOME cleanup')
assert not (state / 'swap.json').exists()
created = next(json.loads(line) for line in (state / 'calls.jsonl').read_text().splitlines()
               if json.loads(line)[0] == 'new')
assert created[created.index('--type') + 1] == 'default'
print('ok - omitted machine type preserves default on the legacy single account')
p, state, env = case('swap')
assert launch(p, env, options=('--swap-gib', '4')).returncode == 0
assert json.loads((state / 'swap.json').read_text()) == 4
assert result(p)['swap_gib'] == 4
empty(state)
print('ok - remote swap is explicit and disabled by default')

p, state, env = case('local-slot-held')
env['FM_BUILD_LOCK_FILE'] = str(p / 'heavy.lock')
env.pop('FM_BUILD_LOCK_BYPASS', None)
holder_script = '''import pathlib,sys,time
p=pathlib.Path(sys.argv[1]); (p/'held').write_text('ready')
while not (p/'release').exists(): time.sleep(.05)
'''
holder = subprocess.Popen(['python3', str(repo / 'bin/fm-build-lock.py'), '--',
                           'python3', '-c', holder_script, str(p)], env=env,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE)
try:
    for _ in range(200):
        if (p / 'held').exists():
            break
        time.sleep(.05)
    else:
        raise AssertionError('local heavy slot never acquired')
    assert launch(p, env).returncode == 0
finally:
    (p / 'release').touch()
    out, err = holder.communicate(timeout=10)
assert holder.returncode == 0, err
empty(state)
print('ok - offload completes while the local heavy slot is occupied')

for name, command, code, options in [
    ('remote-failure', 'mkdir report; echo failure > report/log; exit 7', 7, ('--artifact', 'report')),
    ('timeout', 'sleep 10', 124, ('--timeout', '1')),
    ('missing-artifact', 'exit 0', 74, ('--artifact', 'missing')),
    ('link-artifact', 'ln -s /etc/passwd report', 74, ('--artifact', 'report')),
    ('nested-secret-artifact', 'mkdir report; echo secret > report/.env', 74, ('--artifact', 'report')),
]:
    p, state, env = case(name)
    r = launch(p, env, command, options)
    assert r.returncode == code, (name, r.returncode, r.stderr)
    if name == 'remote-failure':
        assert (p / 'output/artifacts/report/log').read_text() == 'failure\n'
    empty(state)
print('ok - remote failure, timeout, missing and symlink artifacts all delete the VM')

p, state, env = case('stderr')
r = launch(p, env, 'echo failure >&2; exit 9')
assert r.returncode == 9, r.stderr
assert r.stdout == b'', r.stdout
assert b'failure\n' in r.stderr, r.stderr
assert b'failure' in (p / 'output/command.log').read_bytes()
empty(state)
print('ok - command log includes stderr on nonzero remote exit')

for mode in ('streaming', 'blocking'):
    p, state, env = case('streams-' + mode, {'blocking_exec': mode == 'blocking'})
    r = launch(p, env, 'printf \'{"ok":true}\'; printf diagnostic >&2')
    assert r.returncode == 0, (mode, r.stderr)
    assert (result(p)['kind'], result(p)['remote_exit']) == ('completed', 0), result(p)
    assert r.stdout == b'{"ok":true}', (mode, r.stdout)
    assert r.stderr.endswith(b'diagnostic'), (mode, r.stderr)
    assert b'{"ok":true}' not in r.stderr, (mode, r.stderr)
    log = (p / 'output/command.log').read_bytes()
    assert b'{"ok":true}' in log and b'diagnostic' in log, log
    empty(state)
print('ok - streaming and blocking Boat responses keep stdout and stderr separate')

support_warning = b'unread support response'
for index, (command, code, expected) in enumerate((('printf out; printf err >&2', 0, b'outerr'),
                                ('printf out; printf err >&2; exit 9', 9, b'outerr'),
                                ("printf 'a\\357\\277\\275b'", 0, 'a\ufffdb'.encode()),
                                ("printf 'a\\377b'", 0, 'a\ufffdb'.encode()))):
    p, state, env = case('support-warning-' + str(index), {'stream': 'none'})
    r = launch(p, env, command)
    assert r.returncode == code, (command, r.stderr)
    assert (result(p)['kind'], result(p)['remote_exit']) == ('completed', code), result(p)
    assert (p / 'output/command.log').read_bytes() == expected, command
    assert support_warning in (p / 'output/boat-cli.log').read_bytes(), command
    assert r.stderr.count(support_warning) == 1 and support_warning not in r.stdout, (command, r.stderr)
    empty(state)
print('ok - a Boat CLI warning on stderr keeps the output and the exact remote exit')

for fault in ('warning-in-output', 'cut-short', 'no-result', 'two-results', 'output-after-result',
              'two-processes', 'lost-output', 'lost-total', 'signal',
              'false-status', 'null-output', 'bad-process',
              'bare-result', 'blocking-no-stdout', 'blocking-no-stderr', 'unknown-result-type'):
    p, state, env = case('stream-' + fault, {'stream': fault})
    r = launch(p, env, 'printf output')
    assert r.returncode == 74, (fault, r.returncode, r.stderr)
    assert result(p)['kind'] == 'execution-unknown', (fault, result(p))
    assert result(p)['remote_exit'] is None, (fault, result(p))
    captured = 'command.log' if fault == 'warning-in-output' else 'boat-cli.log'
    assert support_warning in (p / 'output' / captured).read_bytes(), fault
    if fault != 'warning-in-output':
        assert support_warning in r.stderr, (fault, r.stderr)
    assert [json.loads(line)[0] for line in (state / 'calls.jsonl').read_text().splitlines()].count('new') == 1, fault
    empty(state)
print('ok - a malformed, partial, repeated or mismatched Boat response is never a result')

p, state, env = case('key-in-warning', {'stream': 'key-in-warning'})
r = launch(p, env, 'printf output')
assert r.returncode == 74 and result(p)['kind'] == 'execution-unknown', (r.stderr, result(p))
assert b'credential material' in r.stderr and support_warning in r.stderr, r.stderr
for name in ('command.log', 'boat-cli.log'):
    captured = (p / 'output' / name).read_bytes()
    assert support_warning in captured and b'[REDACTED]' in captured, (name, captured)
for text in (r.stdout, r.stderr, *(f.read_bytes() for f in (p / 'output').iterdir() if f.is_file())):
    assert b'boat_fixture_secret' not in text, text
empty(state)
print('ok - a key value in a Boat CLI warning refuses the run and is redacted everywhere')

# Property: any split of the output round-trips, and losing any output or result frame is refused.
api = runpy.run_path(str(repo / 'bin/fm-boat-run.py'))

def decode(frames):
    boat = api['Boat'](base, base, None)
    boat.call = lambda *args, **kwargs: ''.join(json.dumps(frame) + '\n' for frame in frames).encode()
    return boat.command('vm_fixture', ['true'])

for name in ('stdout', 'stderr'):
    frames = [{'type': name, 'data': '\ufffd', 'nextOffset': 3},
              {'type': 'exit', 'exitCode': 0, 'stdoutOffset': 0, 'stderrOffset': 0}]
    frames[-1][name + 'Offset'] = 3
    assert decode(frames) == ('\ufffd'.encode() if name == 'stdout' else b'')
    for raw_size in (1, 2, 3):
        raw_frames = [dict(frame) for frame in frames]
        raw_frames[0]['nextOffset'] = raw_size
        raw_frames[1][name + 'Offset'] = raw_size
        assert decode(raw_frames) == ('\ufffd'.encode() if name == 'stdout' else b'')
        raw_frames.insert(1, {'type': name, 'data': 'ok', 'nextOffset': raw_size + 2})
        raw_frames[-1][name + 'Offset'] = raw_size + 2
        assert decode(raw_frames) == ('\ufffdok'.encode() if name == 'stdout' else b'')
    invalid = []
    for index, field in ((0, 'nextOffset'), (1, 'stdoutOffset'), (1, 'stderrOffset')):
        for value in (None, False, True, 0.0, 3.0, '3', -1, 7):
            changed = [dict(frame) for frame in frames]
            changed[index][field] = value
            invalid.append(changed)
        changed = [dict(frame) for frame in frames]
        del changed[index][field]
        invalid.append(changed)
    changed = [dict(frame) for frame in frames]
    changed[0]['nextOffset'] = 7
    changed[1][name + 'Offset'] = 7
    invalid.append(changed)
    changed = [dict(frame) for frame in frames]
    changed[0]['nextOffset'] = 0
    invalid.append(changed)
    for raw_size in (1, 3):
        changed = [dict(frame) for frame in frames]
        changed[0]['nextOffset'] = raw_size
        changed[1][name + 'Offset'] = raw_size + 4
        invalid.append(changed)
        changed = [dict(frame) for frame in frames]
        changed[0]['nextOffset'] = raw_size
        changed[1][name + 'Offset'] = raw_size + 6
        changed.insert(1, {'type': name, 'data': 'ok', 'nextOffset': raw_size + 6})
        invalid.append(changed)
    for changed in invalid:
        try:
            decode(changed)
        except api['Failure']:
            continue
        raise AssertionError(('accepted unproven stream continuity', name, changed))
assert decode([{'type': 'exit', 'exitCode': 0, 'stdoutOffset': 0, 'stderrOffset': 0}]) == b''
assert decode([{'exitCode': 0, 'stdout': 'blocking', 'stderr': ''}]) == b'blocking'
assert decode([{'exitCode': 0}]) == b''
assert decode([{'exitCode': 0, 'stdout': '0'}]) == b'0'
print('ok - both streams validate raw byte offsets and final totals after lossy decoding')

for seed in range(100):
    rng = random.Random(seed)
    chunks = [''.join(rng.choice('a\n"\u00e9\u2028\U0001f6a2') for _ in range(rng.randint(1, 8)))
              for _ in range(rng.randint(1, 6))]
    frames, sent = [{'type': 'attached', 'processId': 7}], 0
    for chunk in chunks:
        sent += len(chunk.encode())
        frames.append({'type': 'stdout', 'data': chunk, 'nextOffset': sent})
    frames.append({'type': 'exit', 'exitCode': 0, 'stdoutOffset': sent, 'stderrOffset': 0})
    assert decode(frames) == ''.join(chunks).encode(), (seed, frames)
    lost = rng.randrange(1, len(frames))
    try:
        decode(frames[:lost] + frames[lost + 1:])
    except api['Failure']:
        continue
    raise AssertionError(('accepted a response missing a frame', seed, lost, frames))
print('ok - split Boat output round-trips and a response missing any frame is refused')

for marker in ('', 'x', '256', '0\n1'):
    p, state, env = case('exit-marker-' + str(len(marker)) + marker[:1], {'stream': 'none', 'exit_marker': marker})
    r = launch(p, env, 'printf output')
    assert r.returncode == 74, (marker, r.returncode, r.stderr)
    assert result(p)['kind'] == 'execution-unknown' and result(p)['remote_exit'] is None, (marker, result(p))
    empty(state)
print('ok - a zero wrapper exit never stands in for a missing or invalid command status')

p, state, env = case('unsafe-return', {'unsafe_artifact': True})
r = launch(p, env, 'mkdir report; echo proof > report/log', ('--artifact', 'report'))
assert r.returncode == 2, r.stderr
assert not (p / 'escape').exists()
empty(state)
p, state, env = case('missing-terminal', {'missing_terminal': True})
assert launch(p, env, 'echo partial').returncode == 74
assert (p / 'output/command.log').read_text() == 'partial\n'
assert result(p)['kind'] == 'execution-unknown'
empty(state)
print('ok - unsafe returned archive and incomplete JSONL result fail closed')

for name, settings, code in [('rate', {'remaining': 0}, 75),
                             ('unreachable', {'unreachable': True}, 69),
                             ('pagination', {'hasMore': True}, 69)]:
    p, state, env = case(name, settings)
    r = launch(p, env)
    assert r.returncode == code, (name, r.stderr)
    assert result(p)['kind'] == 'unavailable'
    assert 'new' not in [a[0] for a in map(json.loads, (state / 'calls.jsonl').read_text().splitlines())]
print('ok - unavailable, rate limits and incomplete listing preserve explicit fallback')

p, state, env = case('capacity')
(state / 'fake-vms.json').write_text(json.dumps([{'id':'bx_foreign1'}, {'id':'bx_foreign2'}]))
assert launch(p, env).returncode == 75
assert len(json.loads((state / 'fake-vms.json').read_text())) == 2
p, state, env = case('daily')
(state / 'daily.json').write_text(json.dumps({'date': datetime.datetime.now(datetime.timezone.utc).date().isoformat(), 'attempts':75}))
assert launch(p, env).returncode == 75
print('ok - two-account-VM and local daily cap never create or delete foreign work')

p, state, env = case('concurrent')
workers = [launch(p, env, 'sleep 3', ('--output', str(p / ('output-' + str(i)))), wait=False)
           for i in range(2)]
for _ in range(200):
    recorded_calls = (state / 'calls.jsonl').read_text() if (state / 'calls.jsonl').exists() else ''
    if recorded_calls.count('--stream') == 2:
        break
    time.sleep(.05)
else:
    raise AssertionError('two jobs never started')
assert launch(p, env).returncode == 75
for worker in workers:
    out, err = worker.communicate(timeout=20)
    assert worker.returncode == 0, err
empty(state)
print('ok - concurrent admission runs two jobs and rejects a third')

def launch_transfer(p, env):
    driver = p / 'transfer-clock.py'
    driver.write_text('''import importlib.util, pathlib, subprocess, sys
spec = importlib.util.spec_from_file_location('adapter', sys.argv.pop(1))
adapter = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = adapter
spec.loader.exec_module(adapter)
state = pathlib.Path(sys.argv.pop(1))
real_popen = subprocess.Popen
class TransferClock(real_popen):
    def communicate(self, *args, timeout=None, **kwargs):
        if (self.args[1] == 'scp' and str(self.args[2]).endswith('/source.tar.gz')
                and timeout is not None and timeout < 400):
            super().communicate(*args, timeout=timeout, **kwargs)
            archive = state / self.args[3].split(':', 1)[0] / 'fm-job/source.tar.gz'
            archive.unlink()
            raise subprocess.TimeoutExpired(self.args, timeout, output=b'boat_fixture_secret')
        return super().communicate(*args, timeout=timeout, **kwargs)
subprocess.Popen = TransferClock
sys.exit(adapter.main())
''')
    return subprocess.run([sys.executable, str(driver), str(repo / 'bin/fm-boat-run.py'),
                           str(p / 'home/state/boat-offload'), 'run', '--worktree', str(p / 'work'),
                           '--output', str(p / 'output'), '--', 'true'],
                          env=env, capture_output=True, timeout=30)

p, state, env = case('large-transfer')
# An incompressible tracked input models the pipeline's already-compressed upload.
(p / 'work/payload').write_bytes(os.urandom(40 * 1024 * 1024))
git(p / 'work', 'add', 'payload')
git(p / 'work', '-c', 'core.hooksPath=/dev/null', 'commit', '-qm', 'Large source fixture')
r = launch_transfer(p, env)
assert r.returncode == 0, r.stderr
assert result(p)['kind'] == 'completed'
assert result(p)['upload_bytes'] >= 40 * 1024 * 1024
assert 400 <= result(p)['push_timeout_seconds'] <= 600
empty(state)
print('ok - a slow large upload gets a bounded size-aware deadline and completes')

for owned in (False, True) if sys.platform.startswith('linux') else (False,):
    p, state, env = case('transfer-timeout-' + str(owned))
    if owned:
        env = managed(p, env)
    r = launch_transfer(p, env)
    evidence = result(p)
    assert r.returncode == 74, r.stderr
    assert evidence['kind'] == 'adapter-error' and evidence['remote_exit'] is None, evidence
    assert 'timeout' in evidence['error'] and 'TimeoutExpired' in evidence['error']
    assert creates(state) == 1, evidence
    assert not evidence.get('reuse_fallback'), evidence
    recorded_calls = [json.loads(line) for line in (state / 'calls.jsonl').read_text().splitlines()]
    assert not any('--stream' in call for call in recorded_calls), recorded_calls
    assert b'boat_fixture_secret' not in r.stdout + r.stderr
    assert 'boat_fixture_secret' not in (p / 'output/result.json').read_text()
    empty(state)
print('ok - an expired fresh upload preserves timeout classification without retry or credential output')

p, state, env = case('cli-os-error')
env['FM_BOAT_BIN'] = str(p / 'missing-boat')
r = launch(p, env)
assert r.returncode == 69, r.stderr
assert 'OS error' in result(p)['error'] and 'FileNotFoundError' in result(p)['error']
print('ok - an unavailable executable reports the OS error class')

p, state, env = case('cli-bad-response', {'malformed_limits': True})
r = launch(p, env)
assert r.returncode == 69, r.stderr
assert 'bad response' in result(p)['error'] and 'JSONDecodeError' in result(p)['error']
assert 'unparseable provider response' not in result(p)['error']
print('ok - an unparseable response reports its class without copying response content')

for name, settings in [('push-failure', {'push_failed': True}),
                       ('transport', {'transport_failed': True})]:
    p, state, env = case(name, settings)
    r = launch(p, env)
    assert r.returncode == 74, r.stderr
    assert result(p)['kind'] != 'unavailable'
    empty(state)
p, state, env = case('lost-create', {'lost_create': True})
assert launch(p, env).returncode == 69
empty(state)
print('ok - failed upload/transport and lost create response clean up by recorded id/name')

p, state, env = case('delete-failed', {'delete_failed': True})
assert launch(p, env).returncode == 70
assert result(p)['cleanup'] == 'pending'
(state / 'fixture.json').write_text('{}')
assert reap(env).returncode == 0
assert reap(env).returncode == 0
empty(state)
print('ok - failed deletion is durable and reap is repeatable')

for sig in (signal.SIGTERM, signal.SIGINT):
    p, state, env = case('signal-' + str(sig))
    proc = launch(p, env, 'echo started; sleep 30', wait=False)
    for _ in range(200):
        if (state / 'calls.jsonl').exists() and '--stream' in (state / 'calls.jsonl').read_text():
            break
        time.sleep(.05)
    else:
        raise AssertionError('command never started')
    assert reap(env).returncode == 0  # must skip the live job
    assert len(json.loads((state / 'fake-vms.json').read_text())) == 1
    proc.send_signal(sig)
    out, err = proc.communicate(timeout=15)
    assert proc.returncode == 128 + sig, (sig, proc.returncode, err)
    empty(state)
print('ok - live reap skips active jobs; INT and TERM run cleanup')

p, state, env = case('unsafe-input')
assert launch(p, env, options=('--input', '.env')).returncode == 2
assert not (state / 'calls.jsonl').exists()
p, state, env = case('source-symlink')
(p / 'work/tracked.txt').unlink()
(p / 'work/tracked.txt').symlink_to('/etc/passwd')
assert launch(p, env).returncode == 2
assert not (state / 'calls.jsonl').exists()
print('ok - unsafe input and tracked symlink are rejected before Boat')

for history_mode in (False, True):
    for label, selected, target, accepted, carried in [
        ('relative', '.agents/skills/verify-connect', '../../tracked.txt', True, True),
        ('claude-skills', '.claude/skills', '../.agents/skills', True, True),
        ('root-link', 'link', 'tracked.txt', True, True),
        ('root-directory', 'link', '.', True, True),
        ('filtered-path', 'link', '.env.fixture', True, False),
        ('filtered-content', 'link', '.claude/settings.json', True, False),
        ('filtered-key', 'link', 'account-material.txt', True, False),
        ('filtered-directory', 'link', 'filtered-dir', True, False),
        ('filtered-link-path', '.claude/other', '../tracked.txt', True, False),
        ('missing-target', 'link', 'missing.txt', True, False),
        ('unselected-target', 'link', 'untracked-target.txt', True, False),
        ('explicit-target', 'link', 'untracked-target.txt', True, True),
        ('deleted-link', 'link', 'tracked.txt', True, False),
        ('edited-link', 'link', 'tracked.txt', True, True),
        ('chain', 'link', 'target-link', True, True),
        ('directory-chain', 'link', 'directory-link/test-plan/SKILL.md', True, True),
        ('filtered-chain', 'link', 'target-link', True, False),
        ('cycle', 'link', 'target-link', True, False),
        ('chain-escape', 'link', 'target-link/../tracked.txt', True, False),
        ('escape', 'dir/link', '../../outside', False, False),
        ('escape-reenter', 'dir/link', '../../work/tracked.txt', False, False),
        ('absolute', 'dir/link', '/outside', False, False),
        ('secret', 'dir/link', '../API_SECRET=symlink-never-print', False, False),
        ('binary', 'dir/link', b'../bad-\xff', False, False),
    ]:
        p, state, env = case('symlink-' + str(history_mode) + '-' + label, clean_history=True)
        work = p / 'work'
        link = work / selected
        link.parent.mkdir(parents=True, exist_ok=True)
        os.symlink(target, link)
        skill = work / '.agents/skills/test-plan/SKILL.md'
        skill.parent.mkdir(parents=True, exist_ok=True)
        skill.write_text('representative test plan\n')
        (work / '.env.fixture').write_text('excluded target\n')
        settings = work / '.claude/settings.json'
        settings.parent.mkdir(parents=True, exist_ok=True)
        settings.write_text('API_SECRET=symlink-never-print\n')
        filtered = work / 'filtered-dir/.env.fixture'
        filtered.parent.mkdir()
        filtered.write_text('excluded child\n')
        key = work / 'account-material.txt'
        key.write_text('boat_fixture_secret')
        (p / 'home/config').mkdir()
        (p / 'home/config/boat-keys').write_text(str(key) + '\n')
        if label in ('chain', 'filtered-chain', 'cycle', 'chain-escape'):
            (work / 'target-link').symlink_to({
                'chain': 'tracked.txt', 'filtered-chain': '.env.fixture',
                'cycle': 'link', 'chain-escape': '.',
            }[label])
        if label == 'directory-chain':
            (work / 'directory-link').symlink_to('.agents/skills')
        git(work, 'add', '--force', '.')
        if history_mode:
            # Selected history must be complete, so refused targets stay unselected.
            git(work, 'rm', '--cached', '--', '.env.fixture', '.claude/settings.json',
                'filtered-dir/.env.fixture', 'account-material.txt')
        git(work, 'commit', '-qm', 'symlink fixture')
        (work / 'untracked-target.txt').write_text('host file outside selection\n')
        if label == 'deleted-link':
            link.unlink()
        elif label == 'edited-link':
            link.unlink()
            target = 'input.txt'
            link.symlink_to(target)
        if history_mode and not accepted:
            link.unlink()
            git(work, 'add', '--all')
            git(work, 'commit', '-qm', 'remove unsafe link')
        git(work, 'update-ref', 'refs/remotes/origin/main', 'HEAD')
        options = ('--history-depth', '2') if history_mode else ()
        if label == 'explicit-target':
            options += ('--input', 'untracked-target.txt')
        check = ('test -L ' if carried else 'test ! -L ') + shlex.quote(selected) + ' && test -f tracked.txt'
        if carried:
            check += ' && test "$(readlink ' + shlex.quote(selected) + ')" = ' + shlex.quote(target)
            if label in ('claude-skills', 'root-directory'):
                skill_path = selected + ('/test-plan/SKILL.md' if label == 'claude-skills' else '/tracked.txt')
            else:
                skill_path = selected
            check += ' && test -f ' + shlex.quote(skill_path)
        r = launch(p, env, check, options)
        assert r.returncode == (0 if accepted else 2), (history_mode, label, r.stdout, r.stderr)
        assert b'symlink-never-print' not in r.stdout + r.stderr
        if accepted:
            uploaded = json.loads((state / 'uploaded.json').read_text())
            assert (selected in uploaded) == carried, (selected, uploaded)
            assert 'tracked.txt' in uploaded
            notice = ('boat-offload: skipped in-repo symlink: ' + selected + '\n').encode()
            assert r.stderr.count(notice) == (0 if carried else 1), r.stderr
            with tarfile.open(state / 'pushed.tar.gz') as archive:
                if carried:
                    member = archive.getmember(selected)
                    assert member.issym() and member.linkname == target
                assert '.env.fixture' not in archive.getnames()
                assert '.claude/settings.json' not in archive.getnames()
                assert 'account-material.txt' not in archive.getnames()
                assert ('untracked-target.txt' in archive.getnames()) == (label == 'explicit-target')
            empty(state)
        else:
            assert not (state / 'calls.jsonl').exists()
            assert not (p / 'output/upload/source.tar.gz').exists()
    for label in ('submodule', 'parent-component'):
        p, state, env = case('unsafe-entry-' + str(history_mode) + '-' + label, clean_history=True)
        work = p / 'work'
        if label == 'submodule':
            oid = git(work, 'rev-parse', 'HEAD').stdout.decode().strip()
            git(work, 'update-index', '--add', '--cacheinfo', '160000,' + oid + ',module')
            git(work, 'commit', '-qm', 'gitlink fixture')
            if history_mode:
                git(work, 'update-index', '--force-remove', 'module')
                git(work, 'commit', '-qm', 'remove gitlink')
        else:
            (work / 'dir').mkdir()
            (work / 'dir/file').write_text('tracked child\n')
            (work / 'dir/link').symlink_to('../tracked.txt')
            git(work, 'add', '.')
            git(work, 'commit', '-qm', 'tracked directory')
            (work / 'dir').rename(work / 'real-dir')
            (work / 'dir').symlink_to('real-dir')
        git(work, 'update-ref', 'refs/remotes/origin/main', 'HEAD')
        r = launch(p, env, options=('--history-depth', '2') if history_mode else ())
        if history_mode and label == 'submodule':
            assert r.returncode == 2, r.stderr
            assert b'history closure incomplete' in r.stderr
            assert not (state / 'calls.jsonl').exists()
        else:
            assert r.returncode == 2, (history_mode, label, r.stderr)
            assert not (state / 'calls.jsonl').exists()
print('ok - admitted tracked links survive extraction; filtered targets and cycles stay absent; unsafe source/history links and submodules keep their guards')

p, state, other, env, key1, key2, config = multi('ordered')
assert launch(p, env).returncode == 0
assert 'new' in calls(state) and not calls(other)
assert 'deletion' in calls(state)
print('ok - configured accounts preserve first-account priority')

for machine_type in ('default', 'large', 'xlarge'):
    p, state, other, env, key1, key2, config = multi(
        'type-' + machine_type, caps='types=' + machine_type)
    config.write_text(shlex.quote(str(key1)) + ' types=large\n' +
                      shlex.quote(str(key2)) + ' types=' + machine_type + '\n')
    r = launch(p, env, options=('--type', machine_type))
    assert r.returncode == 0, r.stderr
    selected = state if machine_type == 'large' else other
    skipped = other if selected == state else state
    assert not calls(skipped), calls(skipped)
    created = next(json.loads(line) for line in (selected / 'calls.jsonl').read_text().splitlines()
                   if json.loads(line)[0] == 'new')
    assert created[created.index('--type') + 1] == machine_type, created
    assert '--no-env' in created and '--no-snapshots' in created
    job = next(json.loads(f.read_text()) for f in (state / 'jobs').glob('*.json'))
    assert job['type'] == machine_type
    empty(selected)
print('ok - exact Boat machine type reaches the first permitting account without probing disallowed accounts')

p, state, other, env, key1, key2, config = multi('type-no-downgrade',
    second={'remaining': 0}, caps='types=default,large,xlarge')
r = launch(p, env, options=('--type', 'xlarge'))
assert r.returncode == 75, r.stderr
assert not calls(state) and 'new' not in calls(other)
print('ok - exhausted permitted account never downgrades to an available default account')

for configured in (False, True):
    p, state, env = case('type-refused-' + str(configured))
    if configured:
        config = p / 'home/config/boat-keys'
        config.parent.mkdir()
        config.write_text('~/.config/boat/api-key\n')
    r = launch(p, env, options=('--type', 'large'))
    assert r.returncode == 2, r.stderr
    assert b'no Boat account permits machine type large' in r.stderr
    assert result(p)['kind'] == 'invalid'
    assert not calls(state) and not list((state / 'jobs').glob('*.json'))
print('ok - legacy and configured accounts require explicit permission for non-default sizes')

p, state, other, env, key1, key2, config = multi('type-filter-key-screening')
tracked_key = p / 'work/tracked.txt'
tracked_key.write_text(key1.read_text())
config.write_text(str(tracked_key) + ' types=default\n' +
                  str(key2) + ' types=large\n')
r = launch(p, env, 'test ! -e tracked.txt', options=('--type', 'large'))
assert r.returncode == 0, r.stderr
assert json.loads((other / 'uploaded.json').read_text()) == []
assert not calls(state)
empty(other)
print('ok - disallowed accounts still contribute their key paths to upload screening')

p, state, env = case('unknown-type')
assert launch(p, env, options=('--type', 'huge')).returncode == 2
assert not calls(state)
print('ok - unknown machine type fails before contacting Boat')

for name, first in [('day', {'day_remaining': 0}), ('hour', {'hour_remaining': 0}),
                    ('minute', {'minute_remaining': 0}), ('disabled', {'canStart': False}),
                    ('paid', {'nextStartDollars': 1}), ('offline', {'unreachable': True}),
                    ('incomplete', {'hasMore': True})]:
    p, state, other, env, key1, key2, config = multi('skip-' + name, first)
    r = launch(p, env, 'test -z "$BOAT_API_KEY$DEV_SECRET"; echo second-account')
    assert r.returncode == 0, (name, r.stderr)
    assert 'new' not in calls(state) and 'new' in calls(other)
    assert b'second-account' in r.stdout
    assert b'boat_fixture' not in r.stdout + r.stderr
    job = next(json.loads(f.read_text()) for f in (state / 'jobs').glob('*.json'))
    assert job['account_key_file'] == str(key2) and job['cleanup'] == 'deleted'
    empty(other)
print('ok - account-specific provider budgets, costs and availability skip to the next key')

p, state, other, env, key1, key2, config = multi('missing-first-key')
key1.unlink()
assert launch(p, env).returncode == 0
empty(other)

for name, count, cap, expected in [('live-below', 5, 'live_cap=6', 0),
                                    ('live-full', 6, 'live_cap=6', 75),
                                    ('pending-below', 5, 'pending_cap=6', 0),
                                    ('pending-full', 6, 'pending_cap=6', 75)]:
    p, state, other, env, key1, key2, config = multi(name, {'remaining': 0}, caps=cap)
    if name.startswith('live'):
        (other / 'fake-vms.json').write_text(json.dumps([{'id': 'bx_foreign' + str(i)} for i in range(count)]))
    else:
        reserved(state, key2, count)
    r = launch(p, env)
    assert r.returncode == expected, (name, r.stderr)
    assert ('new' in calls(other)) == (expected == 0)
    if name.startswith('live'):
        assert len(json.loads((other / 'fake-vms.json').read_text())) == count
    else:
        assert all(json.loads(f.read_text())['cleanup'] == 'pending'
                   for f in (state / 'jobs').glob('reserved-*.json'))
print('ok - each configured live and pending cap allows its last slot and rejects overflow')

p, state, other, env, key1, key2, config = multi('per-account-daily')
today = datetime.datetime.now(datetime.timezone.utc).date().isoformat()
(state / 'daily.json').write_text(json.dumps({'date': today, 'attempts': 75}))
assert launch(p, env).returncode == 0
assert json.loads((state / 'daily.json').read_text())['attempts'] == 75
second_daily, = state.glob('daily-*.json')
assert json.loads(second_daily.read_text())['attempts'] == 1
second_daily.write_text(json.dumps({'date': today, 'attempts': 169}))
assert launch(p, env, options=('--output', str(p / 'last-slot'))).returncode == 0
assert json.loads(second_daily.read_text())['attempts'] == 170
assert launch(p, env, options=('--output', str(p / 'no-slot'))).returncode == 75
print('ok - default daily counter is preserved and second account has its own configured daily cap')

def configure_paid(p, env, cap=None):
    key = Path(env['HOME']) / '.config/boat/api-key'
    config = p / 'home/config/boat-keys'
    config.parent.mkdir(exist_ok=True)
    line = shlex.quote(str(key))
    if cap is not None:
        line += ' paid_daily_usd=' + cap
    config.write_text(line + '\n')
    return config

def paid_fixture(day=0, price='0.03', minute=10, hour=10, **extra):
    body = dict(minute_remaining=minute, hour_remaining=hour, day_remaining=day,
                nextStartDollars=float(Decimal(price)), **extra)
    return body

def paid_record(state):
    path = state / 'daily.json'
    if not path.exists():
        return None
    return json.loads(path.read_text())

help_text = subprocess.run(['bash', str(repo / 'bin/fm-boat-run.sh'), '--help'],
                           capture_output=True, text=True, timeout=10)
assert help_text.returncode == 0, help_text.stderr
assert 'paid_daily_usd' in help_text.stdout
assert 'paid daily cap reached' in help_text.stdout
print('ok - Boat help names the paid daily cap and its refusal')

p, state, env = case('paid-absent', paid_fixture(day=0, price='0.03'))
r = launch(p, env)
assert r.returncode == 75, r.stderr
assert result(p)['kind'] == 'unavailable'
assert result(p)['error'] == 'Boat cannot start within the included budget'
assert 'new' not in calls(state)
assert paid_record(state) is None
print('ok - a missing paid_daily_usd still refuses a priced start')

p, state, env = case('paid-under-cap', paid_fixture(day=0, price='0.03'))
configure_paid(p, env, '5')
r = launch(p, env)
assert r.returncode == 0, r.stderr
assert result(p)['kind'] == 'completed'
recorded = paid_record(state)
assert recorded['date'] == datetime.datetime.now(datetime.timezone.utc).date().isoformat()
assert recorded['attempts'] == 1
assert recorded['paid_usd'] == '0.03'
assert calls(state).count('new') == 1
empty(state)
print('ok - a priced start under the cap skips only the exhausted day window and records spend')

p, state, env = case('paid-exact-cap', paid_fixture(day=0, price='0.06'))
configure_paid(p, env, '0.06')
assert launch(p, env).returncode == 0
assert paid_record(state)['paid_usd'] == '0.06'
(state / 'fixture.json').write_text(json.dumps(paid_fixture(day=0, price='0.03')))
before = (state / 'daily.json').read_text()
r = launch(p, env, options=('--output', str(p / 'over')))
assert r.returncode == 75, r.stderr
over = json.loads((p / 'over/result.json').read_text())
assert over['kind'] == 'unavailable' and over['error'] == 'paid daily cap reached'
assert b'paid daily cap reached' in r.stderr
assert (state / 'daily.json').read_text() == before
assert calls(state).count('new') == 1
empty(state)
print('ok - spend equal to the cap is allowed and the next priced start names paid daily cap reached')

for window, settings in (
        ('minute', paid_fixture(day=0, minute=0)),
        ('hour', paid_fixture(day=0, hour=0))):
    p, state, env = case('paid-' + window + '-still-applies', settings)
    configure_paid(p, env, '5')
    r = launch(p, env)
    assert r.returncode == 75, (window, r.stderr)
    assert result(p)['error'] == 'Boat ' + window + ' start cap reached'
    assert paid_record(state) is None
    assert 'new' not in calls(state)
print('ok - minute and hour windows still refuse a start the paid cap would allow')

p, state, env = case('paid-free-day-still-applies', paid_fixture(day=0, price='0'))
configure_paid(p, env, '5')
r = launch(p, env)
assert r.returncode == 75, r.stderr
assert result(p)['error'] == 'Boat day start cap reached'
assert paid_record(state) is None
print('ok - an included start still stops when the day window is exhausted')

p, state, env = case('paid-disabled', paid_fixture(day=0, price='0.03', canStart=False))
configure_paid(p, env, '5')
r = launch(p, env)
assert r.returncode == 75, r.stderr
assert result(p)['error'] == 'Boat cannot start within the included budget'
assert paid_record(state) is None
assert 'new' not in calls(state)
print('ok - canStart false still refuses before any paid spend is recorded')

p, state, env = case('paid-yesterday', paid_fixture(day=0, price='0.03'))
configure_paid(p, env, '0.03')
yesterday = (datetime.datetime.now(datetime.timezone.utc).date() -
             datetime.timedelta(days=1)).isoformat()
(state / 'daily.json').write_text(json.dumps({'date': yesterday, 'attempts': 74, 'paid_usd': '0.03'}))
assert launch(p, env).returncode == 0
today = datetime.datetime.now(datetime.timezone.utc).date().isoformat()
assert paid_record(state) == {'date': today, 'attempts': 1, 'paid_usd': '0.03'}
empty(state)
print('ok - paid spend from an earlier UTC day does not count against today')

p, state, env = case('paid-preserves-free', paid_fixture(day=10, price='0.03'))
configure_paid(p, env, '5')
assert launch(p, env).returncode == 0
(state / 'fixture.json').write_text(json.dumps(paid_fixture(day=10, price='0')))
assert launch(p, env, options=('--output', str(p / 'free'))).returncode == 0
assert paid_record(state)['paid_usd'] == '0.03'
assert paid_record(state)['attempts'] == 2
empty(state)
print('ok - an included start keeps the paid spend already recorded today')

p, state, env = case('paid-lost-create', paid_fixture(day=0, price='0.03', lost_create=True))
configure_paid(p, env, '0.03')
r = launch(p, env)
assert r.returncode == 69, r.stderr
assert paid_record(state)['paid_usd'] == '0.03'
assert paid_record(state)['attempts'] == 1
(state / 'fixture.json').write_text(json.dumps(paid_fixture(day=0, price='0.03')))
r = launch(p, env, options=('--output', str(p / 'after-loss')))
assert r.returncode == 75, r.stderr
assert json.loads((p / 'after-loss/result.json').read_text())['error'] == 'paid daily cap reached'
assert paid_record(state)['paid_usd'] == '0.03'
print('ok - a lost create keeps the paid spend and the next start stops at the cap')

p, state, env = case('paid-local-daily-still-applies', paid_fixture(day=10, price='0.03'))
configure_paid(p, env, '5')
config = p / 'home/config/boat-keys'
config.write_text(config.read_text().strip() + ' daily_cap=1\n')
assert launch(p, env).returncode == 0
assert paid_record(state)['attempts'] == 1
(state / 'fixture.json').write_text(json.dumps(paid_fixture(day=10, price='0.03')))
r = launch(p, env, options=('--output', str(p / 'local-full')))
assert r.returncode == 75, r.stderr
assert json.loads((p / 'local-full/result.json').read_text())['error'] == 'local daily start cap reached'
assert paid_record(state)['paid_usd'] == '0.03'
empty(state)
print('ok - the local daily start cap still applies while paid budget remains')

p, state, env = case('paid-corrupt-record', paid_fixture(day=10, price='0.03'))
configure_paid(p, env, '5')
today = datetime.datetime.now(datetime.timezone.utc).date().isoformat()
(state / 'daily.json').write_text(json.dumps({'date': today, 'attempts': 1, 'paid_usd': 'nope'}))
before = (state / 'daily.json').read_text()
r = launch(p, env)
assert r.returncode == 69, r.stderr
assert result(p)['error'] == 'invalid recorded paid spend'
assert (state / 'daily.json').read_text() == before
assert 'new' not in calls(state)
print('ok - a corrupt paid spend record refuses the start and stays unchanged')

seed = 20261203
rng = random.Random(seed)
cap = Decimal('1.00')
prices = ['0', '0.03', '0.05', '0.07', '0.10', '0.25', '0.50']
windows = ('clear', 'minute', 'hour', 'day')
p, state, env = case('paid-model')
configure_paid(p, env, format(cap, 'f'))
expected = Decimal(0)
admitted = 0
for step in range(16):
    window = rng.choice(windows)
    price = Decimal(rng.choice(prices))
    (state / 'fixture.json').write_text(json.dumps(paid_fixture(
        day=0 if window == 'day' else 10,
        price=format(price, 'f'),
        minute=0 if window == 'minute' else 10,
        hour=0 if window == 'hour' else 10)))
    before = (state / 'daily.json').read_text() if (state / 'daily.json').exists() else None
    output = p / ('model-' + str(step))
    r = launch(p, env, options=('--output', str(output)))
    detail = (seed, step, window, format(price, 'f'), format(expected, 'f'), r.returncode, r.stderr)
    blocked = (window in ('minute', 'hour') or (window == 'day' and price == 0)
               or (price > 0 and expected + price > cap))
    if blocked:
        assert r.returncode == 75, detail
        body = json.loads((output / 'result.json').read_text())
        if window == 'minute':
            assert body['error'] == 'Boat minute start cap reached', detail
        elif window == 'hour':
            assert body['error'] == 'Boat hour start cap reached', detail
        elif price == 0:
            assert body['error'] == 'Boat day start cap reached', detail
        else:
            assert body['error'] == 'paid daily cap reached', detail
        after = (state / 'daily.json').read_text() if (state / 'daily.json').exists() else None
        assert after == before, detail
    else:
        assert r.returncode == 0, detail
        expected += price
        admitted += 1
        body = paid_record(state)
        assert Decimal(body['paid_usd']) == expected, detail
        assert body['attempts'] == admitted, detail
        assert Decimal(body['paid_usd']) <= cap, detail
print('ok - randomized admission keeps paid spend conserved and inside the cap (seed %s)' % seed)

p, state, env = case('paid-absent-model')
rng = random.Random(seed)
expected_attempts = 0
for step in range(8):
    window = rng.choice(windows)
    price = Decimal(rng.choice(prices))
    (state / 'fixture.json').write_text(json.dumps(paid_fixture(
        day=0 if window == 'day' else 10,
        price=format(price, 'f'),
        minute=0 if window == 'minute' else 10,
        hour=0 if window == 'hour' else 10)))
    before = (state / 'daily.json').read_text() if (state / 'daily.json').exists() else None
    output = p / ('absent-' + str(step))
    r = launch(p, env, options=('--output', str(output)))
    detail = (seed, step, window, format(price, 'f'), r.returncode, r.stderr)
    priced = price > 0
    blocked = priced or window in ('minute', 'hour', 'day')
    if blocked:
        assert r.returncode == 75, detail
        body = json.loads((output / 'result.json').read_text())
        if priced:
            assert body['error'] == 'Boat cannot start within the included budget', detail
        elif window == 'minute':
            assert body['error'] == 'Boat minute start cap reached', detail
        elif window == 'hour':
            assert body['error'] == 'Boat hour start cap reached', detail
        else:
            assert body['error'] == 'Boat day start cap reached', detail
        after = (state / 'daily.json').read_text() if (state / 'daily.json').exists() else None
        assert after == before, detail
    else:
        assert r.returncode == 0, detail
        expected_attempts += 1
        assert paid_record(state)['attempts'] == expected_attempts, detail
        assert paid_record(state)['paid_usd'] == '0', detail
print('ok - without paid_daily_usd a randomized sequence never admits a priced start (seed %s)' % seed)

for name, settings in [('owned-reap', {'delete_failed': True}),
                        ('owned-lost-create', {'lost_create': True})]:
    p, state, other, env, key1, key2, config = multi(name, {'remaining': 0}, settings)
    (state / 'fake-vms.json').write_text(json.dumps([{'id': 'bx_fixture0'}]))
    r = launch(p, env)
    assert r.returncode == (70 if name == 'owned-reap' else 69), r.stderr
    assert len(json.loads((state / 'fake-vms.json').read_text())) == 1
    if name == 'owned-reap':
        config.unlink()
        (other / 'fixture.json').write_text('{}')
        assert reap(env).returncode == 0
        assert reap(env).returncode == 0
    empty(other)
    assert len(json.loads((state / 'fake-vms.json').read_text())) == 1
    assert 'delete' not in calls(state)
print('ok - lost-create cleanup and reap after removing config use the owning account only')

p, state, other, env, key1, key2, config = multi(
    'environment-list-cleanup', {'remaining': 0},
    {'required_environment': 'temp-max-dev', 'deletion_forbidden': True, 'delete_failed': True},
    caps='live_cap=6 pending_cap=6 daily_cap=170 environment=temp-max-dev cleanup_confirmation=list')
assert launch(p, env).returncode == 70
job = next(json.loads(f.read_text()) for f in (state / 'jobs').glob('*.json'))
assert job['cleanup_confirmation'] == 'list'
config.unlink()
(other / 'fixture.json').write_text(json.dumps({'deletion_forbidden': True}))
assert reap(env).returncode == 0
assert 'delete' in calls(other) and 'deletion' not in calls(other)
empty(other)
print('ok - environment-scoped create retains --no-env and list cleanup survives config removal')

p, state, other, env, key1, key2, config = multi(
    'list-cleanup', {'remaining': 0}, {'deletion_forbidden': True}, caps='cleanup_confirmation=list')
assert launch(p, env).returncode == 0
assert 'delete' in calls(other) and 'deletion' not in calls(other)
empty(other)
print('ok - list-based cleanup completes without the restricted deletion endpoint')

p, state, other, env, key1, key2, config = multi('legacy-reservations')
for i in range(2):
    (state / 'jobs' / ('legacy-' + str(i) + '.json')).write_text(json.dumps({'cleanup': 'pending'}))
assert launch(p, env).returncode == 0
assert 'new' not in calls(state)
empty(other)
print('ok - legacy pending records count against the default account only')

for index, text in enumerate(['', 'relative/path', '~/.config/boat/api-key live_cap=0',
                              '~/.config/boat/api-key live_cap=x', '~/.config/boat/api-key wrong=3',
                              '~/.config/boat/api-key cleanup_confirmation=invalid',
                              '~/.config/boat/api-key environment=',
                              '~/.config/boat/api-key types=',
                              '~/.config/boat/api-key types=huge',
                              '~/.config/boat/api-key types=default,',
                              '~/.config/boat/api-key types=default,default',
                              '~/.config/boat/api-key types=default types=large',
                              '~/.config/boat/api-key live_cap=3 live_cap=4',
                              '~/.config/boat/api-key paid_daily_usd=0',
                              '~/.config/boat/api-key paid_daily_usd=-1',
                              '~/.config/boat/api-key paid_daily_usd=abc',
                              '~/.config/boat/api-key paid_daily_usd=',
                              '~/.config/boat/api-key paid_daily_usd=NaN',
                              '~/.config/boat/api-key paid_daily_usd=inf',
                              '~/.config/boat/api-key paid_daily_usd=1 paid_daily_usd=2',
                              '~/.config/boat/api-key\n~/.config/boat/api-key', '"unterminated']):
    p, state, other, env, key1, key2, config = multi('invalid-config-' + str(index))
    config.write_text(text)
    assert launch(p, env).returncode == 2
    assert not calls(state) and not calls(other)
print('ok - invalid configuration fails before contacting any account')

p, state, other, env, key1, key2, config = multi('tracked-key-file', {'remaining': 0})
tracked_key = p / 'work/tracked.txt'
tracked_key.write_text(key2.read_text())
config.write_text(str(key1) + '\n' + str(tracked_key) + '\n')
assert launch(p, env, 'test ! -e tracked.txt').returncode == 0
assert json.loads((other / 'uploaded.json').read_text()) == []
assert launch(p, env, options=('--output', str(p / 'extra-key'), '--input', 'tracked.txt')).returncode == 2
empty(other)
print('ok - configured key files are excluded from tracked source and refused as extra inputs')

p, state, other, env, key1, key2, config = multi('both-full', {'remaining': 0}, {'remaining': 0})
assert launch(p, env).returncode == 75
assert 'new' not in calls(state) + calls(other)
print('ok - exhausted accounts return capacity unavailable without a create')

for name, contents, included in [
    ('npmrc-safe', 'registry=https://registry.npmjs.org/\n', True),
    ('npmrc-credential', '//registry.npmjs.org/:_authToken=fixture-only\n', False),
    ('role-security-safe', '# Security compliance\nReview changes.\n', True),
    ('role-release-safe', '# Release engineer\nReview release readiness.\n', True),
    ('role-secret', 'API_SECRET=fixture-only\n', False),
    ('reimage-safe', '# Reimage development\nRebuild the development image.\n', True),
    ('reimage-secret', 'API_SECRET=fixture-only\n', False),
    ('settings-safe', '{"permissions":{"allow":["Bash(npm test)"]}}', True),
    ('settings-secret', '{"env":{"API_SECRET":"fixture-only"}}', False),
    ('settings-bearer', '{"header":"Bearer fixture-only"}', False),
    ('settings-bearer-short', '{"header":"Bearer a9F2k7Q4m8X"}', False),
    ('settings-bearer-single', '{"header":"Bearer x"}', False),
    ('settings-bearer-prose-prefix', '{"header":"Bearer shares-private"}', False),
    ('settings-bearer-quoted-noun', '{"header":"Bearer decisions"}', False),
    ('settings-private-key', '-----BEGIN PRIVATE KEY-----\nfixture-only', False),
    ('settings-postgresql', '{"env":{"DATABASE_URL":"postgresql://app:dbpass@db.internal/app"}}', False),
]:
    p, state, env = case(name)
    selected = '.npmrc' if name.startswith('npmrc') else '.claude/settings.json'
    if name.startswith('reimage-'):
        selected = '.claude/commands/reimage-dev.md'
    if name == 'settings-postgresql':
        selected = '.claude/settings.local.json'
    if name.startswith('role-'):
        role = 'release-engineer' if name == 'role-release-safe' else 'security-compliance'
        selected = '.github/tools/jev/vendor/.claude/agents/' + role + '.md'
    target = p / 'work' / selected
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(contents)
    for secret_path in ('.ssh/file', '.aws/file', '.config/file', '.claude/unlisted.json',
                        '.github/tools/jev/vendor/.claude/agents/unlisted.md'):
        secret = p / 'work' / secret_path
        secret.parent.mkdir(parents=True, exist_ok=True)
        secret.write_text('excluded even without credentials')
    vendor = p / 'work/vendor/lib.js'
    vendor.parent.mkdir()
    vendor.write_text('module.exports = {}')
    git(p / 'work', 'add', '--force', '.')
    git(p / 'work', 'commit', '-qm', 'allowlist fixture')
    r = launch(p, env)
    assert r.returncode == 0, (name, r.stderr)
    uploaded = json.loads((state / 'uploaded.json').read_text())
    assert (selected in uploaded) == included, (name, uploaded)
    assert 'vendor/lib.js' in uploaded
    assert not any(x.startswith(('.ssh/', '.aws/', '.config/')) or x == '.claude/unlisted.json'
                   for x in uploaded)
    assert '.github/tools/jev/vendor/.claude/agents/unlisted.md' not in uploaded
    if not included:
        assert b'excluded allowlisted file' in r.stderr
        assert b'fixture-only' not in r.stdout + r.stderr
        assert b'dbpass' not in r.stdout + r.stderr
        assert b'a9F2k7Q4m8X' not in r.stdout + r.stderr
    empty(state)
print('ok - narrow clean settings upload, credential-bearing exceptions warn without content, secret paths stay excluded')

p, state, env = case('bounded-history', clean_history=True)
work = p / 'work'
for i in range(5):
    (work / 'tracked.txt').write_text('version ' + str(i) + '\n')
    git(work, 'add', 'tracked.txt')
    git(work, 'commit', '-qm', 'history ' + str(i))
git(work, 'update-ref', 'refs/remotes/origin/main', 'HEAD')
base_tip = git(work, 'rev-parse', 'HEAD').stdout.decode().strip()
old = git(work, 'rev-parse', 'HEAD~2').stdout.decode().strip()
git(work, 'checkout', '-qb', 'feature', 'HEAD~1')
(work / 'feature.txt').write_text('feature\n')
git(work, 'add', 'feature.txt')
git(work, 'commit', '-qm', 'feature tip')
head = git(work, 'rev-parse', 'HEAD').stdout.decode().strip()
git(work, 'config', 'remote.origin.url', 'https://user:fixture-only@example.invalid/repo')
git(work, 'update-ref', 'refs/heads/private-unrelated', old)
git(work, 'update-ref', 'refs/tags/private-tag', old)
git(work, 'update-ref', 'refs/stash', old)
(work / 'tracked.txt').write_text('dirty edit\n')
(work / 'deleted.txt').unlink(missing_ok=True)
check = """import pathlib,subprocess
def git(*args): return subprocess.check_output(['git',*args]).decode().strip()
assert git('rev-parse','HEAD') == head_tip
assert git('rev-parse','origin/main') == base_tip
assert git('rev-list','--count','--all') == '3'
assert subprocess.run(['git','cat-file','-e',old],capture_output=True).returncode != 0
assert set(git('for-each-ref','--format=%(refname)').splitlines()) == {'refs/heads/fm-boat-test','refs/remotes/origin/main','refs/heads/fm-boat-ref-' + base_tip}
assert git('remote') == ''
assert not pathlib.Path('.git/logs').exists()
assert not pathlib.Path('.git/objects/info/alternates').exists()
assert pathlib.Path('tracked.txt').read_text() == 'dirty edit\\n'
assert not pathlib.Path('deleted.txt').exists()
assert git('status','--porcelain')
assert git('fsck','--no-reflogs') == ''
"""
check = f"head_tip={head!r}; base_tip={base_tip!r}; old={old!r}\n" + check
r = launch(p, env, 'python3 -c ' + shlex.quote(check), ('--history-depth', '2'))
assert r.returncode == 0, (r.stdout, r.stderr, result(p))
assert result(p)['history'] == 'screened'
with tarfile.open(state / 'pushed.tar.gz') as archive:
    assert any(n.startswith('.git/objects/pack/') for n in archive.getnames())
empty(state)
print('ok - real Git preserves both tips, bounded ancestry and tracked edits without unrelated refs/config/reflogs')

# Oracle: the Test wrapper's former remote bootstrap, verbatim. The adapter's
# synthetic repository replaced it and must produce the same commits, refs,
# index and status for the same screened archive.
ORACLE_SYNTHETIC = '''set -euo pipefail
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export GIT_AUTHOR_NAME=Boat-test GIT_COMMITTER_NAME=Boat-test
export GIT_AUTHOR_EMAIL=boat-test@example.invalid GIT_COMMITTER_EMAIL=boat-test@example.invalid
export GIT_AUTHOR_DATE=2000-01-01T00:00:00Z GIT_COMMITTER_DATE=2000-01-01T00:00:00Z
git init --quiet
empty=$(git mktree </dev/null)
base=$(printf 'Empty conservative test base\\n' | git commit-tree "$empty")
git add --all --force -- .
tree=$(git write-tree)
head=$(printf 'Adapter-filtered test source\\n' | git commit-tree "$tree" -p "$base")
git update-ref refs/heads/fm-boat-test "$head"
git symbolic-ref HEAD refs/heads/fm-boat-test
git update-ref refs/remotes/origin/main "$base"
'''
GIT_VIEW = ('export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null; '
            'git rev-parse HEAD origin/main HEAD^{tree} origin/main^{tree} && git symbolic-ref HEAD && '
            "git for-each-ref --format='%(refname) %(objectname)' && git ls-files -s && "
            'git log --all --format=%H%x09%P%x09%an%x09%ae%x09%aI%x09%cI%x09%s && '
            'echo "remotes=[$(git remote)]" && echo "status=[$(git status --porcelain --untracked-files=all)]"')
seed = 3203
rng = random.Random(seed)
for index in range(6):
    p, state, env = case('synthetic-oracle-' + str(index), clean_history=True)
    work = p / 'work'
    names = []
    for n in range(rng.randint(3, 9)):
        parts = [rng.choice(['src', 'a b', 'deep/er', 'ünï', 'x']) for _ in range(rng.randint(0, 2))]
        names.append('/'.join(parts + ['f' + str(n) + rng.choice(['.ts', '.sh', '', '.txt'])]))
    for name in names:
        path = work / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(bytes(rng.randrange(256) for _ in range(rng.randint(0, 64))))
        if rng.random() < .4:
            path.chmod(0o755)
    (work / '.gitignore').write_text(names[0].rsplit('/', 1)[-1] + '\n')
    git(work, 'add', '--force', '--', '.gitignore', *names)
    if rng.random() < .5:
        (work / 'link').symlink_to(names[1])
        git(work, 'add', '--', 'link')
    git(work, 'commit', '-qm', 'oracle host commit ' + str(index))
    (work / names[2]).write_bytes(b'working edit ' + str(index).encode() + b'\n')
    staged = work / ('staged-' + str(index) + '.ts')
    staged.write_text('staged\n')
    git(work, 'add', '--', staged.name)
    if rng.random() < .5:
        (work / names[-1]).unlink()
    r = launch(p, env, GIT_VIEW)
    assert r.returncode == 0, (seed, index, names, r.stdout, r.stderr, result(p))
    assert result(p)['history'] == 'synthetic', result(p)
    oracle = p / 'oracle'
    oracle.mkdir()
    expected = subprocess.run(
        ['bash', '-c', 'tar xzf "$1" -C "$2" && cd "$2" && bash -c "$3" && bash -c "$4"', 'oracle',
         str(state / 'pushed.tar.gz'), str(oracle), ORACLE_SYNTHETIC, GIT_VIEW],
        capture_output=True, env={**{k: v for k, v in os.environ.items() if not k.startswith('GIT_')},
                                  'HOME': str(p / 'user')})
    assert expected.returncode == 0, expected.stderr
    assert r.stdout == expected.stdout, (seed, index, names, r.stdout, expected.stdout)
    view = r.stdout.decode()
    assert 'oracle host commit' not in view and 'Fixture' not in view, view
    assert len(re.findall(r'Boat-test\tboat-test@example\.invalid\t2000-01-01T00:00:00(?:Z|\+00:00)\t', view)) == 2, view
    assert 'remotes=[]' in view and 'status=[]' in view, view
    empty(state)
print('ok - synthetic repository matches the former wrapper bootstrap on generated sources (seed ' +
      str(seed) + ') with no host identity, remotes or dirty status')



def manifest(p, work, *, depth=2, objects=None, templates=None, source=None):
    head = git(work, 'rev-parse', 'HEAD').stdout.decode().strip()
    source_ref = git(work, 'symbolic-ref', 'HEAD').stdout.decode().strip()
    git(work, 'update-ref', 'refs/heads/input-base', 'HEAD')
    value = dict(schema='fm-boat-history.v1', source=str(source or work), head=head,
                 head_ref=source_ref, refs={'refs/remotes/origin/main':
                 {'ref': 'refs/heads/input-base', 'oid': head}}, depth=depth,
                 objects=objects or [], templates=templates or [])
    path = p / 'history.json'
    path.write_text(json.dumps(value))
    return path, value


p, state, env = case('explicit-old-input', clean_history=True)
work = p / 'work'
(work / '.env.example').write_text('# Empty configuration template\nAPI_TOKEN=\nURL=""\n')
(work / 'historical.txt').write_text('requested historical bytes\n')
git(work, 'add', '-f', '.env.example', 'historical.txt')
git(work, 'commit', '-qm', 'old snapshot')
old = git(work, 'rev-parse', 'HEAD').stdout.decode().strip()
blob = git(work, 'rev-parse', 'HEAD:historical.txt').stdout.decode().strip()
(work / 'historical.txt').rename(p / 'historical.saved')
git(work, 'add', '-u')
git(work, 'commit', '-qm', 'remove historical file')
tree = git(work, 'rev-parse', 'HEAD^{tree}').stdout.decode().strip()
parent = git(work, 'rev-parse', 'HEAD').stdout.decode().strip()
unsafe = None
for i in range(1002):
    message = 'API_SECRET=fixture-never-upload' if i == 500 else 'safe history ' + str(i)
    parent = git(work, 'commit-tree', tree, '-p', parent, '-m', message).stdout.decode().strip()
    if i == 500:
        unsafe = parent
git(work, 'update-ref', 'HEAD', parent)
(work / 'tracked.txt').write_text('current working bytes\n')
(work / 'staged.txt').write_text('staged addition\n')
git(work, 'add', 'staged.txt')
path, value = manifest(p, work, depth=1, templates=['.env.example'], objects=[
    {'commit': old, 'path': 'historical.txt', 'oid': blob}])
check = f"""import pathlib,subprocess
def git(*args): return subprocess.check_output(['git',*args]).decode().strip()
assert git('rev-parse','HEAD') == {parent!r}
assert git('show',{old + ':historical.txt'!r}) == 'requested historical bytes'
assert subprocess.run(['git','cat-file','-e',{unsafe!r}],capture_output=True).returncode != 0
assert pathlib.Path('tracked.txt').read_text() == 'current working bytes\\n'
assert pathlib.Path('staged.txt').read_text() == 'staged addition\\n'
assert pathlib.Path('.env.example').read_text() == '# Empty configuration template\\nAPI_TOKEN=\\nURL=\"\"\\n'
assert git('fsck','--no-reflogs') == ''
subprocess.run(['git','clone','--quiet','--shared','--no-checkout','.', '../clone'],check=True)
assert subprocess.check_output(['git','-C','../clone','show',{old + ':historical.txt'!r}]).strip() == b'requested historical bytes'
assert subprocess.check_output(['git','-C','../clone','show','HEAD:.env.example']).endswith(b'URL=\"\"\\n')
"""
r = launch(p, env, 'python3 -c ' + shlex.quote(check), ('--history-input', str(path)))
assert r.returncode == 0, (r.stdout, r.stderr, result(p))
proof = result(p)['history_input']
assert proof['sha256'] == hashlib.sha256(path.read_bytes()).hexdigest()
assert proof['head'] == parent and proof['objects'] == value['objects']
assert proof['source'] == str(work) and proof['refs'] == value['refs']
with tarfile.open(state / 'pushed.tar.gz') as archive:
    assert archive.extractfile('.env.example').read() == (work / '.env.example').read_bytes()
    config = archive.extractfile('.git/config').read()
    assert str(work).encode() not in config and b'url' not in config
empty(state)
print('ok - pinned exact snapshot beyond 1000 preserves source bytes and blank template through real shallow clone')

# Reviewed root templates are also admitted in ordinary depth mode.
git(work, 'update-ref', 'refs/remotes/origin/main', parent)
r = next_run(p, env, options=('--history-depth', '1'))
assert r.returncode == 0, r.stderr
with tarfile.open(state / 'pushed.tar.gz') as archive:
    assert '.env.example' in archive.getnames()

# The selected old commit must still pass the ordinary commit/content guards.
value['objects'][0]['commit'] = unsafe
value['objects'][0]['path'] = 'tracked.txt'
value['objects'][0]['oid'] = git(work, 'rev-parse', unsafe + ':tracked.txt').stdout.decode().strip()
path.write_text(json.dumps(value))
before = creates(state)
r = next_run(p, env, options=('--history-input', str(path)))
assert r.returncode == 2 and b'credential-looking or binary commit' in r.stderr, r.stderr
assert creates(state) == before and not (p / 'output/upload/source.tar.gz').exists()
print('ok - selecting credential-bearing history refuses before allocation without synthetic fallback')

p, state, env = case('input-old-secret-blob', clean_history=True)
work = p / 'work'
(work / 'old.txt').write_text('API_SECRET=fixture-never-upload\n')
git(work, 'add', 'old.txt')
git(work, 'commit', '-qm', 'old blob')
old = git(work, 'rev-parse', 'HEAD').stdout.decode().strip()
blob = git(work, 'rev-parse', 'HEAD:old.txt').stdout.decode().strip()
(work / 'old.txt').rename(p / 'old.saved')
git(work, 'add', '-u')
git(work, 'commit', '-qm', 'remove old blob')
path, _ = manifest(p, work, depth=1, objects=[{'commit': old, 'path': 'old.txt', 'oid': blob}])
r = launch(p, env, options=('--history-input', str(path)))
assert r.returncode == 2 and b'old.txt' in r.stderr, r.stderr
assert b'fixture-never-upload' not in r.stderr and not (state / 'calls.jsonl').exists()
print('ok - required credential-bearing historical blob refuses before provisioning')

p, state, env = case('input-preflight-copy', clean_history=True)
work = p / 'work'
(work / '.env.example').write_text('API_TOKEN=\n')
git(work, 'add', '-f', '.env.example')
git(work, 'commit', '-qm', 'template baseline')
common = git(work, 'rev-parse', 'HEAD').stdout.decode().strip()
git(work, 'checkout', '-qb', 'main-input')
(work / 'main.txt').write_text('main change\n')
git(work, 'add', 'main.txt')
git(work, 'commit', '-qm', 'main change')
base_tip = git(work, 'rev-parse', 'HEAD').stdout.decode().strip()
git(work, 'checkout', '-qb', 'feature-input', common)
(work / 'feature.txt').write_text('feature change\n')
git(work, 'add', 'feature.txt')
git(work, 'commit', '-qm', 'feature change')
head = git(work, 'rev-parse', 'HEAD').stdout.decode().strip()
path, value = manifest(p, work, depth=2, templates=['.env.example'], objects=[
    {'commit': head, 'path': '.env.example',
     'oid': git(work, 'rev-parse', 'HEAD:.env.example').stdout.decode().strip()}])
git(work, 'update-ref', 'refs/heads/input-base', base_tip)
value['refs']['refs/remotes/origin/main']['oid'] = base_tip
path.write_text(json.dumps(value))
check = f"""import pathlib,subprocess
def git(*args): return subprocess.check_output(['git',*args]).decode().strip()
assert git('rev-parse','HEAD') == {head!r}
assert git('rev-parse','origin/main') == {base_tip!r}
subprocess.run(['git','clone','--quiet','--shared','--no-checkout','.', '../preflight'],check=True)
def copy(*args): return subprocess.check_output(['git','-C','../preflight',*args]).decode().strip()
copy('update-ref','refs/remotes/origin/main',{base_tip!r})
copy('checkout','--quiet','--detach',{head!r})
copy('-c','user.name=Fixture','-c','user.email=fixture@example.invalid','merge','--quiet','--no-ff','--no-edit',{base_tip!r})
assert copy('rev-parse','HEAD^1') == {head!r}
assert copy('rev-parse','HEAD^2') == {base_tip!r}
assert pathlib.Path('../preflight/.env.example').read_text() == 'API_TOKEN=\\n'
assert pathlib.Path('../preflight/main.txt').read_text() == 'main change\\n'
assert pathlib.Path('../preflight/feature.txt').read_text() == 'feature change\\n'
assert copy('status','--porcelain') == ''
assert copy('fsck','--no-reflogs') == ''
"""
r = launch(p, env, 'python3 -c ' + shlex.quote(check), ('--history-input', str(path)))
assert r.returncode == 0, (r.stdout, r.stderr, result(p))
empty(state)
print('ok - exact-head preflight clone, checkout and merge retain both parents and template bytes')

for label, contents in [('blank', 'SECRET=\n'), ('secret', 'SECRET=fixture-never-upload\n'),
                         ('issued', '# ghp_012345678901234567890123\n'),
                         ('binary', 'SECRET=\n\x00')]:
    p, state, env = case('input-template-' + label, clean_history=True)
    work = p / 'work'
    (work / '.env.example').write_text(contents)
    git(work, 'add', '-f', '.env.example')
    git(work, 'commit', '-qm', 'template')
    path, _ = manifest(p, work, depth=1, templates=['.env.example'])
    r = launch(p, env, options=('--history-input', str(path)))
    assert r.returncode == (0 if label == 'blank' else 2), (label, r.stderr)
    if label != 'blank':
        assert b'fixture-never-upload' not in r.stderr
        assert not (state / 'calls.jsonl').exists()
print('ok - explicit template admission screens exact bytes and never admits populated values or issued keys')

for label in ('changed-ref', 'wrong-object', 'wrong-head', 'unavailable', 'secret-url', 'excluded-template'):
    p, state, env = case('input-refusal-' + label, clean_history=True)
    work = p / 'work'
    git(work, 'commit', '--allow-empty', '-qm', 'next')
    path, value = manifest(p, work, depth=1)
    if label == 'changed-ref':
        value['refs']['refs/remotes/origin/main']['oid'] = git(work, 'rev-parse', 'HEAD~1').stdout.decode().strip()
    elif label == 'wrong-object':
        value['objects'] = [{'commit': value['head'], 'path': 'tracked.txt', 'oid': '1' * 40}]
    elif label == 'wrong-head':
        value['head'] = '1' * 40
    elif label == 'unavailable':
        value['source'] = 'https://127.0.0.1:1/unavailable.git'
    elif label == 'secret-url':
        value['source'] = 'https://user:fixture-never-upload@example.invalid/repo'
    else:
        value['templates'] = ['.env']
    path.write_text(json.dumps(value))
    r = launch(p, env, options=('--history-input', str(path)))
    assert r.returncode == 2, (label, r.stderr)
    assert b'fixture-never-upload' not in r.stderr
    assert not (state / 'calls.jsonl').exists()
    assert result(p)['kind'] != 'unavailable'
print('ok - changed/unavailable sources, object identity and unsafe manifests fail without provisioning or fallback')

p, state, env = case('input-promisor', clean_history=True)
work = p / 'work'
complete = p / 'complete.git'
git(p, 'clone', '--quiet', '--bare', str(work), str(complete))
path, value = manifest(p, work, depth=1, source=complete)
git(complete, 'update-ref', 'refs/heads/input-base', value['head'])
blob = git(work, 'rev-parse', 'HEAD:deleted.txt').stdout.decode().strip()
loose = work / '.git/objects' / blob[:2] / blob[2:]
loose.rename(p / 'withheld-object')
git(work, 'config', 'core.repositoryformatversion', '1')
git(work, 'config', 'extensions.partialclone', 'origin')
git(work, 'config', 'remote.origin.promisor', 'true')
git(work, 'config', 'remote.origin.url', str(complete))
# A complete explicitly pinned source hydrates scratch, never the caller's Git.
r = launch(p, env, options=('--history-input', str(path)))
assert r.returncode == 0, r.stderr
assert not loose.exists()
# Reusing the incomplete checkout as the transport source must fail closed.
value['source'] = str(work)
path.write_text(json.dumps(value))
before = creates(state)
r = next_run(p, env, options=('--history-input', str(path)))
assert r.returncode == 2 and not loose.exists(), r.stderr
assert creates(state) == before
print('ok - promisor source objects come from explicit complete input without lazy hydration of the caller')

for name, contents in [
    ('blocked-decisions', '| State | Notes |\n|' + '-' * 680 + '|---|\n'
     '| blocked | blocked bearer decisions, pending review |\n'),
    ('shares', 'The bearer shares are transferable.\n'),
]:
    p, state, env = case('history-bearer-prose-' + name, clean_history=True)
    work = p / 'work'
    target = work / '.agents/skills/verify-app/features.md'
    target.parent.mkdir(parents=True)
    target.write_text(contents)
    git(work, 'add', '.')
    git(work, 'commit', '-qm', 'document transfer rules')
    git(work, 'update-ref', 'refs/remotes/origin/main', 'HEAD')
    r = launch(p, env, 'test -f .agents/skills/verify-app/features.md',
               ('--history-depth', '2'))
    assert r.returncode == 0, (name, r.stderr)
    assert '.agents/skills/verify-app/features.md' in json.loads((state / 'uploaded.json').read_text())
    empty(state)
print('ok - history accepts bearer prose and long Markdown table separators')

for name, selected, contents, symlink, accepted in [
    ('history-reimage-clean', '.claude/commands/reimage-dev.md', '# Reimage development\n', False, True),
    ('history-reimage-secret', '.claude/commands/reimage-dev.md', 'API_SECRET=historical-value-never-print', False, False),
    ('history-skills-link', '.claude/skills', '../.agents/skills', True, True),
    ('history-other-link', 'other-link', 'tracked.txt', True, True),
    ('history-claude-other-link', '.claude/other', '../tracked.txt', True, True),
    ('history-skills-escape', '.claude/skills', '../../outside', True, False),
    ('history-skills-absolute', '.claude/skills', '/outside', True, False),
    ('history-skills-secret', '.claude/skills', '../API_SECRET=historical-value-never-print', True, False),
    ('history-skills-file', '.claude/skills', 'ordinary file', False, False),
    ('history-local-settings-secret', '.claude/settings.local.json', 'API_SECRET=historical-value-never-print', False, False),
    ('history-claude-unlisted', '.claude/unlisted.md', 'ordinary file', False, False),
]:
    p, state, env = case(name, clean_history=True)
    work = p / 'work'
    target = work / selected
    target.parent.mkdir(parents=True, exist_ok=True)
    if symlink:
        target.symlink_to(contents)
    else:
        target.write_text(contents)
    git(work, 'add', '--force', '.')
    git(work, 'commit', '-qm', 'Claude history fixture')
    if not accepted:
        target.unlink()
        git(work, 'add', '--all')
        git(work, 'commit', '-qm', 'clean current tree')
    git(work, 'update-ref', 'refs/remotes/origin/main', 'HEAD')
    check = 'exit 0'
    if symlink and accepted:
        check = ('test -L ' if name == 'history-other-link' else 'test ! -L ') + shlex.quote(selected) + ' && test "$(git cat-file blob HEAD:' + \
                selected + ')" = ' + shlex.quote(contents) + ' && git fsck --no-reflogs'
    r = launch(p, env, check, ('--history-depth', '2'))
    assert b'historical-value-never-print' not in r.stdout + r.stderr
    if not accepted:
        assert r.returncode == 2, (name, r.stderr)
        assert not (state / 'calls.jsonl').exists()
        assert not (p / 'output/upload/source.tar.gz').exists()
        continue
    assert r.returncode == 0, (name, r.stdout, r.stderr)
    uploaded = json.loads((state / 'uploaded.json').read_text())
    assert (selected in uploaded) == (accepted and (not symlink or name == 'history-other-link')), (name, uploaded)
    assert result(p)['history'] == 'screened'
    empty(state)
print('ok - Claude history screens reimage content and permits screened in-repo symlink blobs')

for name, unsafe_path, unsafe_content in [
    ('history-excluded', '.env', 'historical-value-never-print'),
    ('history-credential', 'ordinary.txt', 'API_SECRET=historical-value-never-print'),
    ('history-role-credential', '.github/tools/jev/vendor/.claude/agents/security-compliance.md',
     'password=historical-value-never-print'),
    ('history-binary', 'binary.dat', '\x00historical-value-never-print'),
    ('history-bearer-header', 'ordinary.txt',
     'Authorization: Bearer historical-value-never-print'),
    ('history-bearer-jwt', 'ordinary.txt',
     'bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJmaXh0dXJlIn0.historical-value-never-print'),
    ('history-bearer-opaque', 'ordinary.txt', 'bearer aB09_~+/.historical-value-never-print=='),
    ('history-bearer-minimum', 'ordinary.txt', 'bEaReR\tAb09_~+/.-12=='),
    ('history-bearer-short', 'ordinary.txt', 'Bearer a9F2k7Q4m8X'),
    ('history-bearer-single', 'ordinary.txt', 'Bearer x'),
    ('history-bearer-prose-prefix', 'ordinary.txt', 'Bearer decisions-private'),
    ('history-private-key', 'ordinary.txt', '-----BEGIN RSA PRIVATE KEY-----'),
    ('history-url', 'ordinary.txt', 'https://user:historical-value-never-print@example.invalid'),
    ('history-openai', 'ordinary.txt', 'sk-historical-value-never-print'),
    ('history-github', 'ordinary.txt', 'ghp_0123456789abcdefghij'),
    ('history-github-pat', 'ordinary.txt', 'github_pat_0123456789abcdefghij'),
    ('history-aws', 'ordinary.txt', 'AKIA0123456789ABCDEF'),
]:
    p, state, env = case(name, clean_history=True)
    work = p / 'work'
    target = work / unsafe_path
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(unsafe_content)
    git(work, 'add', '--force', '.')
    git(work, 'commit', '-qm', 'unsafe older blob')
    oid = git(work, 'rev-parse', 'HEAD:' + unsafe_path).stdout.decode().strip()
    target.unlink()
    git(work, 'add', '--all')
    git(work, 'commit', '-qm', 'clean current tree')
    git(work, 'update-ref', 'refs/remotes/origin/main', 'HEAD')
    head = git(work, 'rev-parse', 'HEAD').stdout.decode().strip()
    older = git(work, 'rev-parse', 'HEAD~1').stdout.decode().strip()
    r = launch(p, env, options=('--history-depth', '2'))
    assert r.returncode == 2, (name, r.stdout, r.stderr, result(p))
    assert b'history closure incomplete' in r.stderr, (name, r.stderr)
    assert b'never-print' not in r.stdout + r.stderr, name
    assert not (state / 'calls.jsonl').exists()
    assert not (p / 'output/upload/source.tar.gz').exists()
    evidence = json.loads((p / 'output/upload/history-exclusions.json').read_text())
    assert any(item['oid'] == oid and item['path'] == unsafe_path and item['commit'] == older
               for item in evidence['objects']), evidence
    assert all(set(item) == {'oid', 'path', 'commit', 'rule'} for item in evidence['objects'])
    assert 'never-print' not in json.dumps(evidence)
print('ok - excluded, credential-bearing and binary historical objects refuse locally with content-free evidence')

for history in (False, True):
    for edited in (False, True):
        p, state, env = case('template-working-tree-' + str(history) + '-' + str(edited),
                             clean_history=history)
        work = p / 'work'
        unsafe = 'UNKNOWN_SECRET=never-print-rejected\n'
        (work / '.env.example').write_text('API_TOKEN=\n' if edited else unsafe)
        git(work, 'add', '-f', '.env.example')
        git(work, 'commit', '-qm', 'template')
        head = git(work, 'rev-parse', 'HEAD').stdout.decode().strip()
        git(work, 'update-ref', 'refs/remotes/origin/main', head)
        (work / '.env.example').write_text(unsafe)
        oid = subprocess.run(['git', 'hash-object', '--stdin'], input=unsafe.encode(),
                             capture_output=True, check=True).stdout.decode().strip()
        r = launch(p, env, options=('--history-depth', '1') if history else ())
        if history:
            assert r.returncode == 2, (edited, r.stderr)
            assert b'history input template refused: .env.example' in r.stderr, r.stderr
            assert not (state / 'calls.jsonl').exists()
        else:
            assert r.returncode == 0, (edited, r.stderr)
            assert b'excluded screened template that failed review: .env.example' in r.stderr, r.stderr
            assert b'history' not in r.stderr, r.stderr
            assert '.env.example' not in json.loads((state / 'uploaded.json').read_text())
            empty(state)
        assert b'never-print-rejected' not in r.stdout + r.stderr
        evidence = json.loads((p / 'output/upload/history-exclusions.json').read_text())
        assert evidence['objects'] == [{'oid': oid, 'path': '.env.example', 'rule': 'template-content',
                                        'commit': '' if edited else head}], evidence
        assert 'never-print-rejected' not in json.dumps(evidence)
print('ok - a failing template is excluded in synthetic runs, refuses selected history, and names its commit only when it holds the bytes')

p, state, env = case('history-current-blob', clean_history=True)
work = p / 'work'
(work / 'current.txt').write_text('API_SECRET=current-tree-value\n')
git(work, 'add', '--all')
git(work, 'commit', '-qm', 'credential-looking current blob')
git(work, 'update-ref', 'refs/remotes/origin/main', 'HEAD')
r = launch(p, env, 'grep -q current-tree-value current.txt && git cat-file -p HEAD:current.txt >/dev/null',
           ('--history-depth', '2'))
assert r.returncode == 0, (r.stdout, r.stderr, result(p))
assert b'history withheld' not in r.stderr, r.stderr
empty(state)
print('ok - a blob a tip still carries travels under history exactly as it travels without it')

for name, path, content in (
    ('history-current-npmrc', '.npmrc', '//registry.npmjs.org/:_authToken=never-print-npm\n'),
    ('history-current-settings', '.claude/settings.local.json',
     '{"apiKey": "sk-never-print-current-key"}\n'),
):
    p, state, env = case(name, clean_history=True)
    work = p / 'work'
    (work / path).parent.mkdir(parents=True, exist_ok=True)
    (work / path).write_text(content)
    git(work, 'add', '--force', '--all')
    git(work, 'commit', '-qm', 'credential-looking screened exception in HEAD')
    git(work, 'update-ref', 'refs/remotes/origin/main', 'HEAD')
    oid = git(work, 'rev-parse', 'HEAD:' + path).stdout.decode().strip()
    r = launch(p, env, options=('--history-depth', '2'))
    assert r.returncode == 2, (name, r.stdout, r.stderr, result(p))
    assert b'history closure incomplete' in r.stderr, (name, r.stderr)
    assert b'never-print' not in r.stdout + r.stderr, name
    assert b'never-print' not in (p / 'output/result.json').read_bytes(), name
    assert not (state / 'calls.jsonl').exists()
print('ok - a screened exception HEAD carries refuses locally from history when its content fails the screen')

for name, path, change in (
    ('history-head-edited', 'ordinary.txt', 'edit'),
    ('history-head-deleted', 'ordinary.txt', 'delete'),
    ('history-head-excluded', 'secrets/app.txt', None),
):
    p, state, env = case(name, clean_history=True)
    work = p / 'work'
    (work / path).parent.mkdir(parents=True, exist_ok=True)
    (work / path).write_text('API_SECRET=never-print-head-copy\n')
    git(work, 'add', '--force', '--all')
    git(work, 'commit', '-qm', 'credential-looking blob in HEAD')
    git(work, 'update-ref', 'refs/remotes/origin/main', 'HEAD')
    oid = git(work, 'rev-parse', 'HEAD:' + path).stdout.decode().strip()
    if change == 'edit':
        (work / path).write_text('cleaned in the working tree\n')
    elif change == 'delete':
        (work / path).unlink()
    r = launch(p, env, options=('--history-depth', '2'))
    assert r.returncode == 2, (name, r.stdout, r.stderr, result(p))
    assert b'history closure incomplete' in r.stderr, (name, r.stderr)
    assert b'never-print' not in r.stdout + r.stderr, name
    assert b'never-print' not in (p / 'output/result.json').read_bytes(), name
    assert not (state / 'calls.jsonl').exists()
print('ok - a HEAD blob the working tree edits, deletes or excludes is screened and refused locally')

p, state, env = case('history-base-only-blob', clean_history=True)
work = p / 'work'
start = git(work, 'rev-parse', 'HEAD').stdout.decode().strip()
(work / 'ordinary.txt').write_text('API_SECRET=never-print-base-only\n')
git(work, 'add', '--all')
git(work, 'commit', '-qm', 'credential only origin/main carries')
oid = git(work, 'rev-parse', 'HEAD:ordinary.txt').stdout.decode().strip()
git(work, 'update-ref', 'refs/remotes/origin/main', 'HEAD')
git(work, 'reset', '-q', '--hard', start)
(work / 'other.txt').write_text('head side\n')
git(work, 'add', '--all')
git(work, 'commit', '-qm', 'head side')
r = launch(p, env, options=('--history-depth', '2'))
assert r.returncode == 2, (r.stdout, r.stderr, result(p))
assert b'history closure incomplete' in r.stderr, r.stderr
assert b'never-print' not in r.stdout + r.stderr
assert not (state / 'calls.jsonl').exists()
print('ok - a credential-looking blob only origin/main carries refuses locally')

for root_ref in ('HEAD', 'refs/remotes/origin/main'):
    for ancestor in (False, True):
        for field in ('message', 'author', 'committer', 'extra-header'):
            for credential in (b'API_SECRET=historical-commit-never-print', b'Bearer a9F2k7Q4m8X',
                               b'ghp_historicalcommitneverprint0123'):
                name = 'history-commit-' + root_ref.replace('/', '-') + '-' + str(ancestor) + '-' + field + '-' + str(len(credential))
                p, state, env = case(name, clean_history=True)
                work = p / 'work'
                git(work, 'update-ref', 'refs/remotes/origin/main', 'HEAD')
                raw = git(work, 'cat-file', 'commit', 'HEAD').stdout
                if field == 'message':
                    raw = raw.split(b'\n\n', 1)[0] + b'\n\n' + credential + b'\n'
                elif field == 'extra-header':
                    raw = raw.replace(b'\n\n', b'\nx-fixture ' + credential + b'\n\n', 1)
                else:
                    raw = raw.replace(field.encode() + b' Fixture ', field.encode() + b' ' + credential + b' ', 1)
                unsafe = subprocess.run(['git', '-C', str(work), 'hash-object', '-t', 'commit', '-w', '--stdin'],
                                        input=raw, capture_output=True, check=True).stdout.decode().strip()
                tip = unsafe
                if ancestor:
                    tree = git(work, 'rev-parse', 'HEAD^{tree}').stdout.decode().strip()
                    tip = git(work, 'commit-tree', tree, '-p', unsafe, '-m', 'clean descendant').stdout.decode().strip()
                git(work, 'update-ref', root_ref, tip)
                r = launch(p, env, options=('--history-depth', '2'))
                assert r.returncode == 2, (name, r.stderr)
                assert credential not in r.stdout + r.stderr + (p / 'output/result.json').read_bytes()
                assert not (state / 'calls.jsonl').exists()
                assert not (p / 'output/upload/source.tar.gz').exists()
                evidence = json.loads((p / 'output/upload/history-exclusions.json').read_text())
                assert any(item['oid'] == unsafe and item['commit'] == unsafe and
                           item['rule'] == 'commit-content' for item in evidence['objects'])
                assert credential.decode() not in json.dumps(evidence)
print('ok - both history roots refuse tip and ancestor commit messages and headers before provider calls without content')

p, state, env = case('history-commit-prose', clean_history=True)
work = p / 'work'
git(work, 'commit', '-q', '--allow-empty', '-m',
    "secrets:scan read the literal URL 'https://user:secret@example.com/path' as real, and "
    'Bearer decisions stay prose')
git(work, 'update-ref', 'refs/remotes/origin/main', 'HEAD')
assert launch(p, env, options=('--history-depth', '2')).returncode == 0
empty(state)
print('ok - a commit message that writes about credentials is prose, not a credential')

p, state, env = case('history-missing-base', clean_history=True)
r = launch(p, env, options=('--history-depth', '2'))
assert r.returncode == 2 and b'origin/main' in r.stderr
assert not (state / 'calls.jsonl').exists()
for depth in ('0', '-1', '1001', 'not-a-number'):
    p, state, env = case('history-depth-' + depth, clean_history=True)
    assert launch(p, env, options=('--history-depth', depth)).returncode == 2
    assert not (state / 'calls.jsonl').exists()
print('ok - history depth and required base fail closed')

p, state, other, env, key1, key2, config = multi('multi-concurrent')
workers = [launch(p, env, 'sleep 8', ('--output', str(p / ('output-' + str(i)))), wait=False)
           for i in range(8)]
try:
    for _ in range(240):
        stream_count = sum((q / 'calls.jsonl').read_text().count('--stream')
                           if (q / 'calls.jsonl').exists() else 0 for q in (state, other))
        if stream_count == 8:
            break
        time.sleep(.05)
    else:
        raise AssertionError('eight jobs never started')
    assert launch(p, env).returncode == 75
    assert calls(state).count('new') == 2 and calls(other).count('new') == 6
finally:
    for worker in workers:
        out, err = worker.communicate(timeout=20)
        assert worker.returncode == 0, err
empty(state)
empty(other)
print('ok - concurrent admission fills 2+6 account slots without oversubscription')

if sys.platform.startswith('linux'):
    for failure in ('prepare_failed', 'push_failed_once'):
        for fallback in ('upstash', 'local', 'disabled', 'no-key'):
            p, state, env = upstash_case('reuse-' + failure + '-' + fallback, {'remaining': 20})
            env = managed(p, env)
            assert launch(p, env).returncode == 0
            (state / 'fixture.json').write_text(json.dumps({failure: True, 'remaining': 0}))
            if fallback == 'no-key':
                (Path(env['HOME']) / '.config/upstash/box-api-key').unlink()
                r = next_run(p, env)
                assert r.returncode == 75 and result(p)['kind'] == 'unavailable', (r.stderr, result(p))
                assert result(p)['cleanup'] == 'deleted'
            elif fallback == 'upstash':
                r = next_run(p, env, 'echo replacement')
                assert r.returncode == 0 and r.stdout == b'replacement\n', r.stderr
                assert result(p)['provider'] == 'upstash' and result(p)['cleanup'] == 'deleted'
                assert [call['operation'] for call in upstash_calls(state)].count('create') == 1
            else:
                (state / 'upstash.json').write_text(json.dumps({'create_rejected': 429}))
                env.update(LOCAL_ONLY='yes', FM_BUILD_LOCK_FILE=str(p / 'heavy.lock'),
                           FM_BOAT_TEST_UNAVAILABLE_WAIT_SECS='0',
                           FM_BOAT_TEST_LOCAL_FALLBACK='1' if fallback == 'local' else '0')
                r = subprocess.run(['bash', str(repo / 'bin/fm-boat-test-wrapper.sh'),
                    'if [ "${LOCAL_ONLY:-}" = yes ]; then touch local-ran; exit 23; fi; echo remote'],
                    cwd=p / 'work', env=env, capture_output=True, timeout=30)
                assert r.returncode == (23 if fallback == 'local' else 75), (r.returncode, r.stderr)
                assert (p / 'work/local-ran').exists() == (fallback == 'local')
                assert [call['operation'] for call in upstash_calls(state)].count('create') == 1
            assert creates(state) == 1
            empty(state)
    print('ok - reset and upload failures preserve Boat, Upstash and permitted local admission order')

p, state, env = upstash_case('observed-bundle', upstash_settings={'max_upload_bytes': 8 * 1024 * 1024})
payload = os.urandom(69_209_507)
(p / 'work/payload').write_bytes(payload)
digest = hashlib.sha256(payload).hexdigest()
del payload
r = launch(p, env, 'sha256sum payload > proof; echo working; cat tracked.txt',
           ('--input', 'payload', '--artifact', 'proof'))
assert r.returncode == 0, (r.stderr, result(p))
assert result(p)['kind'] == 'completed' and result(p)['cleanup'] == 'deleted'
assert 69_209_507 <= result(p)['upload_bytes'] < 70_000_000
assert (p / 'output/artifacts/proof').read_text().split()[0] == digest
assert b'working edit' in r.stdout
assert [x['operation'] for x in upstash_calls(state)].count('create') == 1
assert not list((p / 'output/upload').glob('upstash-parts-*'))
print('ok - observed 69.2 MB screened archive transfers intact under a smaller per-file ceiling')

p, state, env = upstash_case('boat-first', {'remaining': 20})
assert launch(p, env).returncode == 0
assert not upstash_calls(state)
assert result(p)['provider'] == 'boat'
print('ok - a successful Boat allocation never touches Upstash')

for window in ('hour', 'day'):
    p, state, env = upstash_case(window + '-all-accounts', {window + '_remaining': 0})
    other = state / 'account-2'
    other.mkdir()
    (other / 'fixture.json').write_text(json.dumps({window + '_remaining': 0}))
    key1 = Path(env['HOME']) / '.config/boat/api-key'
    key2 = Path(env['HOME']) / 'second-account'
    key2.write_text('boat_fixture_second')
    config = p / 'home/config/boat-keys'
    config.parent.mkdir()
    config.write_text(str(key1) + '\n' + str(key2) + '\n')
    r = launch(p, env)
    assert r.returncode == 0 and result(p)['provider'] == 'upstash', r.stderr
    assert calls(state) == ['limits', 'list'] and calls(other) == ['limits', 'list']
    assert [x['operation'] for x in upstash_calls(state)].count('create') == 1
print('ok - hour/day exhaustion tries every eligible Boat account before Upstash')

p, state, env = upstash_case('instance-sdk')
interpreter = state / 'upstash-sdk-0.4.0/bin/python3'
interpreter.parent.mkdir(parents=True)
interpreter.write_text('#!/bin/sh\nprintf selected > ' + shlex.quote(str(p / 'sdk-used')) +
                       '\nexec ' + shlex.quote(sys.executable) + ' "$@"\n')
interpreter.chmod(0o755)
assert launch(p, env).returncode == 0
assert (p / 'sdk-used').read_text() == 'selected'
print('ok - unchanged entry point automatically uses the reproducible instance-local SDK interpreter')

p, state, env = upstash_case('success')
r = launch(p, env, 'test -z "$DEV_SECRET$BOAT_API_KEY$UPSTASH_BOX_API_KEY$NODE_OPTIONS"; '
           'cat tracked.txt input.txt; mkdir report; echo proof > report/file',
           ('--input', 'input.txt', '--artifact', 'report'))
assert r.returncode == 0, r.stderr
assert b'working edit\nextra\n' in r.stdout
assert (p / 'output/artifacts/report/file').read_text() == 'proof\n'
assert result(p)['provider'] == 'upstash' and result(p)['actual_size'] == 'small'
assert result(p)['resources'] == {'cpu': 2, 'memory_gib': 4, 'disk_gib': 10}
assert result(p)['kind'] == 'completed' and result(p)['cleanup'] == 'deleted'
assert [x['operation'] for x in upstash_calls(state)].count('create') == 1
assert json.loads((state / 'upstash-vms.json').read_text()) == []
assert not (state / 'calls.jsonl').read_text().count('"new"')
assert b'upstash_fixture_secret' not in r.stdout + r.stderr
for path in (p / 'output').rglob('*'):
    if path.is_file():
        assert b'upstash_fixture_secret' not in path.read_bytes(), path
budget = next(state.glob('upstash-monthly-*.json'))
assert json.loads(budget.read_text())['reserved_cpu_seconds'] == 2 * (1800 + 900 + 180)
print('ok - Boat quota falls back to one free small box with screened source, artifacts and cleanup')

for name, settings, expected in [
    ('env', {'account_env': True}, 69),
    ('readonly-failure', {'list_error': True}, 69),
    ('create-cap', {'create_rejected': 429}, 75),
    ('create-budget', {'create_rejected': 402}, 75),
    ('create-unauthenticated', {'create_rejected': 401}, 69),
    ('create-auth', {'create_rejected': 403}, 69),
]:
    p, state, env = upstash_case(name, upstash_settings=settings)
    r = launch(p, env)
    assert r.returncode == expected, (name, r.stderr)
    assert result(p)['kind'] == 'unavailable', result(p)
    assert b'upstash_fixture_secret' not in r.stdout + r.stderr
    assert not any(x['operation'] == 'exec' for x in upstash_calls(state))
print('ok - account environment, read-only failure and explicit create rejection remain unavailable')

for status, expected in ((401, 69), (403, 69), (402, 75), (429, 75)):
    p, state, env = upstash_case('reservation-refund-' + str(status))
    assert launch(p, env).returncode == 0
    budget = next(state.glob('upstash-monthly-*.json'))
    prior = json.loads(budget.read_text())
    assert prior['reserved_cpu_seconds'] == 5760
    (state / 'upstash.json').write_text(json.dumps({'create_rejected': status}))
    for attempt in range(3):
        (p / 'output').rename(p / ('output-' + str(attempt)))
        r = launch(p, env)
        assert r.returncode == expected and result(p)['kind'] == 'unavailable', r.stderr
        assert json.loads(budget.read_text()) == prior
        records = [json.loads(path.read_text()) for path in (state / 'jobs').glob('*.json')]
        rejected = [job for job in records if not job['create_started']]
        assert len(rejected) == attempt + 1
        assert all(job['reserved_cpu_seconds'] == 0 and job['cleanup'] == 'deleted'
                   for job in rejected)
    (p / 'output').rename(p / 'output-rejected')
    (state / 'upstash.json').write_text('{}')
    assert launch(p, env).returncode == 0
    assert json.loads(budget.read_text())['reserved_cpu_seconds'] == 11520
    assert [x['operation'] for x in upstash_calls(state)].count('create') == 5
print('ok - confirmed create rejections refund only their reservation and allow later admission')

STANDIN = 'dp.st.standin_FAKE0123456789'

SECRET_NAME_LIST = ('NEXT_PUBLIC_SUPABASE_URL_CORE', 'NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY_CORE',
                    'SUPABASE_SECRET_KEY_CORE', 'CORE_CONNECT_INTERNAL_SECRET',
                    'CORE_CONNECT_PROTECTION_BYPASS', 'DOPPLER_PROJECT', 'DOPPLER_CONFIG',
                    'DOPPLER_ENVIRONMENT')

def doppler_bin(p, project='core', config='boat_proofs', kind='service_token', fail=False, hang=False,
                names=SECRET_NAME_LIST):
    bindir = p / 'fake-doppler'
    bindir.mkdir(exist_ok=True)
    log = shlex.quote(str(p / 'doppler-log'))
    seen = shlex.quote(str(p / 'doppler-seen'))
    script = bindir / 'doppler'
    script.write_text(
        '#!/bin/sh\n'
        'printf %s "$0" >> ' + log + '\n'
        'for a in "$@"; do printf " %s" "$a" >> ' + log + '; done\n'
        'printf "\\nHOME=%s\\nPROJECT=%s\\nCONFIG=%s\\n" "$HOME" "${DOPPLER_PROJECT-unset}" "${DOPPLER_CONFIG-unset}" >> ' + log + '\n'
        'python3 -c \'import hashlib,os,sys; sys.stdout.write(hashlib.sha1(os.environ["DOPPLER_TOKEN"].encode()).hexdigest()+"\\n")\' >> ' + seen + '\n'
        'test -n "$DOPPLER_TOKEN" || exit 1\n'
        'test -z "$DOPPLER_PROJECT" || exit 1\n'
        + ('sleep 30\n' if hang else '')
        + ('exit 1\n' if fail else '')
        + 'case " $* " in\n'
        + '  *" secrets get "*) printf "%s\\n%s\\n" ' + shlex.quote(project) + ' ' + shlex.quote(config) + ' ;;\n'
        + '  *" me --json "*) printf \'{"type":"%s"}\\n\' ' + shlex.quote(kind) + ' ;;\n'
        + '  *" secrets download "*"--no-file "*) printf %s ' + shlex.quote(json.dumps({name: '' for name in names})) + ' ;;\n'
        + '  *) exit 1 ;;\n'
        + 'esac\n')
    script.chmod(0o755)
    return bindir

def secret_file(p, value=STANDIN, mode=0o600, name='token'):
    path = p / name
    path.write_text(value + '\n')
    path.chmod(mode)
    return path

def secret_env(p, env, doppler_seconds='2', **doppler_kwargs):
    seen = p / 'doppler-seen'
    seen.write_text('')
    log = p / 'doppler-log'
    log.write_text('')
    tmp = p / 'tmp'
    tmp.mkdir(exist_ok=True)
    return dict(env, PATH=str(doppler_bin(p, **doppler_kwargs)) + os.pathsep + env['PATH'],
                DOPPLER_PROJECT='must-not-leak',
                FM_BOAT_TEST_DOPPLER_SECONDS=doppler_seconds, TMPDIR=str(tmp))

def secret_launch(p, env, command='exit 0', options=(), **doppler_kwargs):
    token = secret_file(p)
    return launch(p, secret_env(p, env, **doppler_kwargs), command,
                  ('--secret-file', str(token), *options)), token

def recorded(state):
    text = (state / 'calls.jsonl').read_text() if (state / 'calls.jsonl').exists() else ''
    text += (state / 'exec-calls.jsonl').read_text() if (state / 'exec-calls.jsonl').exists() else ''
    return text

def no_secret_leftover(p):
    assert not list((p / 'tmp').glob('fmb-secret.*'))

def absent(value, *blobs):
    needle = value.encode()
    for blob in blobs:
        assert needle not in (blob if isinstance(blob, bytes) else blob.encode()), blob

p, state, env = case('secret-mode')
token = secret_file(p, mode=0o644)
r = launch(p, env, options=('--secret-file', str(token)))
assert r.returncode == 2 and b'mode 0600' in r.stderr, r.stderr
assert not (state / 'calls.jsonl').exists()
print('ok - secret file: mode 0644 is refused before any Boat call')

p, state, env = case('secret-symlink')
target = secret_file(p, name='real-token')
link = p / 'linked-token'
link.symlink_to(target)
r = launch(p, env, options=('--secret-file', str(link)))
assert r.returncode == 2 and b'symlink' in r.stderr, r.stderr
assert not (state / 'calls.jsonl').exists()
print('ok - secret file: a symlink is refused before any Boat call')

p, state, env = case('secret-inside-worktree')
token = secret_file(p / 'work')
r = launch(p, env, options=('--secret-file', str(token)))
assert r.returncode == 2 and b'outside the source tree' in r.stderr, r.stderr
assert not (state / 'calls.jsonl').exists()
assert STANDIN.encode() not in (state / 'uploaded.json').read_bytes() if (state / 'uploaded.json').exists() else True
print('ok - secret file: a file inside the worktree is refused before any Boat call')

p, state, env = case('secret-bad-token')
token = secret_file(p, value='not-a-token')
r = launch(p, secret_env(p, env), options=('--secret-file', str(token)))
assert r.returncode == 2 and b'one Doppler service token' in r.stderr, r.stderr
assert not (state / 'calls.jsonl').exists() and (p / 'doppler-seen').read_text() == ''
print('ok - secret file: a bad token format is refused before doppler or Boat')

for name, project, config, kind in (
        ('other-project', 'other', 'boat_proofs', 'service_token'),
        ('core-dev-max', 'core', 'dev_max', 'service_token'),
        ('core-dev', 'core', 'dev', 'service_token'),
        ('core-prd', 'core', 'prd', 'service_token'),
        ('not-service', 'core', 'boat_proofs', 'personal')):
    p, state, env = case('secret-scope-' + name)
    r, token = secret_launch(p, env, project=project, config=config, kind=kind)
    assert r.returncode == 2, (name, r.stderr)
    assert not (state / 'calls.jsonl').exists(), name
    digest = hashlib.sha1(STANDIN.encode()).hexdigest()
    seen = [digest] if name != 'not-service' else [digest, digest]
    assert (p / 'doppler-seen').read_text().split() == seen, name
print('ok - secret file: doppler reporting another project, config or token type is refused')

for name, kwargs, message in (
        ('fails', dict(fail=True), b'doppler scope check failed'),
        ('hangs', dict(hang=True), b'timed out')):
    p, state, env = case('secret-doppler-' + name)
    r, token = secret_launch(p, env, **kwargs)
    assert r.returncode == 70 and message in r.stderr, (name, r.stderr)
    assert not (state / 'calls.jsonl').exists(), name
    assert STANDIN.encode() not in r.stdout + r.stderr
print('ok - secret file: a doppler failure or timeout is refused before any Boat call')

p, state, env = case('secret-reuse-only')
r, token = secret_launch(p, env, options=('--reuse-only',))
assert r.returncode == 2 and b'cannot reuse' in r.stderr, r.stderr
assert not (state / 'calls.jsonl').exists()
print('ok - secret file: --secret-file with --reuse-only is refused')

p, state, env = case('secret-not-tmpfs', {'shm_fstype': 'ext4'})
r, token = secret_launch(p, env)
assert r.returncode != 0 and b'not a tmpfs' in r.stderr, r.stderr
evidence = result(p)
assert evidence['cleanup'] == 'deleted', evidence
empty(state)
assert any(json.loads(line)[0] == 'delete' for line in (state / 'calls.jsonl').read_text().splitlines())
assert STANDIN.encode() not in r.stdout + r.stderr
print('ok - secret file: a machine whose /dev/shm is not tmpfs is deleted and the run fails')

p, state, env = case('secret-success')
expected = hashlib.sha256(STANDIN.encode()).hexdigest()
r, token = secret_launch(p, env, 'test "$FM_SECRET_FILE" = /dev/shm/fm-secret/token && '
                            'python3 -c \'import hashlib,os; print(hashlib.sha256(open(os.environ["FM_SECRET_FILE"],"rb").read()).hexdigest())\'')
assert r.returncode == 0 and r.stdout.decode().strip() == expected, (r.stdout, r.stderr)
evidence = result(p)
assert evidence['secret_file'] is True and evidence['secret_scope'] == 'core/boat_proofs', evidence
assert evidence['secret_path'] == str(token) and evidence['cleanup'] == 'deleted'
placed = json.loads((state / 'secret-received.json').read_text())
assert placed['to'] == '/dev/shm/fm-secret' and placed['files'] == ['token']
assert placed['contents']['token'] == STANDIN
vm = evidence['vm_id']
assert not (state / vm / 'dev/shm/fm-secret').exists()
execs = [json.loads(line) for line in (state / 'exec-calls.jsonl').read_text().splitlines()]
joined = '\n'.join(json.dumps(call) for call in execs)
assert 'FM_SECRET_FILE=/dev/shm/fm-secret/token' in joined
assert any('rm -rf /dev/shm/fm-secret' in json.dumps(call) for call in execs)
assert any(json.loads(line)[0] == 'delete' for line in (state / 'calls.jsonl').read_text().splitlines())
pushed = (state / 'pushed.tar.gz').read_bytes()
output_bytes = b''.join(path.read_bytes() for path in (p / 'output').rglob('*') if path.is_file())
absent(STANDIN, recorded(state), (p / 'doppler-log').read_text(), pushed, output_bytes,
       json.dumps(evidence), r.stdout + r.stderr)
no_secret_leftover(p)
empty(state)
print('ok - secret file: the value reaches only the machine file, and the machine is deleted')

p, state, env = case('secret-printed')
r, token = secret_launch(p, env, 'cat "$FM_SECRET_FILE"')
assert r.returncode == 0 and r.stdout == b'[REDACTED]', (r.stdout, r.stderr)
assert b'contained the secret and was scrubbed' in r.stderr
assert STANDIN.encode() not in (p / 'output/command.log').read_bytes()
assert STANDIN.encode() not in (p / 'output/result.json').read_bytes()
print('ok - secret file: a job that prints the value shows [REDACTED]')

p, state, env = case('secret-command-fails')
r, token = secret_launch(p, env, 'echo leaked; exit 1')
assert r.returncode == 1 and result(p)['cleanup'] == 'deleted', r.stderr
assert any('rm -rf /dev/shm/fm-secret' in line for line in (state / 'exec-calls.jsonl').read_text().splitlines())
assert any(json.loads(line)[0] == 'delete' for line in (state / 'calls.jsonl').read_text().splitlines())
empty(state)
print('ok - secret file: a failing command still removes the file and deletes the machine')

p, state, env = case('secret-timeout')
r, token = secret_launch(p, env, 'sleep 30', ('--timeout', '1'))
assert r.returncode == 124 and result(p)['kind'] == 'completed', r.stderr
assert result(p)['cleanup'] == 'deleted'
assert any(json.loads(line)[0] == 'delete' for line in (state / 'calls.jsonl').read_text().splitlines())
assert any('rm -rf /dev/shm/fm-secret' in line for line in (state / 'exec-calls.jsonl').read_text().splitlines())
empty(state)
print('ok - secret file: a timed-out command still removes the file and deletes the machine')

p, state, env = case('secret-sigterm')
token = secret_file(p)
child = launch(p, secret_env(p, env), 'sleep 30', ('--secret-file', str(token)), wait=False)
deadline = time.monotonic() + 20
while time.monotonic() < deadline:
    if (state / 'exec-calls.jsonl').exists() and 'sleep 30' in (state / 'exec-calls.jsonl').read_text():
        break
    time.sleep(0.05)
else:
    raise AssertionError(child.communicate())
child.send_signal(signal.SIGTERM)
child.communicate(timeout=30)
assert child.returncode != 0
assert any(json.loads(line)[0] == 'delete' for line in (state / 'calls.jsonl').read_text().splitlines())
no_secret_leftover(p)
print('ok - secret file: SIGTERM mid-job deletes the machine and leaves no local temp dir')

p, state, other, env, key1, key2, config = multi('secret-second-account', {'remaining': 0})
r, token = secret_launch(p, env, 'echo "$FM_SECRET_FILE"; cat "$FM_SECRET_FILE" >&2')
assert r.returncode == 0, r.stderr
assert calls(state).count('new') == 0 and calls(other).count('new') == 1, (calls(state), calls(other))
assert b'[REDACTED]' in r.stderr and STANDIN.encode() not in r.stdout + r.stderr
assert STANDIN.encode() not in b''.join(path.read_bytes() for path in (p / 'output').rglob('*') if path.is_file())
print('ok - secret file: a second account still scrubs the value from stderr and logs')

p, state, env = case('secret-no-fallback')
key = Path(env['HOME']) / '.config/upstash/box-api-key'
key.parent.mkdir(parents=True)
key.write_text('upstash_fixture_secret')
key.chmod(0o600)
(state / 'fixture.json').write_text(json.dumps({'remaining': 0}))
r, token = secret_launch(p, env)
assert r.returncode == 70 and b'cannot fall back' in r.stderr, r.stderr
recorded_result = result(p)
assert recorded_result['kind'] == 'refused', recorded_result
assert recorded_result['provider'] == 'boat' and 'boat_unavailable' not in recorded_result, recorded_result
assert not any(key == 'upstash' or value == 'upstash' for key, value in recorded_result.items())
assert 'upstash' not in json.dumps(recorded_result)
print('ok - secret file: Boat refusal does not fall back to Upstash')

p, state, env = case('secret-wrong-mode', {'secret_modes': '775 root\n600 user regular file'})
r, token = secret_launch(p, env)
assert r.returncode != 0 and b'wrong mode, owner or filesystem' in r.stderr, r.stderr
assert result(p)['cleanup'] == 'deleted'
empty(state)
print('ok - secret file: a remote file with the wrong mode is refused and the machine deleted')

p, state, env = case('secret-sigterm-push', {'secret_push_seconds': 20})
token = secret_file(p)
child = launch(p, secret_env(p, env), 'exit 0', ('--secret-file', str(token)), wait=False)
deadline = time.monotonic() + 20
while time.monotonic() < deadline:
    if (state / 'calls.jsonl').exists() and '"push"' in (state / 'calls.jsonl').read_text():
        break
    time.sleep(0.05)
else:
    raise AssertionError(child.communicate())
child.send_signal(signal.SIGTERM)
child.communicate(timeout=30)
assert child.returncode != 0
assert any(json.loads(line)[0] == 'delete' for line in (state / 'calls.jsonl').read_text().splitlines())
no_secret_leftover(p)
print('ok - secret file: SIGTERM during the push deletes the machine and the local temp dir')

p, state, env = case('secret-sigterm-doppler')
token = secret_file(p)
child = launch(p, secret_env(p, env, hang=True, doppler_seconds='30'), 'exit 0',
               ('--secret-file', str(token)), wait=False)
deadline = time.monotonic() + 20
while time.monotonic() < deadline:
    if (p / 'doppler-seen').stat().st_size:
        break
    time.sleep(0.05)
else:
    raise AssertionError(child.communicate())
child.send_signal(signal.SIGTERM)
child.communicate(timeout=30)
assert child.returncode != 0 and not (state / 'calls.jsonl').exists()
no_secret_leftover(p)
print('ok - secret file: SIGTERM during the doppler check creates no machine and leaves no temp dir')

p, state, env = case('secret-doppler-env')
r, token = secret_launch(p, env)
assert r.returncode == 0, r.stderr
logged = (p / 'doppler-log').read_text().splitlines()
homes = [line.removeprefix('HOME=') for line in logged if line.startswith('HOME=')]
assert homes and all(home != env['HOME'] and not os.path.isdir(home) for home in homes), logged
assert any(line == 'PROJECT=unset' for line in logged) and any(line == 'CONFIG=unset' for line in logged)
assert 'PROJECT=must-not-leak' not in logged and not any(line.startswith('CONFIG=dev') for line in logged)
print('ok - secret file: doppler runs with an isolated HOME and no inherited DOPPLER_PROJECT')

p, state, env = case('secret-in-command')
r, token = secret_launch(p, env, 'echo ' + STANDIN)
assert r.returncode == 2 and b'appears in the command' in r.stderr, r.stderr
assert 'new' not in calls(state)
print('ok - secret file: the value in the command is refused before any Boat call')

for name, option in (('secret-history-depth', ('--history-depth', '1')),
                      ('secret-history-input', ('--history-input', 'missing.json'))):
    p, state, env = case(name)
    r, token = secret_launch(p, env, options=option)
    assert r.returncode == 2 and b'cannot upload git history' in r.stderr, (name, r.stderr)
    assert 'new' not in calls(state)
print('ok - secret file: --secret-file with history is refused before any Boat call')

p, state, env = case('secret-sweep')
env.pop('FM_BOAT_TEST_KEEP_ARCHIVE', None)
token = secret_file(p)
child = launch(p, secret_env(p, env), 'sleep 30', ('--secret-file', str(token)), wait=False)
deadline = time.monotonic() + 20
while time.monotonic() < deadline:
    if (state / 'exec-calls.jsonl').exists() and 'sleep 30' in (state / 'exec-calls.jsonl').read_text():
        break
    time.sleep(0.05)
else:
    raise AssertionError(child.communicate())
[index] = claims(state)
claim = Path(json.loads(index.read_text())['output']) / 'upload/.fm-boat-claim'
record = json.loads(claim.read_text())
assert record.get('secret') is True and record.get('keep') is not None, record
child.send_signal(signal.SIGKILL)
child.wait(timeout=20)
archive = claim.parent / 'source.tar.gz'
archive.write_bytes(b'not a real archive')
age(state)
assert reap(env).returncode == 0
assert not archive.exists() and not (state / 'salvaged').exists()
print('ok - secret file: a claim is marked secret before the job ends, and a sweep deletes its archive')

p, state, env = case('secret-in-source')
(p / 'work/tracked.txt').write_text(STANDIN + '\n')
r, token = secret_launch(p, env)
assert r.returncode == 2 and b'uploaded source' in r.stderr, r.stderr
assert 'new' not in calls(state)
assert not (p / 'output/upload/source.tar.gz').exists()
assert result(p)['upload_archive'] == 'deleted', result(p)
assert not (state / 'salvaged').exists()
print('ok - secret file: the value in the uploaded source is refused before any Boat call')

p, state, env = case('secret-extra-name')
r, token = secret_launch(p, env, names=SECRET_NAME_LIST + ('DEV_DB_URL',))
assert r.returncode == 2 and b'outside the approved set' in r.stderr, r.stderr
assert not (state / 'calls.jsonl').exists()
print('ok - secret file: a token that exposes an extra secret name is refused before any Boat call')

p, state, env = case('secret-approved-names')
r, token = secret_launch(p, env)
assert r.returncode == 0, r.stderr
print('ok - secret file: a token exposing only the approved secret names is accepted')

p, state, env = case('secret-absent')
r = launch(p, env, 'echo plain')
assert r.returncode == 0 and r.stdout == b'plain\n', r.stderr
assert 'secret_file' not in result(p) and 'push' not in (state / 'calls.jsonl').read_text()
print('ok - secret file: a run without --secret-file behaves as before')

p, state, env = case('secret-artifact')
r, token = secret_launch(p, env, 'cat "$FM_SECRET_FILE" >> report.log', ('--artifact', 'report.log'))
assert r.returncode == 0, r.stderr
assert (p / 'output/artifacts/report.log').read_bytes() == b'[REDACTED]', (p / 'output/artifacts/report.log').read_bytes()
assert not (p / 'output/artifacts.tar.gz').exists()
output_bytes = b''.join(path.read_bytes() for path in (p / 'output').rglob('*') if path.is_file())
assert STANDIN.encode() not in output_bytes
print('ok - secret file: the artifact archive is unpacked and deleted')

p, state, env = case('secret-unsafe-artifact')
r, token = secret_launch(p, env, 'mkdir report; cat "$FM_SECRET_FILE" > report/log; echo leak > report/.env',
                         ('--artifact', 'report'))
assert r.returncode != 0 and b'unsafe returned artifact' in r.stderr, r.stderr
output_bytes = b''.join(path.read_bytes() for path in (p / 'output').rglob('*') if path.is_file())
assert STANDIN.encode() not in output_bytes
assert not (p / 'output/artifacts.tar.gz').exists()
print('ok - secret file: an unsafe artifact is refused and its archive never lands in the output')

p, state, env = case('secret-other-owner', {'secret_owner': 'root'})
r, token = secret_launch(p, env)
assert r.returncode != 0 and b'wrong mode, owner or filesystem' in r.stderr, r.stderr
assert result(p)['cleanup'] == 'deleted'
empty(state)
print('ok - secret file: a remote file owned by someone else is refused and the machine deleted')

p, state, env = case('secret-dir-exists', {'secret_dir_exists': True})
r, token = secret_launch(p, env)
assert r.returncode != 0 and result(p)['cleanup'] == 'deleted', r.stderr
empty(state)
print('ok - secret file: a pre-existing secret directory is refused and the machine deleted')

p, state, env = case('secret-split-frames', {'stream': 'split-secret', 'split_secret': STANDIN})
r, token = secret_launch(p, env, 'echo quiet')
assert r.returncode == 0, r.stderr
assert STANDIN.encode() not in (p / 'output/command.log').read_bytes()
assert b'[REDACTED]' in (p / 'output/command.log').read_bytes()
print('ok - secret file: a value split across stdout frames is scrubbed in the command log')

p, state, env = case('secret-split-warning', {'stream': 'split-secret-warning', 'split_secret': STANDIN})
r, token = secret_launch(p, env, 'echo quiet')
assert r.returncode != 0, r.stderr
assert STANDIN.encode() not in (p / 'output/command.log').read_bytes()
print('ok - secret file: a split value beside a non-JSON line is not in the command log')


for machine_type, swap in [('large', '0'), ('xlarge', '0'), ('default', '1')]:
    p, state, env = upstash_case('resources-' + machine_type + swap)
    (p / 'home/config').mkdir()
    key = Path(env['HOME']) / '.config/boat/api-key'
    (p / 'home/config/boat-keys').write_text(str(key) + ' types=default,large,xlarge\n')
    r = launch(p, env, options=('--type', machine_type, '--swap-gib', swap))
    assert r.returncode == 69 and result(p)['kind'] == 'unavailable', r.stderr
    assert not upstash_calls(state)
print('ok - explicit large/xlarge and swap never silently downgrade to free small')

p, state, env = upstash_case('capacity')
(state / 'upstash-vms.json').write_text(json.dumps([
    dict(id='foreign-' + str(i), name='foreign', labels=[], status='paused') for i in range(10)]))
assert launch(p, env).returncode == 75
assert not any(x['operation'] in ('create', 'delete') for x in upstash_calls(state))
p, state, env = upstash_case('budget')
import hashlib
key = Path(env['HOME']) / '.config/upstash/box-api-key'
identity = hashlib.sha256(os.fsencode(key)).hexdigest()
month = datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m')
(state / ('upstash-monthly-' + identity + '.json')).write_text(json.dumps(
    dict(month=month, reserved_cpu_seconds=5 * 3600)))
assert launch(p, env).returncode == 75
assert not any(x['operation'] == 'create' for x in upstash_calls(state))
print('ok - read-only box capacity and durable monthly reservation exhaustion prevent compute')

for name, settings, command, expected_kind in [
    ('lost-create', {'lost_create': True}, 'exit 0', 'adapter-error'),
    ('unknown-exec', {'unknown_exec': True}, 'echo once', 'execution-unknown'),
    ('missing-marker', {'missing_marker': True}, 'exit 0', 'execution-unknown'),
    ('secret-response', {'secret_output': True}, 'exit 0', 'adapter-error'),
    ('truncated', {'truncated': True}, 'exit 0', 'adapter-error'),
]:
    p, state, env = upstash_case(name, upstash_settings=settings)
    r = launch(p, env, command)
    assert r.returncode == 74, (name, r.stderr, result(p))
    assert result(p)['kind'] == expected_kind, (name, result(p))
    assert result(p)['cleanup'] == 'deleted'
    assert [x['operation'] for x in upstash_calls(state)].count('create') == 1
    assert b'upstash_fixture_secret' not in r.stdout + r.stderr
    assert json.loads((state / 'upstash-vms.json').read_text()) == []
    budget = next(state.glob('upstash-monthly-*.json'))
    assert json.loads(budget.read_text())['reserved_cpu_seconds'] == 5760
print('ok - lost create, unknown execution, incomplete markers and credential responses never retry')

for code in (7, 69, 75, 124):
    p, state, env = upstash_case('completed-' + str(code))
    r = launch(p, env, 'mkdir report; echo failed > report/log; exit ' + str(code),
               ('--artifact', 'report'))
    assert r.returncode == code and result(p)['kind'] == 'completed', r.stderr
    assert result(p)['remote_exit'] == code and result(p)['cleanup'] == 'deleted'
    assert (p / 'output/artifacts/report/log').read_text() == 'failed\n'
    assert [x['operation'] for x in upstash_calls(state)].count('create') == 1
print('ok - Upstash failed remote exits preserve artifacts and never become unavailable')

p, state, env = upstash_case('reap', upstash_settings={'delete_error': True})
r = launch(p, env)
assert r.returncode == 70 and result(p)['cleanup'] == 'pending', r.stderr
records = list((state / 'jobs').glob('*.json'))
assert len(records) == 1 and json.loads(records[0].read_text())['provider'] == 'upstash'
(state / 'upstash.json').write_text('{}')
assert reap(env).returncode == 0
assert reap(env).returncode == 0
assert json.loads(records[0].read_text())['cleanup'] == 'deleted'
assert json.loads((state / 'upstash-vms.json').read_text()) == []
print('ok - failed Upstash cleanup retains a provider-owned record and reap converges')

p, state, env = upstash_case('boat-lost-create', {'lost_create': True})
r = launch(p, env)
assert r.returncode != 0 and result(p)['kind'] != 'unavailable'
assert not upstash_calls(state)
print('ok - an unknown Boat create cannot run a second provider even when cleanup succeeds')

for name, settings, local_allowed, expected in [
    ('remote', {}, True, 0),
    ('local', {'create_rejected': 429}, True, 23),
    ('no-local', {'create_rejected': 429}, False, 75),
    ('unknown-no-local', {'unknown_exec': True}, True, 74),
    ('upload-local', {'upload_error': True, 'upload_status': 400}, True, 23),
    ('upload-too-large', {'upload_error': True, 'upload_status': 413}, True, 23),
    ('upload-capacity', {'upload_error': True, 'upload_status': 429}, True, 23),
    ('upload-no-local', {'upload_error': True, 'upload_status': 400}, False, 69),
    ('upload-unknown', {'upload_error': True}, True, 74),
    ('upload-timeout', {'upload_error': True, 'upload_status': 408}, True, 74),
    ('upload-server-error', {'upload_error': True, 'upload_status': 500}, True, 74),
    ('upload-corrupt', {'corrupt_upload': True}, True, 74),
    ('upload-cleanup-pending', {'upload_error': True, 'upload_status': 400,
                              'delete_error': True}, True, 70),
]:
    p, state, env = upstash_case('wrapper-' + name, upstash_settings=settings)
    env.update(LOCAL_ONLY='yes', FM_BUILD_LOCK_FILE=str(p / 'heavy.lock'),
               FM_BOAT_TEST_UNAVAILABLE_WAIT_SECS='0',
               FM_BOAT_TEST_LOCAL_FALLBACK='1' if local_allowed else '0')
    command = 'if [ "${LOCAL_ONLY:-}" = yes ]; then touch local-ran; exit 23; fi; echo remote'
    r = subprocess.run(['bash', str(repo / 'bin/fm-boat-test-wrapper.sh'), command],
                       cwd=p / 'work', env=env, capture_output=True, timeout=30)
    assert r.returncode == expected, (name, r.stderr)
    assert (p / 'work/local-ran').exists() == (name in (
        'local', 'upload-local', 'upload-too-large', 'upload-capacity'))
print('ok - real wrapper orders Boat then Upstash then permitted heavy-slot local fallback')

PY
