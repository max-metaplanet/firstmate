#!/usr/bin/env python3
"""Boat adapter implementation. Public contract: fm-boat-run.sh --help."""

from __future__ import annotations

import argparse
import base64
import contextlib
import datetime
import fcntl
import gzip
import hashlib
import io
import json
import math
import errno
import os
import pwd
import re
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import uuid
from dataclasses import dataclass
from decimal import Decimal, InvalidOperation
from pathlib import Path, PurePosixPath
from urllib.parse import urlsplit


class Failure(Exception):
    def __init__(self, message, code=74):
        super().__init__(message)
        self.code = code


class UploadRejected(Failure):
    pass


class UploadTimedOut(Failure):
    pass


class RestartFullUpload(Failure):
    pass


class ResetUnsupported(Failure):
    pass


class RemoteCommandFailed(Failure):
    pass


class UploadGateError(Failure):
    def __init__(self, message):
        super().__init__(message, UPLOAD_GATE_EXIT)


class UploadSlotTimeout(UploadGateError):
    pass


class _Terminated(BaseException):
    def __init__(self, code):
        self.code = code


ACTIVE_CHILD = None
JOB_SECRET = ''
MACHINE_TYPES = ('default', 'large', 'xlarge')
REMOTE_ROOT = '/home/user/fm-job'
LEASE_IDLE = 1500
LEASE_LIFETIME = 7200
SECRET_SCOPE = ('core', 'boat_proofs')
SECRET_NAMES = frozenset({
    'NEXT_PUBLIC_SUPABASE_URL_CORE', 'NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY_CORE',
    'SUPABASE_SECRET_KEY_CORE', 'CORE_CONNECT_INTERNAL_SECRET', 'CORE_CONNECT_PROTECTION_BYPASS',
    'DOPPLER_PROJECT', 'DOPPLER_CONFIG', 'DOPPLER_ENVIRONMENT'})
SECRET_TOKEN = re.compile(r'^dp\.st\.[A-Za-z0-9._-]+$')
SECRET_REMOTE = '/dev/shm/fm-secret'
SECRET_BYTES = 4096
DOPPLER_SECONDS = 60


def task_owner(home, task, root=None):
    if not re.fullmatch(r'[a-zA-Z0-9_-][a-zA-Z0-9._-]{0,63}', task or ''):
        return None
    try:
        fields = {}
        for line in (home / 'state' / (task + '.meta')).read_text().splitlines():
            key, value = line.split('=', 1)
            if key in fields:
                return None
            fields[key] = value
        worktree = Path(fields['worktree']).resolve(strict=root is not None)
        if (fields.get('endpoint_task_id') != task or fields.get('kind') not in ('ship', 'scout')
                or not fields.get('spawn_gen') or (root is not None and root != worktree)):
            return None
        return dict(home=str(home.resolve()), task=task, generation=fields['spawn_gen'],
                    worktree=str(worktree))
    except (OSError, KeyError, ValueError):
        return None


def job_path(state, owner):
    identity = owner['home'] + '\0' + owner['task']
    return state / 'jobs' / ('task-' + hashlib.sha256(identity.encode()).hexdigest() + '.json')


def owner_current(owner):
    return owner == task_owner(Path(owner['home']), owner['task'], Path(owner['worktree']))


@dataclass(frozen=True)
class ExecutionOwner:
    owner: dict
    checkout: Path
    reference: str = ''
    socket: str = ''

    def current(self):
        if not owner_current(self.owner):
            return False
        if not self.reference:
            return self.checkout == Path(self.owner['worktree'])
        try:
            return execution_owner(Path(self.owner['home']), self.checkout,
                                   self.reference, self.socket) == self
        except Failure:
            return False


def execution_owner(home, root, reference=None, socket=None):
    """Interpret producer evidence here, never in individual heavy callers."""
    reference = os.environ.get('NO_MISTAKES_EXECUTION_REF', '') if reference is None else reference
    socket = os.environ.get('NO_MISTAKES_EXECUTION_SOCKET', '') if socket is None else socket
    if reference or socket:
        try:
            reply = subprocess.run(
                ['no-mistakes', 'axi', 'execution-origin', '--checkout', str(root),
                 '--ref', reference, '--socket', socket], cwd=root,
                env=dict(os.environ, NO_MISTAKES_NO_UPDATE_CHECK='1'),
                capture_output=True, timeout=20, check=True)
            document = json.loads(reply.stdout)
            execution = document['execution']
            origin = execution['caller_origin']
            owner = task_owner(home, origin['task'], Path(execution['source_checkout']).resolve(strict=True))
            if (document['protocol_version'] != 1 or not reference or not socket
                    or execution['reference'] != reference or execution['run_status'] != 'running'
                    or execution['execution_checkout'] != str(root)
                    or origin['namespace'] != 'firstmate' or origin['home'] != str(home)
                    or not owner or origin['generation'] != owner['generation']):
                raise ValueError('invalid execution origin')
            return ExecutionOwner(owner, root, reference, socket)
        except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as exc:
            raise Failure('no-mistakes execution ownership cannot be confirmed', 70) from exc
    task = os.environ.get('FM_TASK_ID')
    generation = os.environ.get('FM_TASK_GENERATION')
    if not generation:
        return None
    owner = task_owner(home, task, root)
    if not owner or owner['generation'] != generation:
        raise Failure('worker launch ownership cannot be confirmed', 70)
    return ExecutionOwner(owner, root)


def retained_result(result, home, root):
    if result.get('cleanup') == 'deleted':
        return True
    lease = result.get('lease') or {}
    if (result.get('cleanup') != 'retained' or result.get('provider') != 'boat'
            or lease.get('state') != 'idle'):
        return False
    if home is None:
        return False
    binding = execution_owner(home, root)
    return bool(binding and lease.get('owner') == binding.owner and binding.current())


def compute_available(boat, seconds, machine):
    limits = boat.call('limits', '--json')
    credit = limits.get('creditBalanceSeconds')
    return (type(credit) in (int, float) and credit >= seconds *
            {'default': 1, 'large': 2, 'xlarge': 4}[machine]
            and limits.get('billingStatus') in ('active', 'trialing'))


def start_expiry(record):
    subprocess.Popen([sys.executable, str(Path(__file__).resolve()), 'expire',
                      '--lease', record.stem], stdin=subprocess.DEVNULL,
                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                     start_new_session=True, close_fds=True, cwd=record.parent)


# A Linux subreaper adopts double-forked descendants even after setsid/env -i.
# The token also identifies survivors from an interrupted prior reset.
REMOTE_PROCESSES = r'''import ctypes,json,os,pathlib,shutil,signal,subprocess,sys,time
root=pathlib.Path(sys.argv[1])
action,token=sys.argv[2:4]
tag=('FM_BOAT_RUN_TOKEN='+token).encode()
if not sys.platform.startswith('linux') or ctypes.CDLL(None,use_errno=True).prctl(36,1,0,0,0)!=0:
 raise RuntimeError('Linux child subreaper unavailable')
class CleanupRefused(Exception): pass
def kill_owned(pid,group=False):
 try:
  if group: os.killpg(pid,signal.SIGKILL)
  else: os.kill(pid,signal.SIGKILL)
 except ProcessLookupError: pass
 except PermissionError as exc:
  raise CleanupRefused(dict(operation='killpg' if group else 'kill',target=pid,
                           effective_uid=os.geteuid(),errno=exc.errno)) from exc
def reset():
 for attempt in range(30):
  found=set()
  parents={}
  for p in pathlib.Path('/proc').iterdir():
   if not p.name.isdecimal() or int(p.name)==os.getpid(): continue
   try:
    parents[int(p.name)]=int((p/'stat').read_text().rsplit(')',1)[1].split()[1])
    if tag in (p/'environ').read_bytes().split(b'\0'):
     found.add(int(p.name))
   except (FileNotFoundError,ProcessLookupError,PermissionError): pass
  descendants={os.getpid()}
  while True:
   children={pid for pid,parent in parents.items() if parent in descendants}
   if children<=descendants: break
   descendants.update(children)
  found.update(descendants-{os.getpid()})
  while True:
   try:
    pid,status=os.waitpid(-1,os.WNOHANG)
    if pid==0: break
    found.discard(pid)
   except ChildProcessError: break
  if not found: return
  for pid in found: kill_owned(pid)
  time.sleep(.1)
 raise CleanupRefused(dict(operation='reset',reason='owned processes survived reset'))
reset()
if action=='prepare':
 if root.is_symlink(): root.unlink()
 elif root.exists(): shutil.rmtree(root)
 root.mkdir()
 (root/'home').mkdir()
 (root/'tmp').mkdir()
elif action=='run':
 env={'PATH':os.environ['PATH'],'HOME':str(root/'home'),'TMPDIR':str(root/'tmp'),
      'CI':'1','NEXT_TELEMETRY_DISABLED':'1','FM_BOAT_RUN_TOKEN':token}
 child=subprocess.Popen(['timeout','-k','15',sys.argv[4],*sys.argv[5:]],
                        cwd=root/'source',env=env,start_new_session=True)
 try:
  code=child.wait()
  (root/'exit').write_text(str(code if code>=0 else 128-code))
 finally:
  try:
   kill_owned(child.pid,True)
   reset()
  except CleanupRefused as exc:
   cleanup=dict(state='refused',**exc.args[0])
   print('owned process cleanup refused: '+json.dumps(cleanup),file=sys.stderr)
  else: cleanup=dict(state='confirmed')
  (root/'process-cleanup').write_text(json.dumps(cleanup))
'''


def owned_processes(boat, job, action, args=None, output=None):
    command = ['python3', '-c', REMOTE_PROCESSES, REMOTE_ROOT, action, job['token']]
    if args is not None:
        command.extend([str(args.timeout), *args.command])
    return boat.command(job['vm_id'], command,
                        remote_timeout=args.timeout + 30 if args else 60,
                        timeout=args.timeout + 90 if args else 90,
                        capture_path=output / 'command.log' if output else None)


# Without selected history, give the command the same Git view a checkout has:
# a disposable repository of exactly the extracted screened archive, whose empty
# base stands in for origin/main. Host Git metadata never travels.
SYNTHETIC_GIT = f'''set -eu
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export GIT_AUTHOR_NAME=Boat-test GIT_COMMITTER_NAME=Boat-test
export GIT_AUTHOR_EMAIL=boat-test@example.invalid GIT_COMMITTER_EMAIL=boat-test@example.invalid
export GIT_AUTHOR_DATE=2000-01-01T00:00:00Z GIT_COMMITTER_DATE=2000-01-01T00:00:00Z
cd {REMOTE_ROOT}/source
command -v git >/dev/null 2>&1 || exit 0
rm -rf .git
git -c init.defaultBranch=fm-boat-test init --quiet
empty=$(git mktree </dev/null)
base=$(printf 'Empty conservative test base\\n' | git commit-tree "$empty")
git add --all --force -- .
tree=$(git write-tree)
head=$(printf 'Adapter-filtered test source\\n' | git commit-tree "$tree" -p "$base")
git update-ref refs/heads/fm-boat-test "$head"
git symbolic-ref HEAD refs/heads/fm-boat-test
git update-ref refs/remotes/origin/main "$base"
'''


# The upload gate shares heavy-run's ticket folder and protocol
# (mp-ai tools/heavy-run/lib/gate.js); fm-boat-run.sh --help documents it.
UPLOAD_GATE_EXIT = 73
UPLOAD_TICKET = re.compile(r'([012])-([0-9]{15})-([0-9]+)-[0-9a-f]{8}')
UPLOAD_RANK = {'live-fix': 0, 'push': 0, 'preflight': 1, 'other': 2}
UPLOAD_MARKER = 'FM_BOAT_UPLOAD_SLOT'
LIVE_FIX_SHIFT_MS = 10 ** 12
WAITING_STALE_SECONDS = 60
HELD_MAX_MS = 20 * 60000
LOCK_STALE_SECONDS = 30
LOCK_WAIT_SECONDS = 45
LOCK_TRIES = 2
POLL_NEAR_PLACES = 5
POLL_NEAR_SECONDS = 1
POLL_FAR_SECONDS = 5
LOCK_TOUCH_SECONDS = 5
REPORT_SECONDS = 30
ARCHIVE_MARKER = re.compile(r'archive-([0-9]+)-[0-9a-f]{8}')
CAPPED_MARKER = re.compile(r'capped-[012]-[0-9]{15}-([0-9]+)-[0-9a-f]{8}')
ARCHIVE_LIMIT = 6
UPLOAD_SETUP_SECONDS = 180
ADMISSION_HOLD_SECONDS = 60


def upload_priority(requested, command):
    if requested:
        return requested
    joined = ' '.join(command)
    if re.search(r'boat-pre-push|affected-tests', joined):
        return 'push'
    return 'preflight' if 'queue-preflight' in joined else 'other'


def upload_gate_dir():
    configured = os.environ.get('HEAVY_RUN_UPLOAD_GATE_DIR')
    if configured:
        return Path(configured)
    try:
        home = pwd.getpwuid(os.getuid()).pw_dir
    except KeyError:
        home = os.path.expanduser('~')
    return Path(home) / '.local/state/heavy-run/upload-gate'


def upload_slots():
    value = os.environ.get('HEAVY_RUN_UPLOAD_SLOTS', '3')
    return int(value) if re.fullmatch(r'[1-9][0-9]{0,2}', value) else 3


def process_alive(pid):
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def process_info(pids):
    """Map each live pid to (parent pid, start-time token)."""
    pids = sorted({pid for pid in pids if pid > 0})
    found = {}
    if Path('/proc/self/stat').exists():
        for pid in pids:
            try:
                fields = Path('/proc', str(pid), 'stat').read_text().rsplit(')', 1)[1].split()
                found[pid] = (int(fields[1]), fields[19])
            except (OSError, IndexError, ValueError):
                continue
        return found
    try:
        listed = subprocess.run(['ps', '-o', 'pid=,ppid=,lstart=', '-p', ','.join(map(str, pids))],
                                capture_output=True, text=True, timeout=20,
                                env={'PATH': '/bin:/usr/bin', 'LC_ALL': 'C'})
    except (OSError, subprocess.SubprocessError) as exc:
        raise UploadGateError('upload gate cannot read process start times') from exc
    if listed.returncode not in (0, 1):
        raise UploadGateError('upload gate cannot read process start times')
    for line in listed.stdout.splitlines():
        fields = line.split()
        if len(fields) > 2 and fields[0].isdigit() and fields[1].isdigit():
            found[int(fields[0])] = (int(fields[1]), ''.join(fields[2:]))
    return found


@dataclass
class UploadTicket:
    name: str
    pid: int
    held: bool
    label: str
    direct: bool = False

    def describe(self):
        stamp = int(self.name[2:17])
        priority = ('live-fix' if self.name[0] == '0' and stamp < LIVE_FIX_SHIFT_MS else
                    {'0': 'push', '1': 'preflight', '2': 'other'}[self.name[0]])
        return f'pid {self.pid} ({self.label}, {priority})'


class UploadSlot:
    """One run's place in the shared upload gate, for archive building and upload."""

    def __init__(self, priority, label):
        self.priority = priority
        self.label = re.sub(r'[^A-Za-z0-9._-]', '-', label)[:40] or 'worktree'
        self.directory = upload_gate_dir()
        self.slots = upload_slots()
        stamp = int(time.time() * 1000) - (LIVE_FIX_SHIFT_MS if priority == 'live-fix' else 0)
        self.name = f'{UPLOAD_RANK[priority]}-{stamp:015d}-{os.getpid()}-{os.urandom(4).hex()}'
        self.path = self.directory / self.name
        self.archive = self.directory / f'archive-{os.getpid()}-{os.urandom(4).hex()}'
        self.capped = self.directory / f'capped-{self.name}'
        self.start = None
        self.created = False
        self.held = False
        self.held_line = None
        self.waited = 0.0
        self.place = None
        self.beat = None
        self.stop = threading.Event()
        self.yielder = None
        self.gave_way = False

    def refuse(self, what, cause=None):
        raise UploadGateError(f'upload gate {self.directory} {what}; refusing to upload without '
                              'the upload limit') from cause

    def write(self, text, path=None):
        path = path or self.path
        staged = self.directory / f'{path.name}.{os.urandom(4).hex()}.tmp'
        descriptor = os.open(staged, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(descriptor, 'w') as handle:
            handle.write(text)
        os.replace(staged, path)
        if path == self.path:
            self.created = True

    def waiting_text(self):
        return f'{os.getpid()} {self.start} {self.label} waiting'

    @contextlib.contextmanager
    def locked(self):
        lock_dir = self.directory / 'lock'
        token = f'{os.getpid()} {os.urandom(8).hex()}'
        deadline = time.monotonic() + LOCK_WAIT_SECONDS
        tries, touched = 1, time.monotonic()
        while True:
            try:
                lock_dir.mkdir()
            except FileExistsError:
                if self.lock_dead(lock_dir):
                    aside = self.directory / ('lock.stale-' + os.urandom(4).hex())
                    with contextlib.suppress(OSError):
                        lock_dir.rename(aside)
                        if not self.lock_dead(aside):
                            aside.rename(lock_dir)
                    continue
                if time.monotonic() - touched >= LOCK_TOUCH_SECONDS:
                    self.keep_place()
                    touched = time.monotonic()
                if time.monotonic() > deadline:
                    if tries >= LOCK_TRIES:
                        self.refuse(f'lock stayed taken for {LOCK_WAIT_SECONDS} s, {tries} times')
                    tries += 1
                    deadline = time.monotonic() + LOCK_WAIT_SECONDS
                    self.keep_place()
                    touched = time.monotonic()
                    print(f'boat-offload: upload gate lock stayed taken for {LOCK_WAIT_SECONDS} s; '
                          'trying once more and keeping this run\'s place in line',
                          file=sys.stderr, flush=True)
                time.sleep(0.01)
                continue
            try:
                (lock_dir / 'owner').write_text(token)
            except OSError:
                shutil.rmtree(lock_dir, ignore_errors=True)
                raise
            break
        try:
            yield
        finally:
            with contextlib.suppress(OSError):
                if (lock_dir / 'owner').read_text() == token:
                    shutil.rmtree(lock_dir, ignore_errors=True)

    def keep_place(self):
        """Keep a waiting ticket or capped marker fresh while the lock is busy."""
        for path in (self.path, self.capped):
            with contextlib.suppress(OSError):
                if path != self.path or (self.created and not self.held):
                    os.utime(path)

    @staticmethod
    def nap(seconds):
        time.sleep(seconds)

    @staticmethod
    def lock_dead(lock_dir):
        try:
            if time.time() - lock_dir.stat().st_mtime > LOCK_STALE_SECONDS:
                return True
            owner = (lock_dir / 'owner').read_text()
        except OSError:
            return False
        if not owner:
            return False
        try:
            return not process_alive(int(owner.split(' ')[0]))
        except ValueError:
            return True

    def entries(self):
        """Read the gate folder without changing it."""
        found = []
        for name in os.listdir(self.directory):
            path = self.directory / name
            ticket = UPLOAD_TICKET.fullmatch(name)
            marker = ARCHIVE_MARKER.fullmatch(name) or CAPPED_MARKER.fullmatch(name)
            if not (ticket or marker):
                found.append((name, path, None, None, None))
                continue
            try:
                text, modified = path.read_text(), path.stat().st_mtime
            except FileNotFoundError:
                continue
            found.append((name, path, ticket, marker, (text, modified)))
        return found

    def starts(self):
        """Map each other live gate entry's name to its owner's (parent pid, start time),
        read before taking the lock, since ps can take seconds on a loaded Mac and every
        waiter polls. Keyed by name, so a pid reused by a new entry during the lock wait
        is never judged by the old owner's start time."""
        mine = (self.name, self.archive.name, self.capped.name)
        owners = {}
        for name, _path, ticket, marker, read in self.entries():
            if read is None or name in mine:
                continue
            tokens = read[0].split(' ')
            kind = 'ticket' if ticket else name.split('-')[0]
            held = bool(ticket) and read[0].endswith('held')
            ours = (len(tokens) == 4 and tokens[3] == kind if marker else
                    len(tokens) == 5 if held else len(tokens) == 4 and tokens[3] == 'waiting')
            pid = int(ticket[3] if ticket else marker[1])
            if ours and process_alive(pid):
                owners[name] = pid
        found = process_info(owners.values()) if owners else {}
        return {name: found[pid] for name, pid in owners.items() if pid in found}

    def scan(self, info=None):
        """Delete dead entries; return the live tickets in line order, the archive count,
        the pids that own an archive and the ticket names of runs waiting out of line for the cap.
        info maps entry names to start times read before the lock; an entry missing from
        it arrived since and is checked on the next round."""
        now = time.time()
        found = []
        for name in os.listdir(self.directory):
            path = self.directory / name
            if name.startswith('lock.stale-'):
                shutil.rmtree(path, ignore_errors=True)
                continue
            ticket = UPLOAD_TICKET.fullmatch(name)
            marker = ARCHIVE_MARKER.fullmatch(name) or CAPPED_MARKER.fullmatch(name)
            kind = 'ticket' if ticket else name.split('-')[0]
            try:
                if not (ticket or marker):
                    if name.endswith('.tmp') and now - path.stat().st_mtime > WAITING_STALE_SECONDS:
                        path.unlink()
                    continue
                text, modified = path.read_text(), path.stat().st_mtime
            except FileNotFoundError:
                continue
            tokens = text.split(' ')
            held = bool(ticket) and text.endswith('held')
            if marker:
                ours = len(tokens) == 4 and tokens[3] == kind
            else:
                ours = len(tokens) == 5 if held else len(tokens) == 4 and tokens[3] == 'waiting'
            start = (tokens[2] if held else tokens[1]) if ours else None
            label = (tokens[3] if held else tokens[2]) if ours else 'heavy-run'
            pid = int(ticket[3] if ticket else marker[1])
            found.append((name, path, pid, held, kind, ours, start, label, tokens, modified))
        mine = (self.name, self.archive.name, self.capped.name)
        if info is None:
            info = self.starts()
        live, archives, owners, capped = [], 0, set(), []
        for name, path, pid, held, kind, ours, start, label, tokens, modified in found:
            if name not in mine:
                reused = start is not None and name in info and info[name][1] != start
                if (not process_alive(pid) or reused or (kind != 'ticket' and not ours) or
                        (kind == 'ticket' and not held and now - modified > WAITING_STALE_SECONDS)):
                    path.unlink(missing_ok=True)
                    continue
                with contextlib.suppress(ValueError):
                    if held and now * 1000 - float(tokens[1]) > HELD_MAX_MS:
                        continue
            if kind == 'archive' and name != self.archive.name:
                archives += 1
                owners.add(pid)
            elif kind == 'capped' and name != self.capped.name:
                capped.append(name[len('capped-'):])
            elif kind == 'ticket':
                live.append(UploadTicket(name, pid, held, label, ours))
        return sorted(live, key=lambda ticket: ticket.name), archives, owners, capped

    def parent_holds(self):
        marker = os.environ.get(UPLOAD_MARKER)
        if not marker:
            return False
        path = Path(marker)
        match = UPLOAD_TICKET.fullmatch(path.name)
        try:
            if not match or path.parent.resolve() != self.directory.resolve():
                return False
            tokens = path.read_text().split(' ')
        except OSError:
            return False
        if len(tokens) != 5 or tokens[4] != 'held' or tokens[0] != match[3]:
            return False
        holder, current = int(match[3]), os.getpid()
        for _ in range(64):
            parent = process_info([current]).get(current, (0, None))[0]
            if parent <= 1:
                return False
            if parent == holder:
                return process_info([holder]).get(holder, (0, None))[1] == tokens[2]
            current = parent
        return False

    def gated(self, step):
        """Run step under the gate lock once per second until it returns True."""
        began = time.monotonic()
        try:
            self.directory.mkdir(parents=True, exist_ok=True, mode=0o700)
            if self.start is None:
                self.start = process_info([os.getpid()]).get(os.getpid(), (0, None))[1]
            if self.start is None:
                self.refuse('cannot read process start times')
            told = None
            while True:
                self.place = None
                info = self.starts()
                with self.locked():
                    report = step(info)
                if report is True:
                    return
                if told is None or time.monotonic() - told >= REPORT_SECONDS:
                    print('boat-offload: ' + report, file=sys.stderr, flush=True)
                    told = time.monotonic()
                far = self.place is not None and self.place >= POLL_NEAR_PLACES
                self.nap(POLL_FAR_SECONDS if far else POLL_NEAR_SECONDS)
        except OSError as exc:
            self.release()
            self.refuse('is not readable and writable', exc)
        except Failure:
            self.release()
            raise
        finally:
            self.waited += time.monotonic() - began

    def drop_archive(self):
        with contextlib.suppress(OSError):
            self.archive.unlink(missing_ok=True)

    def held_text(self):
        return f'{os.getpid()} {int(time.time() * 1000)} {self.start} {self.label} held'

    def acquire(self, deadline=None, build=False, archive_only=False, prepared=False):
        """Take a slot; build is the wait before the archive is built and any sandbox starts."""
        self.keep()
        if self.held:
            def refresh(_info):
                # The upload starts now, so heavy-run's 20-minute holder limit starts now too.
                self.held_line = self.held_text()
                self.write(self.held_line)
                return True
            self.gated(refresh)
            return
        if self.parent_holds():
            print('boat-offload: using the upload slot held by parent pid ' +
                  Path(os.environ[UPLOAD_MARKER]).name.split('-')[2], file=sys.stderr, flush=True)
            return
        stage = ' before starting the sandbox' if build or prepared else ''
        began, queued = time.monotonic(), []

        def step(info):
            live, archives, owners, capped = self.scan(info)
            if build and self.priority != 'live-fix':
                ahead = sum(name < self.name for name in capped) + sum(
                    ticket.direct and not ticket.held and ticket.pid not in owners and
                    ticket.name < self.name for ticket in live)
                if archives + ahead >= ARCHIVE_LIMIT:
                    # Wait out of line so no upload waits behind us; the capped marker
                    # keeps our place, so no later run builds first.
                    if self.created:
                        self.path.unlink(missing_ok=True)
                        self.created = False
                    if not self.capped.exists():
                        self.write(f'{os.getpid()} {self.start} {self.label} capped', self.capped)
                    queued.append(True)
                    self.place = ahead
                    return (f'{archives} archives waiting to upload' +
                            (f' and {ahead} earlier runs waiting to build' if ahead else '') +
                            '; waiting before building')
            if archive_only:
                self.write(f'{os.getpid()} {self.start} {self.label} archive', self.archive)
                self.capped.unlink(missing_ok=True)
                return True
            if not self.path.exists():
                self.write(self.waiting_text())
            holders = [ticket for ticket in live if ticket.held]
            place = sum(not ticket.held and ticket.name < self.name for ticket in live)
            if place < self.slots - len(holders):
                self.held = True
                self.held_line = self.held_text()
                self.write(self.held_line)
                if build:
                    self.write(f'{os.getpid()} {self.start} {self.label} archive', self.archive)
                    self.capped.unlink(missing_ok=True)
                return True
            if deadline is not None and time.time() >= deadline:
                raise UploadSlotTimeout(
                    'no upload slot before the sandbox TTL left only the transfer and command '
                    'budget; refusing to upload without the upload limit')
            os.utime(self.path)
            queued.append(True)
            self.place = place
            return (f'waiting for an upload slot{stage} ({self.priority}): place {place + 1} in line; '
                    f'{len(holders)}/{self.slots} slots held' +
                    ''.join((': ' if i == 0 else ', ') + ticket.describe()
                            for i, ticket in enumerate(holders)))
        self.gated(step)
        if archive_only:
            return
        if queued:
            print(f'boat-offload: took an upload slot{stage} after waiting '
                  f'{time.monotonic() - began:.0f} s', file=sys.stderr, flush=True)
        os.environ[UPLOAD_MARKER] = str(self.path)
        self.stop.clear()
        self.beat = threading.Thread(target=self.heartbeat, daemon=True)
        self.beat.start()

    def hold_through_admission(self):
        """Keep the slot while the sandbox starts; past the limit give it up but keep the ticket name."""
        if not self.held:
            return
        seconds = ADMISSION_HOLD_SECONDS
        if os.environ.get('FM_TEST_SEAM') == '1' and os.environ.get('FM_BOAT_TEST_ADMISSION_HOLD_SECONDS'):
            seconds = float(os.environ['FM_BOAT_TEST_ADMISSION_HOLD_SECONDS'])
        self.yielder = threading.Timer(seconds, self.give_way, (seconds,))
        self.yielder.daemon = True
        self.yielder.start()

    def keep(self):
        """Stop a pending give_way; after this the main thread alone owns the slot state."""
        if self.yielder is not None:
            self.yielder.cancel()
            self.yielder.join()
            self.yielder = None

    def give_way(self, seconds):
        self.gave_way = True
        # Runs on the timer thread while the main thread waits in admission; it
        # leaves os.environ alone because the main thread may be starting processes.
        self.stop.set()
        self.beat.join()
        self.beat = None
        with contextlib.suppress(OSError):
            self.path.unlink(missing_ok=True)
        self.created = False
        self.held = False
        print(f'boat-offload: sandbox start took over {seconds:.0f} s; gave up the upload slot and '
              'kept this run\'s place in line for the upload', file=sys.stderr, flush=True)

    def heartbeat(self):
        while not self.stop.wait(5):
            with contextlib.suppress(OSError):
                if self.path.exists():
                    os.utime(self.path)
                else:
                    self.write(self.held_line)

    def release(self):
        if self.beat is not None:
            self.stop.set()
            self.beat.join()
            self.beat = None
        if self.created:
            with contextlib.suppress(OSError):
                self.path.unlink(missing_ok=True)
            self.created = False
        if os.environ.get(UPLOAD_MARKER) == str(self.path):
            del os.environ[UPLOAD_MARKER]
        self.held = False
        with contextlib.suppress(OSError):
            self.capped.unlink(missing_ok=True)

    def finish(self):
        self.keep()
        self.release()
        self.drop_archive()


def full_upload(reason, result=None):
    if result is not None:
        result.update(upload_mode='full', upload_fallback_reason=reason)
    print(f'boat-offload: delta unavailable ({reason}); using full upload', file=sys.stderr, flush=True)


def delta_setting(home):
    value = os.environ.get('FM_BOAT_DELTA')
    if value is not None:
        return (value if value in ('1', 'other') else '0'), 'environment'
    try:
        path = home / 'config/boat-delta'
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                return '0', 'default'
            line = os.read(fd, 8)
        finally:
            os.close(fd)
    except OSError:
        return '0', 'default'
    match = re.fullmatch(rb'(1|other)(?:\r?\n)?', line)
    return (match[1].decode('ascii') if match else '0'), 'file'


def delta_home(root, prebuild, reuse_only, priority, result):
    mode = result['delta_setting']
    if mode != '1' and not (mode == 'other' and priority == 'other'):
        return None
    if not prebuild or reuse_only:
        full_upload('requires an ordinary fresh run', result)
        return None
    try:
        home = Path(pwd.getpwuid(os.getuid()).pw_dir)
        common = os.fsdecode(git(root, 'rev-parse', '--git-common-dir')).strip()
        if (root / common).resolve() == home / 'core/.git':
            return home
    except (KeyError, OSError, subprocess.SubprocessError):
        pass
    full_upload('not a core worktree', result)
    return None


def build_delta(home, root, archive, directory, result):
    import runpy
    module = {}
    try:
        module = runpy.run_path(str(Path(__file__).with_name('fm-boat-delta.py')))
        delta = module['Delta'](home, root, git, archive, directory)
        delta.result = result
        return delta
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError, tarfile.TarError) as exc:
        if isinstance(exc, subprocess.CalledProcessError) and exc.returncode == 3:
            reason = 'heavy-run refused archive content'
        else:
            reason = str(exc) if type(exc) is module.get('Unavailable') else 'cannot prepare screened snapshot'
        full_upload(reason, result)
        return None


def check_snapshots(boats, delta):
    checks = {}
    if delta is not None:
        for boat in boats:
            try:
                stamp = delta.registry_stamp()
                if delta.select(boat):
                    checks[boat] = (stamp, time.monotonic(), None)
                else:
                    checks[boat] = (None, None, 'snapshot absent, changed, expired or on another account')
            except (Failure, OSError, ValueError, subprocess.SubprocessError, TypeError, KeyError):
                checks[boat] = (None, None, 'snapshot recheck failed')
        delta.selected = False
    return checks


def select_delta(boat, delta, checks):
    if delta is None:
        return []
    stamp, checked, reason = checks[boat]
    if reason is None:
        try:
            if time.monotonic() - checked < 30 and delta.still_current(stamp):
                delta.selected = True
                delta.result.update(upload_mode='delta', delta_bytes=delta.size,
                                    delta_inline_name_count=delta.inline_count)
                return ['--from', delta.row['name']]
        except OSError:
            pass
        reason = 'snapshot check expired or registry changed'
    full_upload(reason, delta.result)
    return []


def try_delta(boat, vm, delta, slot, push_timeout):
    stage = 'transfer'
    try:
        try:
            boat.upload(vm, delta.directory, push_timeout)
        finally:
            slot.release()
        stage = 'restore'
        failure = delta.restore(boat, vm, REMOTE_ROOT)
    except Failure as exc:
        timed_out = isinstance(exc, UploadTimedOut) or isinstance(exc.__cause__, subprocess.TimeoutExpired)
        failure = stage + ('-timeout' if timed_out else '')
    if failure:
        delta.result['delta_failure_kind'] = failure
        full_upload(failure, delta.result)
        if failure in ('transfer-timeout', 'restore-timeout'):
            raise RestartFullUpload(failure)
    try:
        delta.clean(boat, vm, REMOTE_ROOT, bool(failure))
    except Failure as exc:
        if not failure:
            delta.result['delta_failure_kind'] = 'cleanup'
            full_upload('cleanup', delta.result)
        raise RestartFullUpload('cleanup') from exc
    if failure:
        return False
    print(f'boat-offload: delta verified, {delta.size} bytes sent', file=sys.stderr, flush=True)
    return True


def acquire_fallback_slot(slot, deadline):
    if time.time() >= deadline:
        raise RestartFullUpload('insufficient-ttl')
    try:
        slot.acquire(deadline)
    except UploadSlotTimeout as exc:
        raise RestartFullUpload('slot-timeout') from exc
    if time.time() >= deadline:
        slot.release()
        raise RestartFullUpload('insufficient-ttl')


def prepare_source(boat, job, args, upload, digest, push_timeout, reused, slot, delta=None):
    vm = job['vm_id']
    if job.get('owner') and job.get('provider') == 'boat':
        try:
            owned_processes(boat, job, 'prepare')
        except RemoteCommandFailed as exc:
            raise ResetUnsupported(str(exc), exc.code) from exc
    upload_timeout = None
    # Waiting may not eat the sandbox TTL that the transfer and command need.
    expires = min(job['hard_expires'], job['expires'] - 180)
    deadline = expires - push_timeout - args.timeout - UPLOAD_SETUP_SECONDS
    if os.environ.get('FM_TEST_SEAM') == '1' and os.environ.get('FM_BOAT_TEST_UPLOAD_WAIT_SECONDS'):
        deadline = min(deadline, time.time() + float(os.environ['FM_BOAT_TEST_UPLOAD_WAIT_SECONDS']))
    selected = delta is not None and delta.selected
    try:
        slot.acquire(deadline)
    except UploadSlotTimeout as exc:
        if not selected:
            raise
        delta.result['delta_failure_kind'] = 'slot-timeout'
        full_upload('slot-timeout', delta.result)
        raise RestartFullUpload('slot-timeout') from exc
    slot.drop_archive()
    if not selected or not try_delta(boat, vm, delta, slot, push_timeout):
        if selected:
            acquire_fallback_slot(slot, deadline)
        try:
            boat.upload(vm, upload, push_timeout)
        except UploadTimedOut as exc:
            if (not job.get('owner') or job.get('provider') != 'boat'
                    or not owner_current(job['owner']) or job.get('closing')
                    or time.time() + 90 >= job['hard_expires']):
                raise
            upload_timeout = exc
        finally:
            slot.release()
        try:
            boat.command(vm, ['bash', '-c',
                         f'test "$(stat -c %s {REMOTE_ROOT}/source.tar.gz)" = '
                         f'{(upload / "source.tar.gz").stat().st_size} && '
                         f'echo {digest} {REMOTE_ROOT}/source.tar.gz | sha256sum -c - && '
                         f'mkdir -p {REMOTE_ROOT}/source && tar xzf {REMOTE_ROOT}/source.tar.gz -C {REMOTE_ROOT}/source'],
                         timeout=90)
        except Failure as exc:
            if upload_timeout is not None:
                raise upload_timeout from exc
            raise
    if args.history_depth is None and not args.history_input:
        try:
            boat.command(vm, ['bash', '-c', SYNTHETIC_GIT], timeout=90)
        except Failure as exc:
            raise Failure('synthetic Git repository setup failed before execution') from exc
    if args.swap_gib and not reused:
        boat.command(vm, ['bash', '-c',
                     f'sudo -n fallocate -l {args.swap_gib}G /swapfile-fm-offload && '
                     'sudo -n chmod 600 /swapfile-fm-offload && '
                     'sudo -n mkswap /swapfile-fm-offload && '
                     'sudo -n swapon /swapfile-fm-offload'])
    return upload_timeout is not None


def fresh_job(args, owner):
    job_id = uuid.uuid4().hex
    ttl = LEASE_LIFETIME if owner else args.timeout + 900
    return dict(name='fm-offload-' + job_id, vm_id=None, cleanup='pending',
                ttl=ttl, expires=time.time() + ttl + 180,
                create_started=False, type=args.type, provider='boat', token=job_id,
                owner=owner, swap_gib=args.swap_gib, lease_state='busy',
                hard_expires=time.time() + ttl)


@contextlib.contextmanager
def allocation(args, boats, binding):
    owner = binding.owner if binding else None
    if args.reuse_only and not owner:
        raise Failure('reuse-only requires exact task ownership', 70)
    state = boats[0].state
    record = job_path(state, owner) if owner else state / 'jobs' / (uuid.uuid4().hex + '.json')
    with lock(state / (record.stem + '.lock')):
        if binding and not binding.current():
            raise Failure('task ownership changed while waiting for Boat lease', 70)
        old = json.loads(record.read_text()) if record.exists() else None
        if old and old.get('owner') and (
                old['owner'].get('home') != owner['home'] or old['owner'].get('task') != owner['task']):
            raise Failure('lease record ownership mismatch', 70)
        if old and old.get('closing') == owner and owner is not None:
            raise Failure('task Boat lease is closing', 70)
        eligible = [b for b in boats if args.type in b.account.types]
        compatible = next((b for b in eligible if old and
                           str(b.account.key_file) == old.get('account_key_file') and
                           b.account.environment == old.get('environment', '') and
                           b.account.cleanup_confirmation == old.get('cleanup_confirmation')), None)
        if old and old.get('cleanup') != 'deleted':
            if args.boat_account and (old.get('provider') != 'boat' or not compatible):
                raise Failure('selected Boat account differs from existing lease; cleanup-task required', 70)
            ready = (owner and old.get('owner') == owner and compatible and
                     old.get('lease_state') == 'idle' and old.get('type') == args.type and
                     old.get('swap_gib') == args.swap_gib and
                     time.time() < old.get('idle_expires', 0) and
                     time.time() + args.timeout + 1080 < old['hard_expires'])
            if ready:
                try:
                    ready = (hashlib.sha256(compatible.account.key_file.read_bytes()).hexdigest()
                             == old.get('key_fingerprint') and
                             compute_available(compatible, args.timeout + 1080, args.type))
                    ready = ready and any(vm.get('id') == old['vm_id'] and
                                          vm.get('name') == old['name']
                                          for vm in compatible.listing())
                except Failure:
                    ready = False
            if ready:
                old['lease_state'] = 'busy'
                save(record, old)
                yield compatible, old, record, True
                return
            if args.reuse_only:
                raise Failure('reuse-only requires a current compatible idle lease', 70)
            uncertain = old.get('lease_state') == 'busy'
            cleanup_job(state, boats[0].cli_home, old, record)
            if uncertain:
                raise Failure('previous lease command outcome unknown; cleaned, refusing retry', 74)
        yield boats[0], fresh_job(args, owner), record, False


def lease_live(job, home):
    owner = job.get('owner')
    if owner and owner.get('home') != str(home):
        raise Failure('lease belongs to another home; refusing cleanup', 70)
    return (owner and owner_current(owner) and not job.get('closing') and
            job.get('lease_state') == 'idle' and job.get('cleanup') == 'retained' and
            time.time() < min(job.get('idle_expires', 0), job.get('hard_expires', 0)))


def cleanup_job(state, cli_home, job, record):
    if job.get('cleanup') == 'deleted':
        return
    if job.get('owner') and job['owner'].get('home') != str(state.parent.parent):
        raise Failure('lease belongs to another home; refusing cleanup', 70)
    if job.get('owner'):
        job['lease_state'] = 'closing'
        save(record, job)
    key_file = Path(job.get('account_key_file', str(default_key_file())))
    if not key_file.is_absolute():
        raise Failure('invalid recorded account key path', 70)
    provider = job.get('provider', 'boat')
    if provider == 'upstash':
        Upstash(state, key_file).cleanup(job, record)
    elif provider == 'boat':
        Boat(state, cli_home, Account(key_file)).cleanup(job, record)
    else:
        raise Failure('invalid recorded provider', 70)


def terminate(number, _frame):
    if ACTIVE_CHILD is not None:
        with contextlib.suppress(ProcessLookupError, PermissionError):
            os.killpg(ACTIVE_CHILD.pid, signal.SIGKILL)
    raise _Terminated(128 + number)


def redact(text, secret=None):
    secret = JOB_SECRET if secret is None else secret
    if not secret:
        return text
    return text.replace(secret, '[REDACTED]')


def redact_bytes(data, secret=None):
    secret = JOB_SECRET if secret is None else secret
    if not secret or not data:
        return data
    return data.replace(secret.encode(), b'[REDACTED]')


def scrubbed_streams(payload, secret=None):
    """Join each stream of a Boat exec reply, then scrub it as one byte string.

    A value split across frames is whole only once the frames of one stream are
    joined. A line that is not a JSON object is replaced by a fixed marker, so a
    bad line never forces the raw payload, and the value inside it, to be written.
    A reply with no stream frame at all becomes the marker [unreadable].
    """
    secret = JOB_SECRET if secret is None else secret
    if not secret or not payload:
        return payload
    streams = {'stdout': bytearray(), 'stderr': bytearray()}
    streamed = False
    for line in payload.splitlines():
        if not line.strip():
            continue
        try:
            frame = json.loads(line)
        except ValueError:
            frame = None
        if not isinstance(frame, dict):
            streams['stderr'].extend(b'[unreadable]\n')
            streamed = True
            continue
        name = frame.get('type')
        if name in streams and isinstance(frame.get('data'), str):
            streams[name].extend(frame['data'].encode())
            streamed = True
        elif 'exitCode' in frame:
            for stream in streams:
                value = frame.get(stream, '')
                if isinstance(value, str):
                    streams[stream].extend(value.encode())
            streamed = True
    if not streamed:
        return b'[unreadable]\n'
    return b''.join(redact_bytes(streams[name], secret) for name in ('stdout', 'stderr'))


def read_secret_file(path, root):
    """Validate one local Doppler token file before any provider call.

    Opened with O_NOFOLLOW so a swapped symlink is refused. The descriptor is
    checked for a regular 0600 file owned by this user, at most 4096 bytes,
    outside the worktree, holding one Doppler service token.
    """
    try:
        location = Path(path).resolve()
    except OSError as exc:
        raise Failure('--secret-file is not a readable regular file', 2) from exc
    if location == root or root in location.parents:
        raise Failure('--secret-file must be outside the source tree', 2)
    try:
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
    except OSError as exc:
        if exc.errno == errno.ELOOP:
            raise Failure('--secret-file must not be a symlink', 2) from exc
        raise Failure('--secret-file is not a readable regular file', 2) from exc
    try:
        info = os.fstat(descriptor)
        if not stat.S_ISREG(info.st_mode):
            raise Failure('--secret-file must be a regular file', 2)
        if info.st_uid != os.getuid():
            raise Failure('--secret-file must be owned by the current user', 2)
        if stat.S_IMODE(info.st_mode) != 0o600:
            raise Failure('--secret-file must be mode 0600', 2)
        raw = os.read(descriptor, SECRET_BYTES + 1)
    except Failure:
        raise
    except OSError as exc:
        raise Failure('--secret-file is not a readable regular file', 2) from exc
    finally:
        os.close(descriptor)
    if len(raw) > SECRET_BYTES:
        raise Failure('--secret-file must be at most 4096 bytes', 2)
    try:
        text = raw.decode('utf-8')
    except UnicodeDecodeError as exc:
        raise Failure('--secret-file must hold one Doppler service token', 2) from exc
    value = text[:-1] if text.endswith('\n') else text
    if '\n' in value or not SECRET_TOKEN.fullmatch(value):
        raise Failure('--secret-file must hold one Doppler service token', 2)
    return value


def secret_in_source(archive, value):
    """True when the exact token value is inside a decompressed archive member."""
    needle = value.encode()
    try:
        with tarfile.open(archive, mode='r:gz') as packed:
            for member in packed.getmembers():
                if not member.isfile():
                    continue
                handle = packed.extractfile(member)
                if handle is not None and needle in handle.read():
                    return True
    except (OSError, tarfile.TarError) as exc:
        raise Failure('uploaded source could not be screened for the secret', 2) from exc
    return False


def doppler_scope(token):
    """Confirm the token is a read-only core/boat_proofs service token.

    The token travels only in DOPPLER_TOKEN. HOME and DOPPLER_CONFIG_DIR point
    at a fresh empty directory so no local login or config applies.
    """
    scratch = tempfile.mkdtemp(prefix='fmb-secret.')
    try:
        os.chmod(scratch, 0o700)
        env = {'PATH': os.environ.get('PATH', '/usr/bin:/bin'),
               'HOME': scratch, 'DOPPLER_CONFIG_DIR': scratch, 'DOPPLER_TOKEN': token}
        project = doppler(env, ['secrets', 'get', 'DOPPLER_PROJECT', 'DOPPLER_CONFIG', '--plain'])
        lines = project.splitlines()
        if lines != list(SECRET_SCOPE):
            raise Failure('--secret-file token is not scoped to core/boat_proofs', 2)
        identity = doppler(env, ['me', '--json'])
        try:
            document = json.loads(identity)
        except ValueError as exc:
            raise Failure('--secret-file token identity is not a service token', 2) from exc
        if not isinstance(document, dict) or document.get('type') != 'service_token':
            raise Failure('--secret-file token identity is not a service token', 2)
        listing = doppler(env, ['secrets', 'download', '--no-file', '--format', 'json'])
        try:
            names = json.loads(listing)
        except ValueError as exc:
            raise Failure('--secret-file token exposes a secret name outside the approved set', 2) from exc
        if not isinstance(names, dict) or set(names) - SECRET_NAMES:
            raise Failure('--secret-file token exposes a secret name outside the approved set', 2)
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


def doppler_timeout():
    override = os.environ.get('FM_BOAT_TEST_DOPPLER_SECONDS') if os.environ.get('FM_TEST_SEAM') == '1' else None
    try:
        seconds = int(override) if override else DOPPLER_SECONDS
    except ValueError:
        seconds = DOPPLER_SECONDS
    return seconds if 1 <= seconds <= DOPPLER_SECONDS else DOPPLER_SECONDS


def doppler(env, argv):
    try:
        reply = subprocess.run(['doppler', *argv], env=env, stdin=subprocess.DEVNULL,
                               capture_output=True, timeout=doppler_timeout())
    except subprocess.TimeoutExpired as exc:
        raise Failure('doppler scope check timed out', 70) from exc
    except OSError as exc:
        raise Failure('doppler scope check failed', 70) from exc
    if reply.returncode:
        raise Failure('doppler scope check failed', 70)
    try:
        return reply.stdout.decode('utf-8')
    except UnicodeDecodeError as exc:
        raise Failure('doppler scope check failed', 70) from exc


def secret_mount_ok(boat, vm):
    kind = boat.command(vm, ['bash', '-c',
                             'stat -f -c %T /dev/shm 2>/dev/null || findmnt -no FSTYPE /dev/shm'])
    return kind.strip() == b'tmpfs'


def install_secret(boat, vm, token, output):
    """Copy the token to the VM's tmpfs and return the path the job may read.

    The directory is created mode 0700 first, because boat push keeps the file
    mode but not the directory mode. The value travels in one mode-0600 file
    over boat push, never in argv. The local copy is removed as soon as the
    push returns, including on failure.
    """
    boat.command(vm, ['bash', '-c', f'mkdir -m 700 {SECRET_REMOTE}'])
    local = tempfile.mkdtemp(prefix='fmb-secret.')
    try:
        os.chmod(local, 0o700)
        token_path = Path(local) / 'token'
        descriptor = os.open(token_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(descriptor, 'w') as handle:
            handle.write(token)
        try:
            boat.call('push', vm, local, '--to', SECRET_REMOTE, timeout=90, raw=True,
                      capture_path=output / 'secret-push.log')
        except Failure as exc:
            raise Failure('secret file could not be installed on the machine', 74) from exc
    finally:
        shutil.rmtree(local, ignore_errors=True)
    boat.command(vm, ['bash', '-c', f'chmod 700 {SECRET_REMOTE} && chmod 600 {SECRET_REMOTE}/token'])
    check = boat.command(vm, ['bash', '-c',
                              'owner=$(id -un); '
                              f'stat -c "%a %U" {SECRET_REMOTE}; stat -c "%a %U %F" {SECRET_REMOTE}/token; '
                              f'stat -f -c %T {SECRET_REMOTE}/token; printf %s "$owner"'])
    lines = check.decode('utf-8', 'replace').splitlines()
    owner = lines[-1] if lines else ''
    expected = [f'700 {owner}', f'600 {owner} regular file', 'tmpfs', owner]
    if lines != expected:
        raise Failure('secret file on the machine has the wrong mode, owner or filesystem', 74)
    return SECRET_REMOTE + '/token'


def scrub_secret(boat, vm):
    """Best-effort removal of the remote token file before the machine goes."""
    try:
        boat.command(vm, ['bash', '-c', 'rm -rf /dev/shm/fm-secret'])
    except Failure as exc:
        print('boat-offload: secret file cleanup failed: ' + redact(str(exc)),
              file=sys.stderr)


def save(path, value):
    staged = path.with_suffix('.tmp')
    with staged.open('w') as handle:
        handle.write(json.dumps(value, indent=2) + '\n')
        handle.flush()
        os.fsync(handle.fileno())
    staged.replace(path)
    directory = os.open(path.parent, os.O_RDONLY)
    try:
        os.fsync(directory)
    finally:
        os.close(directory)


UPLOAD_KEEP_SECONDS = 7 * 86400
UPLOAD_RECORDS = frozenset({'history-exclusions.json', 'salvaged.json'})
SALVAGE_REASONS = frozenset({'uncommitted-edits', 'unpushed-commit'})
SALVAGE_RESERVE_BYTES = 1 << 30
SALVAGE_SPOOL_BYTES = 1 << 24
SALVAGE_RETRY_SECONDS = 6 * 3600
UPLOAD_CLAIM = '.fm-boat-claim'
DIRECTORY_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW


def claim_upload(state, upload):
    """Lock a claim inside the run's upload directory, then index it in state.

    The lock is held until the run exits, so a sweeper sees a live run, or a
    replacement directory created by another run, as locked. keep is None until
    the snapshot is classified; the claim's mtime starts the retention clock.
    """
    claim_id = uuid.uuid4().hex
    handle = os.fdopen(os.open(upload / UPLOAD_CLAIM,
                               os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600), 'r+')
    fcntl.flock(handle, fcntl.LOCK_EX)
    record = dict(id=claim_id, keep=None, **({'secret': True} if JOB_SECRET else {}))
    rewrite_claim(handle, record)
    index = state / 'uploads' / (claim_id + '.json')
    index.parent.mkdir(exist_ok=True)
    save(index, dict(output=str(upload.parent), id=claim_id))
    return handle, index, record


def rewrite_claim(handle, record):
    handle.seek(0)
    handle.truncate()
    handle.write(json.dumps(record))
    handle.flush()
    os.fsync(handle.fileno())


def hidden_edits(root):
    """True if a file git status skips (assume-unchanged or skip-worktree) differs from its index blob.

    The archive reads these files from the working tree. A skip-worktree file
    absent from a sparse checkout is not an edit.
    """
    object_format = git(root, 'rev-parse', '--show-object-format').decode().strip()
    for entry in filter(None, git(root, 'ls-files', '-v', '-s', '-z').split(b'\0')):
        meta, name = entry.split(b'\t', 1)
        tag, mode, oid, _ = meta.split()
        if not (tag.islower() or tag == b'S'):
            continue
        path = root / os.fsdecode(name)
        if not os.path.lexists(path):
            if tag == b'S':
                continue
            return True
        if mode == b'120000' and path.is_symlink():
            data = os.fsencode(os.readlink(path))
            digest = hashlib.new(object_format, b'blob %d\0' % len(data))
            digest.update(data)
        elif (mode in (b'100644', b'100755') and path.is_file() and not path.is_symlink()
              and bool(path.stat().st_mode & 0o100) == (mode == b'100755')):
            with path.open('rb') as handle:
                digest = hashlib.new(object_format, b'blob %d\0' % os.fstat(handle.fileno()).st_size)
                for chunk in iter(lambda: handle.read(1 << 20), b''):
                    digest.update(chunk)
        else:
            return True
        if digest.hexdigest().encode() != oid:
            return True
    return False


def withheld_paths(root, key_files):
    withheld = set()
    for entry in filter(None, git(root, 'ls-files', '-v', '-z').split(b'\0')):
        tag, name = entry.split(b' ', 1)
        if tag in (b'S', b's') and not os.path.lexists(root / os.fsdecode(name)):
            withheld.add(os.fsdecode(name))
    top = root.resolve()
    for key in key_files:
        with contextlib.suppress(ValueError, OSError):
            withheld.add(str(Path(key).resolve().relative_to(top)))
    return sorted(withheld)


def classify_upload(claim, root, head, inputs, digest, key_files):
    """Keep the upload unless HEAD is clean, unchanged and on a remote-tracking ref.

    This runs after the archive is built, so an edit made and reverted in
    between classifies a dirty archive as clean. A remote-tracking ref is the
    local view of the remote and can be stale after a force-push or branch
    deletion; the commit itself is still in the local repository. The claim
    records the commit, archive hash and shared Git directory, which outlives
    a removed worktree, so an expired upload can be salvaged. It also lists
    as withheld the tracked paths the archive lacks without being deleted:
    skip-worktree files absent from a sparse checkout and configured key files.
    """
    handle, _, record = claim
    try:
        common = os.fsdecode(git(root, 'rev-parse', '--git-common-dir').strip())
        record.update(head=head, sha256=digest, git_dir=str((root / common).resolve()), worktree=str(root),
                      withheld=withheld_paths(root, key_files))
        status = git(root, '-c', 'core.fsmonitor=false', '--no-optional-locks', 'status',
                     '--porcelain', '-z', '--untracked-files=no', '--ignore-submodules=none')
        tracked = set(git(root, '--literal-pathspecs', 'ls-files', '-z', '--', *inputs).split(b'\0')
                      ) if inputs else set()
        if git(root, 'rev-parse', 'HEAD').decode().strip() != head:
            keep, reason = True, 'snapshot-unknown'
        elif (status or any(os.fsencode(name) not in tracked for name in inputs)
              or hidden_edits(root)):
            keep, reason = True, 'uncommitted-edits'
        elif not git(root, 'for-each-ref', '--count=1', '--format=%(refname)',
                     '--contains', head, 'refs/remotes').strip():
            keep, reason = True, 'unpushed-commit'
        else:
            keep, reason = False, 'clean-pushed'
    except (OSError, ValueError, subprocess.SubprocessError):
        keep, reason = True, 'snapshot-unknown'
    record.update(keep=keep, reason=reason)
    rewrite_claim(handle, record)
    return keep, reason


def remove_tree_at(parent_fd, name):
    fd = os.open(name, DIRECTORY_FLAGS, dir_fd=parent_fd)
    try:
        with os.scandir(fd) as entries:
            children = [(entry.name, entry.is_dir(follow_symlinks=False)) for entry in entries]
        for child, directory in children:
            if directory:
                remove_tree_at(fd, child)
            else:
                os.unlink(child, dir_fd=fd)
    finally:
        os.close(fd)
    os.rmdir(name, dir_fd=parent_fd)


@contextlib.contextmanager
def upload_directory(output):
    """Yield (output_fd, upload_fd) without following a swapped-in symlink, or None."""
    try:
        output_fd = os.open(output, DIRECTORY_FLAGS)
    except OSError:
        yield None
        return
    try:
        try:
            upload_fd = os.open('upload', DIRECTORY_FLAGS, dir_fd=output_fd)
        except OSError:
            yield None
            return
        try:
            yield output_fd, upload_fd
        finally:
            os.close(upload_fd)
    finally:
        os.close(output_fd)


def discard_upload(fds):
    """Delete an upload directory's contents except its small evidence records."""
    output_fd, upload_fd = fds
    with os.scandir(upload_fd) as entries:
        children = [(entry.name, entry.is_dir(follow_symlinks=False),
                     entry.is_file(follow_symlinks=False)) for entry in entries]
    for name, directory, regular in children:
        if name == UPLOAD_CLAIM or (name in UPLOAD_RECORDS and regular):
            continue
        if directory:
            remove_tree_at(upload_fd, name)
        else:
            os.unlink(name, dir_fd=upload_fd)
    os.unlink(UPLOAD_CLAIM, dir_fd=upload_fd)
    with contextlib.suppress(OSError):
        os.rmdir('upload', dir_fd=output_fd)


def owns_upload(fds, handle):
    """True when OUTPUT/upload still holds this run's claim, not a later run's replacement."""
    try:
        found = os.stat(UPLOAD_CLAIM, dir_fd=fds[1], follow_symlinks=False)
    except FileNotFoundError:
        return False
    held = os.fstat(handle.fileno())
    return (found.st_dev, found.st_ino) == (held.st_dev, held.st_ino)


def release_upload(output, claim, recorded):
    """End the run's claim; delete a clean pushed upload only once result.json is written."""
    handle, index, record = claim
    try:
        if record['keep'] is False and recorded:
            try:
                with upload_directory(output) as fds:
                    if fds and owns_upload(fds, handle):
                        discard_upload(fds)
                index.unlink(missing_ok=True)
            except OSError:
                pass  # The index stays, so the next sweep retries once this lock is free.
        else:
            record['keep'] = True
            record.setdefault('reason', 'snapshot-unknown')
            rewrite_claim(handle, record)
    finally:
        handle.close()


class Held(Exception):
    """An expired kept upload that salvage cannot save safely; it stays where it is.

    retry_after is set when the archive was already read, so sweeps back off.
    """

    def __init__(self, reason, retry_after=None):
        super().__init__(reason)
        self.retry_after = retry_after


def ensure_space(path, needed):
    free = os.statvfs(path)
    if free.f_bavail * free.f_frsize < needed + SALVAGE_RESERVE_BYTES:
        raise Held('not enough free space under %s to save %d bytes and keep %d free'
                   % (path, needed, SALVAGE_RESERVE_BYTES))


def history_tips(archive, member):
    """Commit IDs named by the screened history copy the archive carries under .git/."""
    if member.name.startswith('.git/reftable'):
        raise Held('archived history uses reftable refs')
    if not member.isreg() or not (member.name.startswith('.git/refs/') or member.name == '.git/packed-refs'):
        return set()
    tips = set()
    for line in archive.extractfile(member).read().decode('ascii', 'replace').splitlines():
        line = line.strip()
        if not line or line[0] in '#^' or line.startswith('ref:'):
            continue
        oid = line.split()[0]
        if not re.fullmatch(r'[0-9a-f]{40}|[0-9a-f]{64}', oid):
            raise Held('archived history ref is unreadable: ' + member.name)
        tips.add(oid)
    return tips


def fsync_directories(top):
    for directory, _, _ in os.walk(top):
        descriptor = os.open(directory, DIRECTORY_FLAGS)
        try:
            os.fsync(descriptor)
        finally:
            os.close(descriptor)


def save_differences(upload_fd, staging, repo, head, object_format, digest, withheld):
    """Copy archive members that differ from HEAD's tree into staging/files/.

    Returns the saved entries, the HEAD paths the archive lacks split into
    deleted (regular files it would have carried) and not_uploaded (paths it
    leaves out by design, symlinks it skips, key files and files absent from
    a sparse checkout, as recorded in withheld), and the commits the
    archive's history copy names. Anything the archive holds that is not a
    plain file, symlink or directory under a normalized name holds the
    upload, as does an archive whose bytes no longer match the run's hash.
    """
    tree = {}
    for entry in filter(None, git(repo, 'ls-tree', '-rz', '--full-tree', head).split(b'\0')):
        meta, name = entry.split(b'\t', 1)
        mode, _, oid = meta.split()
        tree[os.fsdecode(name)] = (mode.decode(), oid.decode())
    saved, seen, tips = [], set(), set()
    archive_hash = hashlib.sha256()
    with os.fdopen(os.open('source.tar.gz', os.O_RDONLY | os.O_NOFOLLOW, dir_fd=upload_fd), 'rb') as raw:
        if not stat.S_ISREG(os.fstat(raw.fileno()).st_mode):
            raise Held('source.tar.gz is not a regular file')
        stream = _Hashing(raw, archive_hash)
        with tarfile.open(fileobj=stream, mode='r|gz') as archive:
            for member in archive:
                name = member.name
                try:
                    relative(name)
                except Failure as exc:
                    raise Held('archive member has an unexpected name: ' + name) from exc
                if name in seen:
                    raise Held('archive member appears twice: ' + name)
                seen.add(name)
                if name == '.git' or name.startswith('.git/'):
                    tips |= history_tips(archive, member)
                    continue
                if member.isdir():
                    continue
                if member.issym():
                    mode, source = '120000', io.BytesIO(os.fsencode(member.linkname))
                    size = len(source.getvalue())
                elif member.isreg():
                    mode, source, size = '100755' if member.mode & 0o100 else '100644', archive.extractfile(member), member.size
                else:
                    raise Held('archive member is not a file, directory or symlink: ' + name)
                if size > SALVAGE_SPOOL_BYTES:
                    ensure_space(staging, size)
                blob = hashlib.new(object_format, b'blob %d\0' % size)
                content = hashlib.sha256()
                with tempfile.SpooledTemporaryFile(max_size=SALVAGE_SPOOL_BYTES, dir=staging) as spool:
                    for chunk in iter(lambda: source.read(1 << 20), b''):
                        blob.update(chunk)
                        content.update(chunk)
                        spool.write(chunk)
                    committed = tree.get(name)
                    why = ('not-in-source-head' if committed is None else
                           'content-differs' if committed[1] != blob.hexdigest() else
                           'mode-differs' if committed[0] != mode else None)
                    if why is None:
                        continue
                    ensure_space(staging, size)
                    target = staging / 'files' / name
                    target.parent.mkdir(parents=True, exist_ok=True)
                    spool.seek(0)
                    with open(target, 'xb') as copy:
                        shutil.copyfileobj(spool, copy)
                        copy.flush()
                        os.fsync(copy.fileno())
                saved.append(dict(path=name, mode=mode, sha256=content.hexdigest(), bytes=size,
                                  reason=why, source_head_blob=committed and committed[1]))
        for _ in iter(lambda: stream.read(1 << 20), b''):
            pass
    if archive_hash.hexdigest() != digest:
        raise Held('source.tar.gz no longer matches the sha256 its run recorded')
    if saved:
        fsync_directories(staging / 'files')
    missing = set(tree) - seen
    not_uploaded = {name for name in missing if tree[name][0] not in ('100644', '100755')
                    or excluded(name) or name in withheld}
    return saved, sorted(missing - not_uploaded), sorted(not_uploaded), tips


def pushed_base(repo):
    """The remote default branch as this repository last fetched it: (ref, commit) or None.

    Only the default branch counts as pushed. Any other remote-tracking ref
    can outlive its branch on the remote, so commits it alone holds are bundled.
    """
    try:
        default = git(repo, 'symbolic-ref', '--quiet', 'refs/remotes/origin/HEAD').decode().strip()
    except subprocess.CalledProcessError:
        default = None
    for ref in filter(None, (default, 'refs/remotes/origin/main', 'refs/remotes/origin/master')):
        try:
            return ref, git(repo, 'rev-parse', '--verify', '--quiet', ref + '^{commit}').decode().strip()
        except subprocess.CalledProcessError:
            continue
    return None


def bundle_unpushed(repo, head, tips, staging, object_format):
    """Bundle source_head and archived history tips against the default branch; None when it has them all.

    The user's repository gets no refs: a temporary bare repository borrows
    its objects to name the tips. A second one unbundles the result and must
    hold every object the default branch does not cover. Tips the default
    branch already contains are left out, since a bundle drops them silently.
    """
    for tip in {head, *tips}:
        try:
            git(repo, 'cat-file', '-e', tip + '^{commit}')
        except subprocess.SubprocessError as exc:
            raise Held('commit %s is not in %s' % (tip, repo)) from exc
    base = pushed_base(repo)
    pushed = ('^' + base[1] + '\n').encode() if base else b''
    names = {tip: 'refs/fm-boat/source-head' if tip == head else 'refs/fm-boat/history/' + tip
             for tip in [head, *sorted(set(tips) - {head})]
             if git(repo, 'rev-list', '--max-count=1', '--stdin', input=(tip + '\n').encode() + pushed).strip()}
    if not names:
        return None
    wanted = ''.join(tip + '\n' for tip in names).encode() + pushed
    ensure_space(staging, 0)
    objects = Path(os.fsdecode(git(repo, 'rev-parse', '--git-path', 'objects').strip()))
    objects = (repo / objects).resolve()
    bundle = staging / 'commits.bundle'
    with tempfile.TemporaryDirectory(dir=staging, prefix='bundle-') as scratch:
        build, check = Path(scratch) / 'build', Path(scratch) / 'check'
        for bare in (build, check):
            git(Path(scratch), 'init', '--quiet', '--bare', '--template=',
                '--object-format=' + object_format, str(bare))
            (bare / 'objects/info').mkdir(exist_ok=True)
            (bare / 'objects/info/alternates').write_text(str(objects) + '\n')
        for tip, ref in names.items():
            git(build, 'update-ref', ref, tip)
        refs = ''.join(ref + '\n' for ref in names.values()).encode()
        git(build, 'bundle', 'create', '--quiet', str(bundle), '--stdin', input=refs + pushed)
        ensure_space(staging, 2 * bundle.stat().st_size)
        git(check, 'bundle', 'verify', '--quiet', str(bundle))
        git(check, 'bundle', 'unbundle', str(bundle))
        restored = set()
        for index in (check / 'objects/pack').glob('*.idx'):
            listing = git(check, 'show-index', '--object-format=' + object_format, input=index.read_bytes())
            restored |= {line.split()[1] for line in listing.splitlines()}
        needed = set(git(repo, 'rev-list', '--objects', '--no-object-names', '--stdin', input=wanted).split())
        if not needed <= restored:
            raise Held('bundle unbundled without %d needed object(s)' % len(needed - restored))
        heads = {line.split()[0].decode(): line.split()[1].decode()
                 for line in git(check, 'bundle', 'list-heads', str(bundle)).splitlines()}
        if heads != names:
            raise Held('bundle heads differ from the commits it was built from')
    with bundle.open('rb') as handle:
        os.fsync(handle.fileno())
    return dict(file='commits.bundle', sha256=sha256_file(bundle), bytes=bundle.stat().st_size,
                refs={ref: tip for tip, ref in names.items()},
                base=base and dict(ref=base[0], commit=base[1]),
                commits=len(git(repo, 'rev-list', '--stdin', input=wanted).split()))


def sha256_file(path):
    digest = hashlib.sha256()
    with path.open('rb') as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b''):
            digest.update(chunk)
    return digest.hexdigest()


def verify_salvage(directory, digest):
    """Re-hash a salvage directory against its manifest; return the manifest."""
    try:
        manifest = json.loads((directory / 'MANIFEST.json').read_text())
        if manifest['archive_sha256'] != digest:
            raise Held('%s holds a salvage of a different archive' % directory)
        for entry in manifest['files']:
            if sha256_file(directory / 'files' / entry['path']) != entry['sha256']:
                raise Held('saved file does not match the archive: ' + entry['path'])
        if manifest['bundle'] and sha256_file(directory / manifest['bundle']['file']) != manifest['bundle']['sha256']:
            raise Held('saved bundle does not match its manifest')
    except (OSError, ValueError, KeyError, TypeError) as exc:
        raise Held('%s is incomplete: %s' % (directory, type(exc).__name__)) from exc
    return manifest


SALVAGE_FAILURES = (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError,
                    tarfile.TarError, Failure)


def salvage_failed(exc):
    return str(exc) if isinstance(exc, Held) else 'salvage failed: %s: %s' % (type(exc).__name__, exc)


def drop_secret_archive(output, claim):
    """Delete this run's upload archive without copying anything out of it.

    A secret run must never salvage: the archive can hold the value, and a
    salvage writes those files into state/salvaged. The archive is unlinked
    through the upload directory handle, without following a swapped symlink.
    """
    handle, _index, _record = claim
    try:
        with upload_directory(output) as fds:
            if fds is None or not owns_upload(fds, handle):
                return 'gone'
            try:
                os.stat('source.tar.gz', dir_fd=fds[1], follow_symlinks=False)
            except FileNotFoundError:
                return 'gone'
            os.unlink('source.tar.gz', dir_fd=fds[1])
            return 'deleted'
    except OSError:
        return 'delete-failed'


def shed_archive(state, output, claim, complete=True, warn=True):
    """Delete this run's own OUTPUT/upload/source.tar.gz once nothing needs it; return what happened.

    A clean pushed archive, or a partial one the run never finished building,
    is deleted outright. A finished archive the run never classified stays. A kept one
    is first salvaged into state/salvaged/<claim id> (the files that differ from
    its commit plus a bundle of unpushed commits), its index is marked salvaged
    so sweeps skip it, and only then is it deleted. When that salvage cannot be
    made the archive stays for the seven-day sweep. A failed delete prints one
    warning line; the run's own result never depends on it.
    """
    if (not JOB_SECRET and os.environ.get('FM_TEST_SEAM') == '1'
            and os.environ.get('FM_BOAT_TEST_KEEP_ARCHIVE') == '1'):
        return 'kept'
    handle, index, record = claim
    try:
        with upload_directory(output) as fds:
            if fds is None or not owns_upload(fds, handle):
                return 'gone'
            try:
                os.stat('source.tar.gz', dir_fd=fds[1], follow_symlinks=False)
            except FileNotFoundError:
                try:
                    os.stat('salvaged.json', dir_fd=fds[1], follow_symlinks=False)
                    return 'salvaged'
                except FileNotFoundError:
                    return 'gone'
            outcome = 'deleted'
            if JOB_SECRET:
                os.unlink('source.tar.gz', dir_fd=fds[1])
                return 'deleted'
            if record.get('keep') is None and complete:
                if warn:
                    print('boat-offload: kept upload archive %s: the run ended before it was classified'
                          % (output / 'upload/source.tar.gz'), file=sys.stderr)
                return 'kept'
            if record.get('keep'):
                destination = state / 'salvaged' / record['id']
                try:
                    manifest = salvage(fds[1], record, output, destination)
                except (Held, *SALVAGE_FAILURES) as exc:
                    if warn:
                        print('boat-offload: kept upload archive %s: %s'
                              % (output / 'upload/source.tar.gz', salvage_failed(exc)), file=sys.stderr)
                    return 'kept'
                note = dict(id=record['id'], salvaged=str(destination), reason=manifest['reason'],
                            source_head=manifest['source_head'], files=len(manifest['files']),
                            bundle=bool(manifest['bundle']), archive_sha256=manifest['archive_sha256'])
                descriptor = os.open('salvaged.json', os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW,
                                     0o600, dir_fd=fds[1])
                with os.fdopen(descriptor, 'w') as written:
                    written.write(json.dumps(note, indent=2) + '\n')
                    written.flush()
                    os.fsync(written.fileno())
                save(index, dict(output=str(output), id=record['id'], salvaged=str(destination)))
                outcome = 'salvaged'
            os.unlink('source.tar.gz', dir_fd=fds[1])
            return outcome
    except OSError as exc:
        if warn:
            print('boat-offload: could not delete upload archive %s: %s: %s'
                  % (output / 'upload/source.tar.gz', type(exc).__name__, exc), file=sys.stderr)
        return 'delete-failed'


def salvage(upload_fd, record, output, destination):
    """Save what an expired kept upload holds beyond its source commit into destination."""
    reason, head, git_dir, digest = (record.get(key) for key in ('reason', 'head', 'git_dir', 'sha256'))
    if reason not in SALVAGE_REASONS:
        raise Held('upload kept as ' + reason if reason else
                   'claim never classified (run ended before #271 recorded it)' if record.get('keep') is None else
                   'upload kept as unrecorded (claim predates salvage)')
    if not all(isinstance(value, str) for value in (head, git_dir, digest)):
        raise Held('claim lacks the source commit, repository or archive hash')
    repo = Path(git_dir)
    try:
        object_format = git(repo, 'rev-parse', '--show-object-format').decode().strip()
        git(repo, 'cat-file', '-e', head + '^{commit}')
    except (OSError, subprocess.SubprocessError) as exc:
        raise Held('source commit %s is not readable in %s' % (head, git_dir)) from exc
    if destination.exists():
        return verify_salvage(destination, digest)
    destination.parent.mkdir(parents=True, exist_ok=True)
    ensure_space(destination.parent, 0)
    staging = destination.with_name('.' + destination.name + '.partial')
    parent_fd = os.open(destination.parent, DIRECTORY_FLAGS)
    try:
        if os.path.lexists(staging):
            remove_tree_at(parent_fd, staging.name)
        staging.mkdir()
        try:
            files, deleted, not_uploaded, tips = save_differences(
                upload_fd, staging, repo, head, object_format, digest, set(record.get('withheld') or ()))
            bundle = bundle_unpushed(repo, head, tips, staging, object_format)
            manifest = dict(schema='fm-boat-salvage.v2', id=record.get('id'), upload=str(output / 'upload'),
                            worktree=record.get('worktree'),
                            reason=reason, source_head=head, git_dir=git_dir, archive_sha256=digest,
                            archive_bytes=os.stat('source.tar.gz', dir_fd=upload_fd).st_size,
                            saved_at=datetime.datetime.now(datetime.timezone.utc).isoformat(timespec='seconds'),
                            files=files, deleted=deleted, not_uploaded=not_uploaded, bundle=bundle)
            save(staging / 'MANIFEST.json', manifest)
            verify_salvage(staging, digest)
            os.rename(staging.name, destination.name, src_dir_fd=parent_fd, dst_dir_fd=parent_fd)
            os.fsync(parent_fd)
        except BaseException as exc:
            with contextlib.suppress(OSError):
                remove_tree_at(parent_fd, staging.name)
            if isinstance(exc, (Held, *SALVAGE_FAILURES)):
                # The archive has been read, or reading it failed; back off before rereading.
                raise Held(salvage_failed(exc), time.time() + SALVAGE_RETRY_SECONDS) from exc
            raise
    finally:
        os.close(parent_fd)
    return manifest


def sweep_upload(output, claim_id, salvaged):
    """Apply retention to one ended run's upload.

    Returns None while it must wait, 'gone' once its index is no longer
    needed, or a dict for the index: where an expired kept upload was
    salvaged, or why it is held and when a costly salvage may be retried.
    """
    with upload_directory(output) as fds:
        if fds is None:
            return 'gone'
        try:
            handle = os.fdopen(os.open(UPLOAD_CLAIM, os.O_RDWR | os.O_NOFOLLOW, dir_fd=fds[1]), 'r+')
        except FileNotFoundError:
            return 'gone'
        with handle:
            try:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return None
            expired = time.time() - os.fstat(handle.fileno()).st_mtime >= UPLOAD_KEEP_SECONDS
            try:
                record = json.loads(handle.read())
                claimed = record.get('id')
            except (ValueError, AttributeError):
                # A run killed mid-rewrite leaves an unreadable claim; it is held once expired.
                record, claimed = None, claim_id
            if claimed != claim_id:
                return 'gone'
            if record is not None and (record.get('keep') is False or record.get('secret')):
                discard_upload(fds)
                return 'gone'
            if not expired:
                return None
            destination = salvaged / claim_id
            try:
                if record is None:
                    raise Held('claim is unreadable')
                manifest = salvage(fds[1], record, output, destination)
            except Held as exc:
                return dict(held=str(exc), retry_after=exc.retry_after)
            except SALVAGE_FAILURES as exc:
                return dict(held=salvage_failed(exc), retry_after=None)
            note = dict(id=claim_id, salvaged=str(destination), reason=manifest['reason'],
                        source_head=manifest['source_head'], files=len(manifest['files']),
                        bundle=bool(manifest['bundle']), archive_sha256=manifest['archive_sha256'])
            descriptor = os.open('salvaged.json', os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW,
                                 0o600, dir_fd=fds[1])
            with os.fdopen(descriptor, 'w') as written:
                written.write(json.dumps(note, indent=2) + '\n')
                written.flush()
                os.fsync(written.fileno())
            discard_upload(fds)
            return dict(salvaged=str(destination))


def drop_salvaged_archive(output, claim_id, destination):
    """Delete an ended run's archive that its salvage already covers but whose own delete failed.

    Returns False while that archive is still there.
    """
    if not (destination / 'MANIFEST.json').is_file():
        return True
    with upload_directory(output) as fds:
        if fds is None:
            return True
        try:
            os.stat('source.tar.gz', dir_fd=fds[1], follow_symlinks=False)
        except FileNotFoundError:
            return True
        try:
            handle = os.fdopen(os.open(UPLOAD_CLAIM, os.O_RDWR | os.O_NOFOLLOW, dir_fd=fds[1]), 'r+')
        except FileNotFoundError:
            return False
        with handle:
            try:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return False
            try:
                record = json.loads(handle.read())
                if record.get('id') != claim_id:
                    return False
                verify_salvage(destination, record['sha256'])
            except (ValueError, AttributeError, KeyError, TypeError, Held):
                return False
            with contextlib.suppress(FileNotFoundError):
                os.unlink('source.tar.gz', dir_fd=fds[1])
            return True


def sweep_uploads(state):
    """Discard clean pushed uploads of ended runs now; salvage or hold the rest after seven days.

    A salvaged upload's index stays, naming where its files went, and later
    sweeps skip it. Held uploads are listed in salvage-held.json and on stderr.
    A hold that read the archive is recorded in its index with retry_after,
    and sweeps before then list it without rereading. An index another
    sweeper has locked keeps its entry from the previous report.
    """
    indexes = state / 'uploads'
    for staged in indexes.glob('*.tmp'):
        with contextlib.suppress(OSError):
            if time.time() - staged.lstat().st_mtime > 3600:
                staged.unlink()
    report = state / 'salvage-held.json'
    try:
        previous = {entry['id']: entry for entry in json.loads(report.read_text())['uploads']}
    except (OSError, ValueError, KeyError, TypeError):
        previous = {}
    held = []
    for path in sorted(indexes.glob('*.json')):
        try:
            handle = path.open('r')
        except OSError:
            continue
        with handle:
            try:
                try:
                    fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    if path.stem in previous:
                        held.append(previous[path.stem])
                    continue
                index = json.loads(handle.read())
                if index.get('salvaged'):
                    drop_salvaged_archive(Path(index['output']), index['id'], Path(index['salvaged']))
                    continue
                upload = str(Path(index['output']) / 'upload')
                if index.get('retry_after') and time.time() < index['retry_after']:
                    held.append(dict(id=index['id'], upload=upload, reason=index['held'],
                                     retry_after=index['retry_after']))
                    continue
                outcome = sweep_upload(Path(index['output']), index['id'], state / 'salvaged')
                kept = {key: value for key, value in index.items() if key not in ('held', 'retry_after')}
                if outcome == 'gone':
                    path.unlink(missing_ok=True)
                elif outcome and 'held' in outcome:
                    entry = dict(id=index['id'], upload=upload, reason=outcome['held'])
                    if outcome['retry_after']:
                        entry['retry_after'] = outcome['retry_after']
                        save(path, dict(kept, held=outcome['held'], retry_after=outcome['retry_after']))
                    elif kept != index:
                        save(path, kept)
                    held.append(entry)
                    print('boat-offload: kept expired upload %s: %s' % (upload, outcome['held']), file=sys.stderr)
                elif outcome:
                    save(path, dict(kept, **outcome))
            except (OSError, ValueError, KeyError, TypeError, AttributeError):
                continue
    with contextlib.suppress(OSError):
        if held or report.exists():
            save(report, dict(schema='fm-boat-salvage-held.v1', uploads=held))
    try:
        with lock(state / 'salvage-expiry.lock', wait=False) as owner:
            if owner:
                expire_salvages(state)
    except Exception as exc:
        print('boat-offload: salvage expiry skipped: %s' % type(exc).__name__, file=sys.stderr)


SALVAGE_EXPIRE_SECONDS = 14 * 86400
SALVAGE_EXPIRY_EVERY = 3600
SALVAGE_LIST_EVERY = 7 * 86400


def salvage_pushed(manifest, directory):
    """True when the remote default branch, as last fetched, holds everything this salvage saved.

    Every bundled commit must be in it, and its tree must hold each saved file
    at the same mode and content and none of the deleted paths. Any error
    means not covered. A definite negative answer is remembered until that
    branch moves; an error is retried at the next expiry pass.
    """
    repo = Path(manifest['git_dir'])
    try:
        base = pushed_base(repo)
    except (OSError, subprocess.SubprocessError):
        return False
    if base is None:
        return False
    tip = base[1]
    checked = directory / '.pushed-check'
    with contextlib.suppress(OSError):
        if checked.read_text().strip() == tip:
            return False
    covered = definite = False
    try:
        commits = {manifest['source_head'], *((manifest.get('bundle') or {}).get('refs') or {}).values()}
        for commit in commits:
            try:
                git(repo, 'merge-base', '--is-ancestor', commit, tip)
            except subprocess.CalledProcessError as error:
                if error.returncode != 1:
                    raise
                definite = True
                raise
        entries = {}
        names = [entry['path'] for entry in manifest['files']] + list(manifest.get('deleted') or ())
        if names:
            listing = git(repo, '-c', 'core.precomposeunicode=false', '--literal-pathspecs', 'ls-tree', '-z', '--full-tree', tip, '--', *names)
            for line in filter(None, listing.split(b'\0')):
                meta, name = line.split(b'\t', 1)
                mode, _, oid = meta.decode().split()
                entries[os.fsdecode(name)] = (mode, oid)
        object_format = git(repo, 'rev-parse', '--show-object-format').decode().strip()
        covered = not any(name in entries for name in manifest.get('deleted') or ())
        for entry in manifest['files']:
            data = (directory / 'files' / entry['path']).read_bytes()
            blob = hashlib.new(object_format, b'blob %d\0' % len(data))
            blob.update(data)
            if entries.get(entry['path']) != (entry['mode'], blob.hexdigest()):
                covered = False
                break
        definite = True
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError):
        covered = False
    if not covered and definite:
        with contextlib.suppress(OSError):
            checked.write_text(tip + '\n')
    return covered


def salvage_bytes(directory):
    return sum(entry.stat().st_size for entry in directory.rglob('*') if entry.is_file())


def expire_salvages(state):
    """Delete a salvage older than 14 days once a newer salvage of its worktree exists or GitHub holds it.

    Runs at most hourly. Every other old salvage stays, is listed with worktree
    and size in salvage-old.json, and is named on stderr at most once a week.
    """
    root = state / 'salvaged'
    stamp = state / 'salvage-expiry.stamp'
    now = time.time()
    with contextlib.suppress(OSError):
        if now - stamp.stat().st_mtime < SALVAGE_EXPIRY_EVERY:
            return
    if not root.is_dir():
        return
    stamp.touch()
    os.utime(stamp, (now, now))
    parent = os.open(root, DIRECTORY_FLAGS)
    try:
        for leftover in root.glob('.*.expiring'):
            with contextlib.suppress(OSError):
                remove_tree_at(parent, leftover.name)
    finally:
        os.close(parent)
    salvages = []
    for directory in root.iterdir():
        if directory.name.startswith('.') or not directory.is_dir():
            continue
        try:
            manifest = json.loads((directory / 'MANIFEST.json').read_text())
            saved = datetime.datetime.fromisoformat(manifest['saved_at']).timestamp()
        except (OSError, ValueError, KeyError, TypeError):
            continue
        salvages.append((directory, manifest, saved))
    newest = {}
    for directory, manifest, saved in salvages:
        worktree = manifest.get('worktree')
        if isinstance(worktree, str):
            newest[worktree] = max(newest.get(worktree, 0), saved)
    old = []
    for directory, manifest, saved in salvages:
        if now - saved < SALVAGE_EXPIRE_SECONDS:
            continue
        worktree = manifest.get('worktree')
        if not isinstance(worktree, str):
            worktree = None
        size = None
        try:
            done = bool(worktree and newest[worktree] > saved) or salvage_pushed(manifest, directory)
            if done:
                index = state / 'uploads' / (directory.name + '.json')
                try:
                    record = json.loads(index.read_text())
                except (OSError, ValueError):
                    record = None
                if isinstance(record, dict) and not drop_salvaged_archive(
                        Path(record['output']), record['id'], directory):
                    raise Held('its upload archive is still there')
                parent = os.open(root, DIRECTORY_FLAGS)
                try:
                    expiring = '.' + directory.name + '.expiring'
                    os.rename(directory.name, expiring, src_dir_fd=parent, dst_dir_fd=parent)
                    remove_tree_at(parent, expiring)
                finally:
                    os.close(parent)
                with contextlib.suppress(OSError):
                    index.unlink()
                continue
        except Exception:
            pass
        with contextlib.suppress(OSError):
            size = salvage_bytes(directory)
        old.append(dict(id=directory.name, worktree=worktree, bytes=size,
                        saved_at=manifest['saved_at'], source_head=manifest.get('source_head')))
    report = state / 'salvage-old.json'
    listed = state / 'salvage-old.stamp'
    if old or report.exists():
        save(report, dict(schema='fm-boat-salvage-old.v1', salvages=old))
    with contextlib.suppress(OSError):
        if old and now - listed.stat().st_mtime < SALVAGE_LIST_EVERY:
            return
    if old:
        print('boat-offload: %d salvages older than 14 days are not on GitHub; see %s' % (len(old), report),
              file=sys.stderr)
        for entry in old:
            print('boat-offload:   %s %s bytes %s' % (entry['worktree'] or 'unknown worktree',
                                                       'unknown' if entry['bytes'] is None else entry['bytes'],
                                                       entry['id']), file=sys.stderr)
        listed.touch()
        os.utime(listed, (now, now))


@contextlib.contextmanager
def lock(path, wait=True):
    with path.open('a') as handle:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | (0 if wait else fcntl.LOCK_NB))
        except BlockingIOError:
            yield False
            return
        yield True


def relative(name):
    p = PurePosixPath(name)
    if not name or p.is_absolute() or '..' in p.parts or str(p) != name or name == '.':
        raise Failure('paths must be normalized relative paths', 2)
    return p


def excluded(name, artifact=False):
    parts = PurePosixPath(name).parts
    dirs = {'.git', '.ssh', '.aws', '.config', '.boat', '.no-mistakes', '.claude', '.codex',
            'node_modules', '.pnpm-store', '.next', '.turbo', 'secrets',
            'credentials', 'playwright-auth', '.auth'}
    if artifact:
        dirs -= {'.next', '.turbo'}
    return any(part.lower() in dirs or part.lower().startswith('.env') or
               part.lower() in {'.npmrc', '.netrc', '.pypirc', 'api-key',
                                'credentials.json', 'auth.json', 'storage-state.json',
                                'storagestate.json', 'id_rsa', 'id_ed25519'} or
               part.lower().endswith(('.pem', '.key', '.p12', '.pfx')) for part in parts)


SOURCE_ALLOWLIST = {'.npmrc', '.claude/settings.json', '.claude/settings.local.json',
                    '.claude/settings.example.json',
                    '.claude/commands/reimage-dev.md',
                    '.github/tools/jev/vendor/.claude/agents/security-compliance.md',
                    '.github/tools/jev/vendor/.claude/agents/release-engineer.md'}
REVIEWED_TEMPLATES = {
    '.env.example': {},
    'apps/planetgear/.env.example': {
        'COMPANY_NAME': '"Vercel Inc."',
        'SITE_NAME': '"Next.js Commerce"',
        'SHOPIFY_STORE_DOMAIN': '"[your-shopify-store-subdomain].myshopify.com"',
        'MAIL_API_URL': 'https://metaplanet.jp',
        'REQUIRE_SECRET_IN_DEV': 'false',
        'SHOP_BASE_CURRENCY': 'JPY',
        'USE_IN_MEMORY_TRACKER': 'false',
        'VERBOSE_CART_DISCOUNT_DEBUG': 'false',
        'SERVER_LOG_LEVEL': 'INFO',
        'SERVER_LOG_FORMAT': 'human',
        'NEXT_PUBLIC_CLIENT_LOG_ENABLED': 'false',
        'NEXT_PUBLIC_CLIENT_LOG_LEVEL': 'INFO',
        'NEXT_PUBLIC_CLIENT_LOG_FORMAT': 'human',
        'NEXT_PUBLIC_DEBUG_AUTO_LOG': 'false',
        'NEXT_PUBLIC_DEBUG_LOG_INTERVAL': '5000',
    },
}
REVIEWED_TEMPLATE_COMMENTS = {
    'apps/planetgear/.env.example': {
        '# bearer token, which core answers 401. Use the origin directly.',
        '# Debug log API secret (required for POST and GET requests to /api/debug-logs, passed as ?secret=)',
    },
}
# A credential nobody writes by accident: a private-key block, or a key in the
# issued form its provider prints. These say credential whatever surrounds them.
_CREDENTIAL_ISSUED = (
    r"-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY-----|"
    r"\b(?:sk-[A-Za-z0-9_-]{12,}|gh[pousr]_[A-Za-z0-9]{20,}|"
    r"github_pat_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16})")
# A credential by its written shape, which a sentence about credentials can
# wear too. Only the established prose phrases "bearer decisions" and
# "bearer shares" are exempt; short tokens and quoted nouns remain screened.
_CREDENTIAL_SHAPED = (
    r"\bbearer\s+(?!(?:decisions|shares)[.,;:]?(?:\s|$))\S+|"
    r"[a-z][a-z0-9+.-]*://[^/\s:@]+:[^/\s@]+@|" + _CREDENTIAL_ISSUED)
# A credential-looking key being assigned, which is a file's shape rather than
# a credential's. The match starts at the key's own first character, which lets
# one exact exception stand: Git's `Co-authored-by:` trailer is a name, not a
# key, and a file carrying commit messages carries it on nearly every merge.
_CREDENTIAL_KEY = (
    r"(?<![\w.-])(?!co-authored-by[\s:=])"
    r"[\w.-]*(?:auth|token|password|passwd|secret|credential|api[_-]?key|"
    r"access[_-]?key|private[_-]?key)[\w.-]*[\"']?\s*[:=]")
# File content: both, because a file is where a key is set.
CREDENTIAL_CONTENT = re.compile(_CREDENTIAL_KEY + "|" + _CREDENTIAL_SHAPED, re.IGNORECASE)
# Commit prose can name commands such as secrets:scan or quote example URLs.
# Explicit credential assignments and bearer tokens still refuse the upload,
# as do issued credentials, because commits cannot be withheld independently.
CREDENTIAL_COMMIT = re.compile(
    _CREDENTIAL_KEY.replace(r"\s*[:=]", r"\s*=") + "|" +
    r"\bbearer\s+(?!(?:decisions|shares)[.,;:]?(?:\s|$))\S+|" +
    _CREDENTIAL_ISSUED, re.IGNORECASE)


def safe_text(data, pattern):
    """True when <data> is UTF-8 text that <pattern> finds no credential in."""
    try:
        text = data.decode('utf-8')
    except UnicodeDecodeError:
        return False
    return not ('\x00' in text or pattern.search(text))


def safe_allowlisted(name, data):
    if not safe_text(data, CREDENTIAL_CONTENT):
        return False
    return not (name == '.npmrc' and
                re.search(r'auth|token', data.decode('utf-8'), re.IGNORECASE))


def git(root, *args, input=None):
    # Snapshot screening and object packaging must not execute project code via
    # hooks (including reference-transaction hooks on temporary update-ref).
    # This internal helper never commits or pushes worker changes.
    # No user Git aliases, hooks or inherited repository selection.
    env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
    env.update(GIT_NO_LAZY_FETCH='1', GIT_TERMINAL_PROMPT='0')
    result = subprocess.run(['git', '-c', 'core.hooksPath=/dev/null',
                             '-c', 'maintenance.auto=false', '-c', 'gc.auto=0',
                             '-C', str(root), *args], env=env, input=input,
                            capture_output=True, check=True, timeout=120)
    return result.stdout


def symlink_target(name, data, context):
    if not safe_allowlisted(name, data):
        raise Failure(context + 'credential-looking or binary symlink target: ' + name, 2)
    target = data.decode('utf-8')
    depth = len(PurePosixPath(name).parent.parts)
    if not target or target.startswith('/'):
        raise Failure(context + 'unsafe symlink target: ' + name, 2)
    for part in target.split('/'):
        if part == '..':
            if depth == 0:
                raise Failure(context + 'unsafe symlink target: ' + name, 2)
            depth -= 1
        elif part not in ('', '.'):
            depth += 1
    return target


def skip_symlink(name, data, handled_links, context, *, report=True):
    symlink_target(name, data, context)
    if report and name not in handled_links:
        print('boat-offload: skipped in-repo symlink: ' + name, file=sys.stderr)
    handled_links.add(name)


def archived_link(name, links, files, directories):
    """Resolve only through the screened archive namespace, never host paths."""
    pending = [*PurePosixPath(name).parent.parts, *links[name].split('/')]
    resolved = []
    followed = 0
    while pending:
        if str(PurePosixPath(*resolved)) not in directories:
            return False
        part = pending.pop(0)
        if part in ('', '.'):
            continue
        if part == '..':
            if not resolved:
                return False
            resolved.pop()
            continue
        candidate = str(PurePosixPath(*resolved, part))
        if candidate in links:
            followed += 1
            if followed > 40:
                return False
            pending = links[candidate].split('/') + pending
        elif candidate in files or candidate in directories:
            resolved.append(part)
        else:
            return False
    return True


def template_path(name):
    path = relative(name)
    return (path.name in ('.env.example', '.env.template') and
            not excluded(str(path.parent)) and str(path.parent) != '.git')


def safe_template(data, name=''):
    try:
        lines = data.decode('utf-8').splitlines()
    except UnicodeDecodeError:
        return False
    for line in lines:
        if not line.strip() or line.lstrip().startswith('#'):
            if (line.strip() not in REVIEWED_TEMPLATE_COMMENTS.get(name, ()) and
                    not safe_text(line.encode(), CREDENTIAL_CONTENT)):
                return False
            continue
        match = re.fullmatch(r"[ \t]*(?:export[ \t]+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)", line)
        if not match:
            return False
        value = match[2].strip()
        empty = re.fullmatch(r"(?:''|\"\")?[ \t]*(#.*)?", value)
        if empty:
            if not safe_text((empty[1] or '').encode(), CREDENTIAL_CONTENT):
                return False
        elif (REVIEWED_TEMPLATES.get(name, {}).get(match[1]) != value or
              not safe_text(value.encode(), CREDENTIAL_CONTENT)):
            return False
    return b'\x00' not in data


@dataclass(frozen=True)
class HistoryInput:
    source: str
    head_ref: str
    refs: dict
    objects: tuple
    templates: frozenset
    depth: int
    sha256: str


def history_input(path, root, head):
    """Parse the pinned host-side input contract before reading any source URL."""
    try:
        raw = Path(path).read_bytes()
        def unique_keys(pairs):
            result = {}
            for key, item in pairs:
                if key in result:
                    raise ValueError()
                result[key] = item
            return result
        value = json.loads(raw, object_pairs_hook=unique_keys)
        if not isinstance(value, dict) or set(value) != {'schema', 'source', 'head', 'head_ref', 'refs', 'objects',
                          'templates', 'depth'} or value['schema'] != 'fm-boat-history.v1':
            raise ValueError()
        if value['head'] != head:
            raise ValueError()
        source = value['source']
        if not isinstance(source, str) or not source or any(c.isspace() for c in source) or not safe_text(source.encode(), CREDENTIAL_CONTENT):
            raise ValueError()
        if not Path(source).is_absolute():
            url = urlsplit(source)
            if (url.scheme != 'https' or not url.hostname or url.username or url.password
                    or url.query or url.fragment):
                raise ValueError()
        elif str(Path(source).resolve(strict=True)) != source:
            raise ValueError()
        size = len(head)
        def oid(item):
            return isinstance(item, str) and re.fullmatch('[0-9a-f]{%d}' % size, item)
        def ref(item):
            return (isinstance(item, str) and item.startswith('refs/heads/') and
                    git(root, 'check-ref-format', item) == b'')
        if not ref(value['head_ref']) or not isinstance(value['refs'], dict):
            raise ValueError()
        if 'refs/remotes/origin/main' not in value['refs'] or len(value['refs']) > 16:
            raise ValueError()
        for target, pin in value['refs'].items():
            if (not isinstance(pin, dict) or not target.startswith('refs/remotes/origin/') or
                    git(root, 'check-ref-format', target) != b'' or
                    set(pin) != {'ref', 'oid'} or not ref(pin['ref']) or not oid(pin['oid'])):
                raise ValueError()
        objects = value['objects']
        if not isinstance(objects, list) or len(objects) > 64:
            raise ValueError()
        for item in objects:
            if (not isinstance(item, dict) or set(item) != {'commit', 'path', 'oid'} or not oid(item['commit']) or
                    not oid(item['oid'])):
                raise ValueError()
            relative(item['path'])
        templates = value['templates']
        if (not isinstance(templates, list) or len(templates) > 64 or
                any(not template_path(name) for name in templates)):
            raise ValueError()
        if type(value['depth']) is not int or not 1 <= value['depth'] <= 1000:
            raise ValueError()
        return HistoryInput(source, value['head_ref'], value['refs'], tuple(objects),
                            frozenset(templates), value['depth'], hashlib.sha256(raw).hexdigest())
    except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError) as exc:
        raise Failure('invalid history input manifest or checkout HEAD mismatch', 2) from exc


def fetch_history(fetched, root, head, base, depth, inputs):
    if inputs is None:
        git(fetched, '-c', 'protocol.file.allow=always', 'fetch', '--quiet', '--no-tags',
            '--no-write-fetch-head', '--depth=' + str(depth), root.as_uri(), head, base)
        return {'refs/heads/fm-boat-test': head, 'refs/remotes/origin/main': base,
                'refs/heads/fm-boat-ref-' + base: base}
    refs = {'refs/heads/fm-boat-test': {'ref': inputs.head_ref, 'oid': head}, **inputs.refs}
    try:
        # Fetch named refs, then compare their received identities to detect a
        # changed source even when the old pinned objects are still reachable.
        git(fetched, '-c', 'protocol.file.allow=always', 'fetch', '--quiet', '--no-tags',
            '--no-write-fetch-head', '--depth=' + str(inputs.depth), inputs.source,
            *('+' + pin['ref'] + ':' + target for target, pin in refs.items()))
        for target, pin in refs.items():
            if git(fetched, 'rev-parse', '--verify', target + '^{commit}').decode().strip() != pin['oid']:
                raise Failure('history input source ref changed: ' + target, 2)
        snapshots = {'refs/heads/fm-boat-input-' + item['commit']: item['commit']
                     for item in inputs.objects}
        missing = {}
        for target, oid in snapshots.items():
            try:
                git(fetched, 'cat-file', '-e', oid + '^{commit}')
            except subprocess.CalledProcessError:
                missing[target] = oid
        if missing:
            # Fetching an existing tip at depth one would shorten its ancestry.
            git(fetched, '-c', 'protocol.file.allow=always', 'fetch', '--quiet', '--no-tags',
                '--no-write-fetch-head', '--depth=1', inputs.source,
                *('+' + oid + ':' + target for target, oid in missing.items()))
        for target, oid in snapshots.items():
            git(fetched, 'update-ref', target, oid)
        for item in inputs.objects:
            if (git(fetched, 'rev-parse', '--verify', item['commit'] + ':' + item['path'])
                    .decode().strip() != item['oid'] or
                    git(fetched, 'cat-file', '-t', item['oid']).strip() != b'blob'):
                raise Failure('history input object identity mismatch: ' + item['path'], 2)
        refs.update({target: {'oid': oid} for target, oid in snapshots.items()})
        # Clone advertises branch heads, not the source's remote-tracking refs.
        refs.update({'refs/heads/fm-boat-ref-' + pin['oid']: {'oid': pin['oid']}
                     for pin in inputs.refs.values()})
    except subprocess.SubprocessError as exc:
        raise Failure('history input source unavailable or incomplete; no lazy hydration or fallback', 2) from exc
    return {target: pin['oid'] for target, pin in refs.items()}


def history(root, head, depth, destination, key_files, uploaded, handled_links, inputs=None):
    manifest = destination.parent / 'history-exclusions.json'
    exclusions = []
    save(manifest, {'schema': 'fm-boat-exclusions.v1', 'objects': exclusions})
    try:
        base = (inputs.refs['refs/remotes/origin/main']['oid'] if inputs else
                git(root, 'rev-parse', '--verify', 'refs/remotes/origin/main^{commit}').decode().strip())
    except subprocess.CalledProcessError as exc:
        raise Failure('history refused: origin/main commit is unavailable', 2) from exc
    fetched = destination / 'fetched'
    exported = destination / 'exported'
    fetched.mkdir()
    exported.mkdir()
    object_format = git(root, 'rev-parse', '--show-object-format').decode().strip()
    for repo in (fetched, exported):
        git(repo, 'init', '--quiet', '--template=', '--object-format=' + object_format)
    try:
        refs = fetch_history(fetched, root, head, base, depth, inputs)
    except subprocess.SubprocessError as exc:
        raise Failure('history source unavailable or incomplete; no lazy hydration or fallback', 2) from exc
    for target, oid in refs.items():
        git(fetched, 'update-ref', target, oid)
    git(fetched, 'symbolic-ref', 'HEAD', 'refs/heads/fm-boat-test')
    shallow = fetched / '.git/shallow'
    if shallow.exists():
        selected = set(git(fetched, 'rev-list', '--all').splitlines())
        boundaries = []
        for commit in shallow.read_bytes().splitlines():
            headers = git(fetched, 'cat-file', 'commit', commit.decode()).split(b'\n\n', 1)[0]
            parents = [line[7:] for line in headers.splitlines() if line.startswith(b'parent ')]
            # Separate depth-limited tips can already supply each other's parents.
            if any(parent not in selected for parent in parents):
                boundaries.append(commit)
        if boundaries:
            shallow.write_bytes(b'\n'.join(boundaries) + b'\n')
        else:
            shallow.unlink()
    try:
        git(fetched, 'fsck', '--full', '--no-reflogs')
    except subprocess.SubprocessError as exc:
        raise Failure('history closure or merge ancestry incomplete; supply complete source and sufficient depth', 2) from exc
    templates = REVIEWED_TEMPLATES.keys() | (inputs.templates if inputs else frozenset())
    scanned = {}
    withheld = set()
    for commit in git(fetched, 'rev-list', '--all').splitlines():
        if not safe_text(git(fetched, 'cat-file', 'commit', commit.decode()), CREDENTIAL_COMMIT):
            exclusions.append(dict(oid=commit.decode(), path='', commit=commit.decode(), rule='commit-content'))
            save(manifest, {'schema': 'fm-boat-exclusions.v1', 'objects': exclusions})
            raise Failure('history refused: credential-looking or binary commit: ' +
                                       commit.decode(), 2)
        entries = git(fetched, 'ls-tree', '-rz', '--full-tree', commit.decode()).split(b'\0')
        for entry in filter(None, entries):
            meta, name = entry.split(b'\t', 1)
            name = os.fsdecode(name)
            relative(name)
            mode, kind, oid = meta.split()
            if mode == b'120000' and kind == b'blob':
                try:
                    skip_symlink(name, git(fetched, 'cat-file', 'blob', oid.decode()),
                                 handled_links, 'history refused: ')
                except Failure as exc:
                    exclusions.append(dict(oid=oid.decode(), path=name, commit=commit.decode(), rule='symlink-target'))
                    save(manifest, {'schema': 'fm-boat-exclusions.v1', 'objects': exclusions})
                    raise Failure(str(exc), exc.code) from exc
                # The pack retains screened target text, never dereferenced content.
                continue
            # Never rewrite a selected tree to hide a refused object.
            rule = ('configured-key' if (root / name).resolve() in key_files else
                    'excluded-path' if excluded(name) and name not in SOURCE_ALLOWLIST and name not in templates else
                    'unsupported-object' if kind != b'blob' or mode not in (b'100644', b'100755') else None)
            if rule:
                withheld.add(oid)
                exclusions.append(dict(oid=oid.decode(), path=name, commit=commit.decode(), rule=rule))
                continue
            # Bytes the source archive already carries leave this machine anyway.
            if oid in uploaded and name not in templates:
                continue
            # .npmrc has an additional content rule, even for a reused blob.
            scan_key = (oid, name)
            if scan_key not in scanned:
                data = git(fetched, 'cat-file', 'blob', oid.decode())
                scanned[scan_key] = (safe_template(data, name) if name in templates else
                                     safe_allowlisted(name, data))
            if not scanned[scan_key]:
                withheld.add(oid)
                exclusions.append(dict(oid=oid.decode(), path=name, commit=commit.decode(),
                                       rule='template-content' if name in templates else 'credential-or-binary'))
    save(manifest, {'schema': 'fm-boat-exclusions.v1', 'objects': exclusions})
    if withheld:
        raise Failure('history closure incomplete: %d excluded object(s); see history-exclusions.json; first path: %s' %
                      (len(withheld), exclusions[0]['path']), 2)
    try:
        merge_bases = git(fetched, 'merge-base', '--all', head, base).decode().splitlines()
        if shallow.exists():
            divergent = set(git(fetched, 'rev-list', head, base, '--not', *merge_bases).splitlines())
            if divergent.intersection(shallow.read_bytes().splitlines()):
                raise Failure('history merge ancestry incomplete; increase depth or supply complete source', 2)
    except subprocess.SubprocessError as exc:
        raise Failure('history merge ancestry incomplete; increase depth or supply complete source', 2) from exc
    objects = set(git(fetched, 'rev-list', '--objects', '--no-object-names', '--all').splitlines())
    # Explicit object IDs avoid exporting any extra objects the transport may
    # have sent. pack-objects without --revs never follows shallow parents.
    git(fetched, 'pack-objects', str(exported / '.git/objects/pack/screened'),
        input=b'\n'.join(sorted(objects)) + b'\n')
    if (fetched / '.git/shallow').exists():
        shutil.copyfile(fetched / '.git/shallow', exported / '.git/shallow')
    for target, oid in refs.items():
        git(exported, 'update-ref', target, oid)
    git(exported, 'symbolic-ref', 'HEAD', 'refs/heads/fm-boat-test')
    git(exported, 'read-tree', head)
    try:
        git(exported, 'fsck', '--full', '--no-reflogs')
    except subprocess.SubprocessError as exc:
        raise Failure('history exported object closure incomplete', 2) from exc
    shutil.rmtree(exported / '.git/logs', ignore_errors=True)
    return exported / '.git'


def source(root, inputs, archive, key_files, history_depth=None, history_manifest=None, *,
           tree=None, verify=False):
    head = git(root, 'rev-parse', 'HEAD').decode().strip()
    context = history_input(history_manifest, root, head) if history_manifest else None
    templates = REVIEWED_TEMPLATES.keys() | (context.templates if context else frozenset())
    if context:
        history_depth = context.depth
    entries = git(root, 'ls-tree', '-rz', '--full-tree', 'HEAD').split(b'\0')
    tracked = {entry.split(b'\t', 1)[1] for entry in filter(None, entries)}
    # Keep HEAD's working-tree semantics while admitting new index paths.
    for entry in filter(None, git(root, 'ls-files', '--stage', '-z').split(b'\0')):
        meta, name = entry.split(b'\t', 1)
        mode, oid, stage = meta.split()
        if name not in tracked and stage == b'0':
            entries.append(mode + b' blob ' + oid + b'\t' + name)
    names = []
    links = {}
    handled_links = set()
    for entry in filter(None, entries):
        meta, name = entry.split(b'\t', 1)
        name = os.fsdecode(name)
        mode, kind, oid = meta.split()
        if mode == b'120000' and kind == b'blob':
            relative(name)
            path = root / name
            for parent in path.parents:
                if parent == root:
                    break
                if parent.is_symlink():
                    raise Failure('source symlink refused: ' + name, 2)
            data = (os.fsencode(os.readlink(path)) if path.is_symlink() else
                    git(root, 'cat-file', 'blob', oid.decode()))
            target = symlink_target(name, data, 'source refused: ')
            if path.is_symlink() and (not excluded(name) or name in SOURCE_ALLOWLIST or
                                      name == '.claude/skills'):
                links[name] = target
            else:
                skip_symlink(name, data, handled_links, 'source refused: ', report=not verify)
            continue
        if (excluded(name) and name not in SOURCE_ALLOWLIST and name not in templates) or (root / name).resolve() in key_files:
            continue
        if meta.split()[0] not in (b'100644', b'100755'):
            raise Failure('source contains unsupported symlink or submodule: ' + name, 2)
        names.append(name)
    for name in inputs:
        relative(name)
        if (excluded(name) and name not in SOURCE_ALLOWLIST and name not in templates) or (root / name).resolve() in key_files:
            raise Failure('extra input is a credential/cache path: ' + name, 2)
        if not (root / name).exists():
            raise Failure('extra input missing: ' + name, 2)
        names.append(name)
    object_format = (None if history_depth is None else
                     git(root, 'rev-parse', '--show-object-format').decode().strip())
    try:
        history_result = archive_source(
            root, names, links, archive, history_depth, key_files, head, object_format, handled_links, context,
            tree, verify)
    except BaseException:
        archive.unlink(missing_ok=True)
        raise
    return head, None if verify else hashlib.sha256(archive.read_bytes()).hexdigest(), history_result


class _Hashing:
    def __init__(self, handle, digest):
        self.handle = handle
        self.digest = digest

    def read(self, size=-1):
        chunk = self.handle.read(size)
        self.digest.update(chunk)
        return chunk


class TreeWriter:
    def __init__(self, digest, destination):
        self.digest = digest
        self.destination = destination
        self.position = 0

    def write(self, data):
        self.digest.update(data)
        self.position += len(data)
        if self.destination is not None:
            self.destination.write(data)
        return len(data)

    def tell(self):
        return self.position


def archive_source(root, names, links, archive, history_depth, key_files, head, object_format, handled_links,
                   context, tree, verify):
    uploaded = set()
    refused = []
    history_result = {'history': 'synthetic'}
    templates = REVIEWED_TEMPLATES.keys() | (context.templates if context else frozenset())
    if context:
        history_result['history_input'] = dict(sha256=context.sha256, source=context.source,
                                               head=head, head_ref=context.head_ref,
                                               refs=context.refs, objects=context.objects,
                                               templates=sorted(templates), depth=context.depth)
    with contextlib.ExitStack() as stack:
        if tree is None:
            output = stack.enter_context(tarfile.open(archive, 'w:gz', dereference=True))
        else:
            compressed = None if verify else stack.enter_context(gzip.open(archive, 'wb', compresslevel=9))
            output = stack.enter_context(tarfile.open(mode='w', fileobj=TreeWriter(tree, compressed),
                                                      dereference=True))
        for name in sorted(set(names)):
            relative(name)
            path = root / name
            # Deleted tracked files remain deleted. Reject any symlink component.
            for parent in (path, *path.parents):
                if parent == root:
                    break
                if parent.is_symlink():
                    raise Failure('source symlink refused: ' + name, 2)
            if not path.exists():
                continue
            if not path.is_file():
                raise Failure('source input must be a regular file: ' + name, 2)
            if name in SOURCE_ALLOWLIST or name in templates:
                data = path.read_bytes()
                if name in templates and not safe_template(data, name):
                    blob = git(root, 'hash-object', '--stdin', input=data).decode().strip()
                    committed = git(root, 'ls-tree', head, '--', name).split()
                    refused.append(dict(oid=blob, path=name, rule='template-content',
                                        commit=head if committed[2:3] == [blob.encode()] else ''))
                    save(archive.parent / 'history-exclusions.json',
                         {'schema': 'fm-boat-exclusions.v1', 'objects': refused})
                    if history_depth is not None:
                        raise Failure('history input template refused: ' + name, 2)
                    if not verify:
                        print('boat-offload: excluded screened template that failed review: ' + name,
                              file=sys.stderr)
                    continue
                if name not in templates and not safe_allowlisted(name, data):
                    if not verify:
                        print('boat-offload: excluded allowlisted file with credential-looking content: ' +
                              name, file=sys.stderr)
                    continue
                info = output.gettarinfo(path, arcname=name)
                info.size = len(data)
                output.addfile(info, io.BytesIO(data))
                if history_depth is not None:
                    digest = hashlib.new(object_format, b'blob %d\0' % info.size)
                    digest.update(data)
                    uploaded.add(digest.hexdigest().encode())
            elif history_depth is None:
                output.add(path, arcname=name, recursive=False)
            else:
                info = output.gettarinfo(path, arcname=name)
                digest = hashlib.new(object_format, b'blob %d\0' % info.size)
                with path.open('rb') as handle:
                    output.addfile(info, _Hashing(handle, digest))
                uploaded.add(digest.hexdigest().encode())
        files = set(output.getnames())
        admitted = links
        while True:
            directories = {str(parent) for name in files | admitted.keys()
                           for parent in PurePosixPath(name).parents}
            kept = {name: target for name, target in admitted.items()
                    if archived_link(name, admitted, files, directories)}
            if kept == admitted:
                break
            admitted = kept
        for name, target in sorted(links.items()):
            if name not in admitted:
                skip_symlink(name, target.encode('utf-8'), handled_links, 'source refused: ', report=not verify)
                continue
            info = tarfile.TarInfo(name)
            info.type = tarfile.SYMTYPE
            info.mode = 0o777
            info.linkname = target
            output.addfile(info)
            # History may retain this target blob too; it was not skipped here.
            handled_links.add(name)
        if history_depth is not None:
            scratch = stack.enter_context(tempfile.TemporaryDirectory(dir=archive.parent, prefix='history-'))
            history_git = history(root, head, history_depth, Path(scratch), key_files, uploaded, handled_links, context)
            output.add(history_git, arcname='.git')
            history_result['history'] = 'screened'
    return history_result


def default_key_file():
    return (Path.home() / '.config/boat/api-key').resolve()


def upstash_key_file():
    return (Path.home() / '.config/upstash/box-api-key').resolve()


@dataclass(frozen=True)
class Account:
    key_file: Path
    live_cap: int = 2
    pending_cap: int = 2
    daily_cap: int = 75
    environment: str = ''
    cleanup_confirmation: str = 'deletion'
    types: tuple[str, ...] = ('default',)
    paid_daily_usd: Decimal | None = None
    org: str = ''

    def daily_path(self, state):
        if self.key_file == default_key_file():
            return state / 'daily.json'
        identity = hashlib.sha256(os.fsencode(self.key_file)).hexdigest()
        return state / ('daily-' + identity + '.json')


def accounts(home):
    config = home / 'config/boat-keys'
    if not config.exists():
        if config.is_symlink():
            raise Failure('Boat account configuration unavailable', 2)
        return [Account(default_key_file())]
    parsed = []
    try:
        for line in config.read_text().splitlines():
            fields = shlex.split(line, comments=True)
            if not fields:
                continue
            key_file = Path(fields[0]).expanduser()
            if not key_file.is_absolute():
                raise ValueError('relative key path')
            options = {}
            for field in fields[1:]:
                name, value = field.split('=', 1)
                if name not in ('live_cap', 'pending_cap', 'daily_cap', 'paid_daily_usd',
                                'environment', 'cleanup_confirmation', 'types', 'org') or name in options:
                    raise ValueError('invalid cap field')
                if name.endswith('_cap'):
                    value = int(value)
                    if value < 1:
                        raise ValueError('invalid cap')
                elif name == 'paid_daily_usd':
                    try:
                        value = Decimal(value)
                    except InvalidOperation:
                        raise ValueError('invalid paid daily cap') from None
                    if not value.is_finite() or value <= 0:
                        raise ValueError('invalid paid daily cap')
                elif name == 'types':
                    value = tuple(value.split(','))
                    if len(set(value)) != len(value) or any(t not in MACHINE_TYPES for t in value):
                        raise ValueError('invalid machine types')
                elif name == 'org' and not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]{0,63}', value):
                    raise ValueError('invalid org label')
                elif not value or (name == 'cleanup_confirmation' and value not in ('deletion', 'list')):
                    raise ValueError('invalid account option')
                options[name] = value
            account = Account(key_file.resolve(), **options)
            if any(a.key_file == account.key_file for a in parsed):
                raise ValueError('duplicate key path')
            if account.org and any(a.org == account.org for a in parsed):
                raise ValueError('duplicate org label')
            parsed.append(account)
        if not parsed:
            raise ValueError('empty account list')
    except (OSError, ValueError) as exc:
        raise Failure('invalid Boat account configuration', 2) from exc
    return parsed


def exec_frames(payload, require_output=False):
    """Decode one Boat exec response, refusing any that cannot be exactly one command's result.

    Boat prints one JSON object per line on stdout. A streamed response counts the
    bytes of each stream in nextOffset and repeats the totals in its final exit frame.
    """
    frames = []
    for line in payload.splitlines():
        if not line.strip():
            continue
        try:
            frame = json.loads(line)
        except ValueError as exc:
            raise Failure('Boat command response is not JSON') from exc
        if not isinstance(frame, dict):
            raise Failure('Boat command response is not a JSON object')
        if 'type' in frame and frame['type'] not in ('started', 'attached', 'stdout', 'stderr', 'exit'):
            raise Failure('Boat command response has an unknown frame type')
        if 'exitCode' in frame:
            default_output = None if require_output and 'type' not in frame else ''
            if type(frame['exitCode']) is not int or any(
                    not isinstance(frame.get(name, default_output), str) for name in ('stdout', 'stderr')):
                raise Failure('Boat command response has an invalid result')
        if type(frame.get('processId', 0)) not in (int, str):
            raise Failure('Boat command response has an invalid process')
        frames.append(frame)
    ends = [index for index, frame in enumerate(frames) if 'exitCode' in frame]
    if len(ends) > 1 or ends and ends[0] != len(frames) - 1:
        raise Failure('Boat command response has more than one result')
    if len({frame['processId'] for frame in frames if 'processId' in frame}) > 1:
        raise Failure('Boat command response mixes processes')
    received = {'stdout': 0, 'stderr': 0}
    streamed = any(frame.get('type') in ('stdout', 'stderr', 'exit') for frame in frames)
    for frame in frames:
        name = frame.get('type')
        if name in received:
            if not isinstance(frame.get('data'), str):
                raise Failure('Boat command response has a frame without data')
            size = len(frame['data'].encode())
            minimum = size - 2 * frame['data'].count('\ufffd')
            offset = frame.get('nextOffset')
            if type(offset) is not int or not minimum <= offset - received[name] <= size:
                raise Failure('Boat command response lost part of its output')
            received[name] = offset
        elif 'exitCode' in frame and streamed:
            for name, count in received.items():
                offset = frame.get(name + 'Offset')
                if type(offset) is not int or offset != count:
                    raise Failure('Boat command response lost part of its output')
    return frames


class Boat:
    def __init__(self, state, cli_home, account):
        self.account = account
        self.state = state
        self.cli_home = cli_home
        self.binary = os.environ.get('FM_BOAT_BIN', 'boat')

    def call(self, *args, timeout=90, raw=False, capture_path=None):
        global ACTIVE_CHILD
        try:
            key = self.account.key_file.read_text().strip()
            if not key:
                raise ValueError('empty key')
        except (OSError, ValueError) as exc:
            raise Failure('Boat key unavailable', 69) from exc
        env = {'PATH': os.environ.get('PATH', '/usr/bin:/bin'),
               'HOME': str(self.cli_home),
               'XDG_CONFIG_HOME': str(self.cli_home / '.config'),
               'BOAT_NO_UPDATE': '1', 'BOAT_API_KEY': key}
        process = None
        out = err = b''
        try:
            process = subprocess.Popen([self.binary, *args], env=env, stdin=subprocess.DEVNULL,
                                       stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                       start_new_session=True)
            ACTIVE_CHILD = process
            out, err = process.communicate(timeout=max(1, timeout))
            if process.returncode:
                # CLI errors can contain credentials or terminal control data.
                detail = redact(scrubbed_streams(err or out).decode(errors='replace').replace(key, '[REDACTED]'))[-2000:]
                raise Failure('Boat request failed: ' + args[0] + ' ' + repr(detail))
            if key.encode() in out or key.encode() in err:
                raise Failure('Boat response contained credential material')
            if not raw and JOB_SECRET and JOB_SECRET.encode() in out + err:
                raise Failure('Boat response contained credential material')
            if raw:
                return out
            if args[0] == 'new':
                frames = [json.loads(line) for line in out.splitlines() if line.strip()]
                return next(frame for frame in reversed(frames) if frame.get('event') == 'ready')
            return json.loads(out)
        except subprocess.TimeoutExpired as exc:
            raise Failure('Boat request unavailable: ' + args[0] +
                          f' (timeout; {type(exc).__name__}; limit={timeout}s)') from exc
        except OSError as exc:
            raise Failure('Boat request unavailable: ' + args[0] +
                          f' (OS error; {type(exc).__name__}; errno={exc.errno})') from exc
        except (ValueError, StopIteration) as exc:
            raise Failure('Boat request unavailable: ' + args[0] +
                          f' (bad response; {type(exc).__name__})') from exc
        finally:
            if process is not None and process.poll() is None:
                with contextlib.suppress(ProcessLookupError, PermissionError):
                    os.killpg(process.pid, signal.SIGKILL)
                out, err = process.communicate()
            ACTIVE_CHILD = None
            if capture_path is not None:
                redacted = [redact_bytes(scrubbed_streams(part).replace(key.encode(), b'[REDACTED]'))
                            for part in (out, err)]
                capture_path.write_bytes(b''.join(redacted))
                if redacted[1]:
                    capture_path.with_name('boat-cli.log').write_bytes(redacted[1])
                    # repr keeps terminal control data out of the caller's terminal.
                    print('boat-offload: Boat CLI stderr: ' +
                          repr(redacted[1].decode(errors='replace').strip()[-2000:]), file=sys.stderr, flush=True)

    def listing(self):
        data = self.call('list', '--all', '--json')
        if not isinstance(data.get('sandboxes'), list) or data.get('pageInfo', {}).get('hasMore') is not False:
            raise Failure('Boat listing incomplete; refusing to infer absence')
        return data['sandboxes']

    def upload(self, vm, upload, timeout):
        self.command(vm, ['mkdir', '-p', REMOTE_ROOT])
        try:
            self.call('scp', str(upload / 'source.tar.gz'), vm + ':' + REMOTE_ROOT + '/source.tar.gz',
                      timeout=timeout, raw=True)
        except Failure as exc:
            if isinstance(exc.__cause__, subprocess.TimeoutExpired):
                raise UploadTimedOut(str(exc), exc.code) from exc
            raise

    def download(self, vm, remote, destination):
        self.call('scp', vm + ':' + remote, str(destination), raw=True, timeout=180)

    def command(self, vm, argv, remote_timeout=60, timeout=90, capture_path=None):
        # Boat automatically emits JSON when stdout is captured. Blocking exec
        # returns stdout/stderr fields; streaming exec returns typed JSONL frames.
        args = [vm, '--timeout', str(remote_timeout)]
        if capture_path is not None:
            args.append('--stream')
        payload = self.call('exec', *args, '--', *argv, timeout=timeout, raw=True,
                            capture_path=capture_path)
        frames = exec_frames(payload, require_output=capture_path is not None)
        if JOB_SECRET and JOB_SECRET.encode() in payload:
            print('boat-offload: output contained the secret and was scrubbed', file=sys.stderr)
        streams = {'stdout': bytearray(), 'stderr': bytearray()}
        terminal = None
        for frame in frames:
            if frame.get('type') in ('stdout', 'stderr'):
                streams[frame['type']].extend(frame['data'].encode())
            elif 'exitCode' in frame:
                terminal = frame
                for name in streams:
                    streams[name].extend(frame.get(name, '').encode())
        streams = {name: bytearray(redact_bytes(data)) for name, data in streams.items()}
        if capture_path is not None:
            capture_path.write_bytes(b''.join(streams[name] for name in ('stdout', 'stderr')))
        sys.stderr.buffer.write(streams['stderr'])
        sys.stderr.buffer.flush()
        if terminal is not None and type(terminal.get('exitCode')) is int and terminal['exitCode'] != 0 and not any(
                terminal.get(field) for field in ('stdoutTruncated', 'stderrTruncated',
                                                  'timedOut', 'launcherFailed', 'oomKilled')):
            raise RemoteCommandFailed('Boat command failed')
        if terminal is None or terminal.get('exitCode') != 0 or any(
                terminal.get(field) for field in ('stdoutTruncated', 'stderrTruncated', 'signal',
                                                  'timedOut', 'launcherFailed', 'oomKilled')):
            raise Failure('Boat command result missing, failed or truncated')
        return bytes(streams['stdout'])

    def cleanup(self, job, record):
        if job['cleanup'] == 'deleted':
            return
        if not job.get('create_started'):
            job['cleanup'] = 'deleted'
            save(record, job)
            return
        if job.get('key_fingerprint'):
            try:
                matches = hashlib.sha256(self.account.key_file.read_bytes()).hexdigest() == job['key_fingerprint']
            except OSError:
                matches = False
            if not matches:
                raise Failure('recorded Boat key changed; cleanup cannot identify account', 70)
        confirmation = job.get('cleanup_confirmation', 'deletion')
        if confirmation not in ('deletion', 'list'):
            raise Failure('invalid recorded cleanup confirmation', 70)
        matches = [vm for vm in self.listing() if vm.get('name') == job['name']]
        if not job.get('vm_id') and len(matches) == 1:
            job['vm_id'] = matches[0]['id']
            save(record, job)
        if len(matches) > 1:
            raise Failure('ambiguous VM name; retained for reap', 70)
        vm_id = job.get('vm_id')
        if vm_id and not re.fullmatch(r'bx_[a-zA-Z0-9]+', vm_id):
            raise Failure('invalid recorded VM id', 70)
        if (vm_id and not job.get('deletion_id') and
                any(vm.get('id') == vm_id for vm in self.listing())):
            deleted = self.call('delete', vm_id, '--yes', '--json', timeout=180)
            # CLI emits a deletion operation object (confirmed by live proof).
            operation = deleted.get('operation', deleted)
            job['deletion_id'] = operation.get('id') or deleted.get('operationId')
            save(record, job)
        if job.get('deletion_id') and confirmation == 'deletion':
            deadline = time.monotonic() + 120
            while True:
                data = self.call('deletion', 'status', job['deletion_id'], '--json')
                operation = data.get('operation', data)
                if operation.get('status') == 'completed':
                    break
                if time.monotonic() >= deadline:
                    raise Failure('deletion not completed; retained for reap', 70)
                time.sleep(2)
        deadline = time.monotonic() + 120
        while vm_id and any(vm.get('id') == vm_id for vm in self.listing()):
            if confirmation != 'list' or time.monotonic() >= deadline:
                raise Failure('VM still listed; retained for reap', 70)
            time.sleep(2)
        # A create that lost its response can appear after the first list. Keep
        # its reservation until the TTL elapses, even if presently absent.
        if not vm_id and job.get('create_started') and time.time() < job['expires']:
            raise Failure('create outcome unknown; retain until TTL and reap', 70)
        job['cleanup'] = 'deleted'
        save(record, job)


class Upstash:
    """Optional official SDK transport for free small ephemeral boxes."""

    base_url = 'https://us-east-1.box.upstash.com'

    def __init__(self, state, key_file):
        self.state = state
        self.key_file = key_file
        self.box = None

    def credentials(self):
        try:
            if stat.S_IMODE(self.key_file.stat().st_mode) != 0o600:
                raise ValueError('key permissions')
            key = self.key_file.read_text().strip()
            if not key:
                raise ValueError('empty key')
            return key
        except (OSError, ValueError) as exc:
            raise Failure('Upstash key unavailable or not mode 0600', 69) from exc

    def sdk(self):
        try:
            from upstash_box import Box, EphemeralBox, __version__
        except ImportError as exc:
            raise Failure('Upstash unavailable: install optional upstash-box==0.4.0', 69) from exc
        if __version__ != '0.4.0':
            raise Failure('Upstash requires the validated optional upstash-box==0.4.0', 69)
        return Box, EphemeralBox

    def options(self, timeout=90):
        return dict(api_key=self.credentials(), base_url=self.base_url,
                    timeout=timeout * 1000, debug=False)

    def request(self, operation, function, *args, **kwargs):
        try:
            return function(*args, **kwargs)
        except Exception as exc:
            # SDK exceptions may include response bodies or authentication data.
            status = getattr(exc, 'status_code', None)
            detail = ' HTTP ' + str(status) if type(status) is int else ''
            message = 'Upstash ' + operation + ' failed' + detail + ' (' + type(exc).__name__ + ')'
            if (operation == 'upload' and type(status) is int and
                    status in (400, 401, 402, 403, 404, 413, 415, 422, 429)):
                raise UploadRejected(message, 75 if status in (402, 429) else 69) from exc
            raise Failure(message,
                          75 if status in (402, 429) else
                          69 if status in (401, 403) else 74) from exc

    def listing(self):
        Box, _ = self.sdk()
        data = self.request('list', Box.list, **self.options())
        if not isinstance(data, list):
            raise Failure('Upstash listing incomplete; refusing to infer absence')
        try:
            items = [item.model_dump() for item in data]
        except (AttributeError, TypeError, ValueError) as exc:
            raise Failure('invalid Upstash listing') from exc
        if any(not isinstance(item.get('id'), str) for item in items):
            raise Failure('Upstash listing missing box identity')
        return [item for item in items if item.get('status') != 'deleted']

    def admit(self, job, record, args, upload_bytes):
        if args.type != 'default' or args.swap_gib:
            raise Failure('Upstash free small is incompatible with requested type or swap', 69)
        if upload_bytes > 100_000_000:
            raise Failure('Upstash source archive exceeds the 100 MB admission limit', 69)
        Box, EphemeralBox = self.sdk()
        with lock(self.state / 'admission.lock'):
            try:
                options = self.options()
                environment = self.request('account environment', Box.list_env, **options)
                if not isinstance(environment, dict) or environment:
                    raise Failure('Upstash requires an empty account environment', 69)
                live = self.listing()
            except Failure as exc:
                raise Failure(str(exc), 69) from exc
            pending = [json.loads(p.read_text()) for p in (self.state / 'jobs').glob('*.json')]
            live_ids = {item['id'] for item in live}
            reserved = sum(p.get('provider') == 'upstash' and p.get('cleanup') != 'deleted'
                           and p.get('account_key_file') == str(self.key_file)
                           and p.get('vm_id') not in live_ids for p in pending)
            if len(live) + reserved >= 10:
                raise Failure('Upstash free concurrent box cap reached', 75)
            # This is a worst-case local reservation, not observed account usage.
            # Never refund early deletion: creation, transfers and other clients
            # make measured command wall time an unsafe quota oracle.
            job['expires'] = time.time() + job['ttl'] + 180
            month = datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m')
            end_month = datetime.datetime.fromtimestamp(
                job['expires'], datetime.timezone.utc).strftime('%Y-%m')
            if end_month != month:
                raise Failure('Upstash local CPU reservation would cross a UTC month', 75)
            identity = hashlib.sha256(os.fsencode(self.key_file)).hexdigest()
            budget_path = self.state / ('upstash-monthly-' + identity + '.json')
            budget = json.loads(budget_path.read_text()) if budget_path.exists() else {}
            used = budget.get('reserved_cpu_seconds', 0) if budget.get('month') == month else 0
            reservation = 2 * (job['ttl'] + 180)
            if type(used) is not int or used < 0:
                raise Failure('invalid Upstash local monthly reservation', 69)
            if used + reservation > 5 * 3600:
                raise Failure('Upstash local free monthly CPU reservation exhausted', 75)
            save(budget_path, dict(month=month, reserved_cpu_seconds=used + reservation))
            job.update(provider='upstash', account_key_file=str(self.key_file),
                       create_started=True, reserved_cpu_seconds=reservation)
            save(record, job)
            try:
                self.box = self.request(
                    'create', EphemeralBox.create, runtime='node', size='small',
                    ttl=job['ttl'], name=job['name'], labels=[job['name'][-20:]], env={},
                    **self.options(timeout=180))
            except Failure as exc:
                if exc.code in (69, 75):
                    save(budget_path, dict(month=month, reserved_cpu_seconds=used))
                    job['create_started'] = False
                    job['reserved_cpu_seconds'] = 0
                    save(record, job)
                raise
            if (not isinstance(self.box.id, str) or
                    not re.fullmatch(r'[a-zA-Z0-9][a-zA-Z0-9_-]{0,127}', self.box.id)):
                raise Failure('Upstash create returned no valid box id')
            job['vm_id'] = self.box.id
            save(record, job)

    def connect(self, vm, timeout=90):
        Box, _ = self.sdk()
        return self.request('connect', Box.get, vm, **self.options(timeout))

    def upload(self, vm, upload, timeout):
        deadline = time.monotonic() + timeout

        def remaining():
            seconds = int(deadline - time.monotonic())
            if seconds < 1:
                raise Failure('Upstash upload deadline exceeded')
            return seconds

        with self.connect(vm, remaining()) as box:
            paths = str(PurePosixPath(REMOTE_ROOT).parent) + ' ' + REMOTE_ROOT
            prepare = ('if [ "$(id -u)" = 0 ]; then install -d -m 700 ' + paths +
                       '; else sudo -n install -d -m 700 -o "$(id -u)" -g "$(id -g)" ' +
                       paths + '; fi')
            prepared = self.request('prepare canonical source root', box.exec.command, prepare)
            if prepared.exit_code != 0:
                raise Failure('Upstash cannot prepare canonical /home/user/fm-job '
                              '(exit ' + str(prepared.exit_code) + ')')
        paths = []
        # The service rejected even 16 MiB despite advertising 100 MB per file.
        # Keep each request below the empirically productive 9.4 MB transfer.
        with tempfile.TemporaryDirectory(dir=upload, prefix='upstash-parts-') as scratch:
            part = Path(scratch) / 'source.part'
            with (upload / 'source.tar.gz').open('rb') as source_file:
                for index, data in enumerate(iter(lambda: source_file.read(8 * 1024 * 1024), b'')):
                    part.write_bytes(data)
                    remote = REMOTE_ROOT + '/source.part-%06d' % index
                    with self.connect(vm, remaining()) as box:
                        self.request('upload', box.files.upload,
                                     [dict(path=str(part), destination=remote)])
                    paths.append(remote)
            seconds = remaining()
            self.command(vm, ['bash', '-c', 'cat -- ' + shlex.join(paths) + ' > ' +
                              REMOTE_ROOT + '/source.tar.gz && rm -- ' + shlex.join(paths)],
                         remote_timeout=min(60, seconds), timeout=seconds)

    def read(self, box, path):
        encoded = self.request('read', box.files.read, path, encoding='base64')
        try:
            data = base64.b64decode(encoded, validate=True)
        except (ValueError, TypeError) as exc:
            raise Failure('Upstash returned invalid file encoding') from exc
        metadata = self.request('stat', box.files.stat, path)
        if type(metadata.size) is not int or metadata.size != len(data):
            raise Failure('Upstash file result missing or truncated')
        if self.credentials().encode() in data:
            raise Failure('Upstash response contained credential material')
        return data

    def download(self, vm, remote, destination):
        with self.connect(vm, 180) as box:
            destination.write_bytes(self.read(box, remote))

    def command(self, vm, argv, remote_timeout=60, timeout=90, capture_path=None):
        prefix = REMOTE_ROOT + '/transport-' + uuid.uuid4().hex
        script = (shlex.join(argv) + ' >' + prefix + '.out 2>' + prefix + '.err; '
                  'rc=$?; printf "%s" "$rc" >' + prefix + '.exit')
        with self.connect(vm, timeout) as box:
            self.request('exec', box.exec.command,
                         'timeout -k 15 ' + str(remote_timeout) + ' sh -c ' + shlex.quote(script))
            stdout = self.read(box, prefix + '.out')
            stderr = self.read(box, prefix + '.err')
            if capture_path is not None:
                capture_path.write_bytes(stdout + stderr)
            status = self.read(box, prefix + '.exit')
        sys.stderr.buffer.write(stderr)
        sys.stderr.buffer.flush()
        if status != b'0':
            raise Failure('Upstash command result missing, failed or timed out')
        return stdout

    def cleanup(self, job, record):
        if job['cleanup'] == 'deleted':
            return
        if not job.get('create_started'):
            job['cleanup'] = 'deleted'
            save(record, job)
            return
        live = self.listing()
        matches = [item for item in live if item.get('name') == job['name']
                   and job['name'][-20:] in (item.get('labels') or [])]
        if len(matches) > 1:
            raise Failure('ambiguous Upstash box name; retained for reap', 70)
        if not job.get('vm_id') and matches:
            job['vm_id'] = matches[0]['id']
            save(record, job)
        vm = job.get('vm_id')
        if vm and not re.fullmatch(r'[a-zA-Z0-9][a-zA-Z0-9_-]{0,127}', vm):
            raise Failure('invalid recorded Upstash box id', 70)
        if vm and any(item['id'] == vm for item in live):
            with self.connect(vm, 180) as box:
                self.request('delete', box.delete)
            if any(item['id'] == vm for item in self.listing()):
                raise Failure('Upstash box still listed; retained for reap', 70)
        if not vm and time.time() < job['expires']:
            raise Failure('Upstash create outcome unknown; retain until TTL and reap', 70)
        if self.box is not None:
            self.box.close()
        job['cleanup'] = 'deleted'
        save(record, job)


def recorded_paid_usd(daily, today):
    if daily.get('date') != today or 'paid_usd' not in daily:
        return Decimal(0)
    raw = daily['paid_usd']
    if isinstance(raw, bool) or not isinstance(raw, (int, float, str)):
        raise Failure('invalid recorded paid spend', 69)
    try:
        paid = Decimal(str(raw))
    except InvalidOperation:
        raise Failure('invalid recorded paid spend', 69) from None
    if not paid.is_finite() or paid < 0:
        raise Failure('invalid recorded paid spend', 69)
    return paid


def payable_start_price(raw):
    if isinstance(raw, bool) or not isinstance(raw, (int, float)):
        return None
    if not math.isfinite(raw) or raw <= 0:
        return None
    return Decimal(str(raw))


TEAM_FIELDS = ('team_baseline_usd', 'team_usd', 'team_cap_usd')


def team_dollars(raw, kinds):
    if isinstance(raw, bool) or not isinstance(raw, kinds):
        return None
    try:
        value = Decimal(str(raw))
    except InvalidOperation:
        return None
    return value if value.is_finite() and value >= 0 else None


def team_spend(daily, today, limits, price):
    """Informational Boat team bill fields for a ledger entry; never refuses.

    keepGoing.usedDollars is the team's extra-start bill this billing month,
    including starts under other logins. team_baseline_usd is that bill at the
    UTC day's first start that could read it. A bill under half the baseline
    means a new billing month, so the baseline becomes 0; a smaller drop is a
    stale read and keeps the baseline. team_usd is the bill since the baseline,
    never below 0, plus this start's quoted price, because Boat bills a start
    only after it begins, the same way paid_usd counts it. team_cap_usd is
    keepGoing.capDollars. An unreadable value keeps today's valid recorded fields.
    """
    fields = {k: daily[k] for k in TEAM_FIELDS if daily.get('date') == today
              and team_dollars(daily.get(k), str) is not None}
    keep = limits.get('keepGoing')
    keep = keep if isinstance(keep, dict) else {}
    used = team_dollars(keep.get('usedDollars'), (int, float))
    if used is not None:
        baseline = team_dollars(fields.get('team_baseline_usd'), str)
        if baseline is None:
            baseline = used
        elif used < baseline / 2:
            baseline = Decimal(0)
        fields.update(team_baseline_usd=format(baseline, 'f'),
                      team_usd=format(max(Decimal(0), used - baseline) + (price or 0), 'f'))
    cap = team_dollars(keep.get('capDollars'), (int, float))
    if cap:
        fields['team_cap_usd'] = format(cap, 'f')
    return fields


def utc_today():
    return datetime.datetime.now(datetime.timezone.utc).date().isoformat()


def read_daily(path, today, require=False):
    if not path.exists():
        if require:
            raise Failure('Boat daily ledger missing', 69)
        return {}
    try:
        daily = json.loads(path.read_text())
    except (OSError, ValueError) as exc:
        raise Failure('Boat daily ledger corrupt', 69) from exc
    if not isinstance(daily, dict) or not isinstance(daily.get('date', ''), str):
        raise Failure('Boat daily ledger corrupt', 69)
    if daily.get('date') == today:
        attempts = daily.get('attempts', 0)
        if isinstance(attempts, bool) or not isinstance(attempts, int) or attempts < 0:
            raise Failure('Boat daily ledger corrupt', 69)
    return daily


def start_charge(boat, limits, require_ledger=False, require_price=False):
    """Check one start against provider limits and the account's UTC daily ledger.

    Returns (ledger path, ledger entry after this start, start price or None).
    The caller must hold admission.lock and save the entry before starting.
    """
    account = boat.account
    if limits.get('canStart') is False:
        raise Failure('Boat cannot start within the included budget', 75)
    raw = limits.get('nextStartDollars', None if require_price else 0)
    if require_price and (isinstance(raw, bool) or not isinstance(raw, (int, float))
                          or not math.isfinite(raw) or raw < 0):
        raise Failure('Boat start cost unknown', 69)
    price = payable_start_price(raw)
    if price is not None and account.paid_daily_usd is None:
        raise Failure('Boat cannot start within the included budget', 75)
    if price is None and raw != 0:
        raise Failure('Boat cannot start within the included budget', 75)
    starts = limits.get('starts', {})
    for window in ('minute', 'hour', 'day'):
        remaining = starts.get(window, {}).get('remaining')
        if not isinstance(remaining, int):
            raise Failure('Boat start budget unavailable', 69)
        if price is not None and window == 'day':
            continue
        if remaining < 1:
            raise Failure('Boat ' + window + ' start cap reached', 75)
    daily_path = account.daily_path(boat.state)
    today = utc_today()
    daily = read_daily(daily_path, today, require_ledger)
    used = daily.get('attempts', 0) if daily.get('date') == today else 0
    paid = recorded_paid_usd(daily, today)
    if price is not None and paid + price > account.paid_daily_usd:
        raise Failure('paid daily cap reached', 75)
    if used >= account.daily_cap:
        raise Failure('local daily start cap reached', 75)
    entry = {'date': today, 'attempts': used + 1,
             'paid_usd': format(paid if price is None else paid + price, 'f')}
    entry.update(team_spend(daily, today, limits, price))
    return daily_path, entry, price


def admit(boats, job, record, delta=None):
    state = boats[0].state
    checks = check_snapshots(boats, delta)
    with lock(state / 'admission.lock'):
        if (state / 'STOP').exists():
            raise Failure('Boat stop marker present', 75)
        pending = [json.loads(p.read_text()) for p in (state / 'jobs').glob('*.json')]
        failures = []
        for boat in boats:
            account = boat.account
            reserved = sum(p.get('cleanup') != 'deleted' and
                           p.get('account_key_file', str(default_key_file())) == str(account.key_file)
                           for p in pending)
            if reserved >= account.pending_cap:
                failures.append(Failure('Boat pending cap reached', 75))
                continue
            try:
                limits = boat.call('limits', '--json')
                live = boat.listing()
                if len(live) >= account.live_cap:
                    raise Failure('Boat live cap reached', 75)
                daily_path, entry, _ = start_charge(boat, limits)
            except Failure as exc:
                failures.append(Failure(str(exc), 69 if exc.code != 75 else 75))
                continue
            save(daily_path, entry)
            job.update(create_started=True, account_key_file=str(account.key_file),
                       cleanup_confirmation=account.cleanup_confirmation,
                       environment=account.environment,
                       key_fingerprint=hashlib.sha256(account.key_file.read_bytes()).hexdigest())
            save(record, job)
            try:
                create_args = ['new', '--type', job['type'], '--ttl', str(job['ttl']),
                               '--no-env', '--no-snapshots', '--name', job['name'], '--json']
                if account.environment:
                    create_args.extend(['--environment', account.environment])
                create_args.extend(select_delta(boat, delta, checks))
                created = boat.call(*create_args, timeout=180)
                vm = created.get('sandbox', created)
                vm_id = vm.get('id') or created.get('sandboxId')
                if not isinstance(vm_id, str) or not re.fullmatch(r'bx_[a-zA-Z0-9]+', vm_id):
                    raise Failure('Boat create returned no valid VM id')
                job['vm_id'] = vm_id
                save(record, job)
            except Failure as exc:
                raise Failure(str(exc), 69) from exc
            return boat
        if len(boats) == 1:
            raise failures[0]
        reason = ('paid daily cap reached'
                  if any(str(f) == 'paid daily cap reached' for f in failures)
                  else 'no Boat account available')
        raise Failure(reason,
                      69 if any(f.code == 69 for f in failures) else 75)


def scrub_output(output, secret):
    """Replace the token value in every file the run already wrote."""
    if not secret or not output.is_dir():
        return
    needle = secret.encode()
    for path in output.rglob('*'):
        if not path.is_file() or path.is_symlink():
            continue
        try:
            data = path.read_bytes()
        except OSError:
            continue
        if needle in data:
            path.write_bytes(data.replace(needle, b'[REDACTED]'))


def artifacts(boat, vm, names, output):
    if not names:
        return
    # Build archive remotely without following links. Validate each requested
    # member again locally before creating any files under the output directory.
    script = '''import pathlib,tarfile,sys
root=pathlib.Path(sys.argv[1])/'source'
with tarfile.open(root.parent/'artifacts.tar.gz',mode='w:gz') as t:
 for name in sys.argv[2:]:
  p=root/name
  if not p.exists(): raise RuntimeError('missing artifact')
  for f in [p,*p.rglob('*')] if p.is_dir() else [p]:
   if f.is_symlink() or any(x.is_symlink() for x in f.parents if x!=root): raise RuntimeError('artifact symlink')
   if not (f.is_dir() or f.is_file()): raise RuntimeError('special artifact')
   t.add(f,arcname=str(f.relative_to(root)),recursive=False)
'''
    boat.command(vm, ['python3', '-c', script, REMOTE_ROOT, *names],
                 remote_timeout=120, timeout=180)
    private = Path(tempfile.mkdtemp(prefix='fmb-artifacts.'))
    try:
        downloaded = private / 'artifacts.tar.gz'
        boat.download(vm, REMOTE_ROOT + '/artifacts.tar.gz', downloaded)
        with tarfile.open(downloaded, mode='r:gz') as archive:
            members = archive.getmembers()
            for member in members:
                relative(member.name)
                if excluded(member.name, artifact=True) or not (member.isfile() or member.isdir()) or not any(
                        member.name == name or member.name.startswith(name + '/') for name in names):
                    raise Failure('unsafe returned artifact')
            target = output / 'artifacts'
            target.mkdir()
            for member in members:
                path = target / member.name
                if member.isdir():
                    path.mkdir(parents=True, exist_ok=True)
                else:
                    path.parent.mkdir(parents=True, exist_ok=True)
                    with archive.extractfile(member) as src, path.open('wb') as dest:
                        shutil.copyfileobj(src, dest)
    finally:
        shutil.rmtree(private, ignore_errors=True)


START_GATE_REFUSED = 3
URGENT_STARTS = ('live-fix', 'security')


class StartRefused(Failure):
    pass


class GateUnreadable(Exception):
    pass


def utc_stamp():
    return datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def start_gate_command(home):
    path = home / 'config/boat-start-gate'
    try:
        text = path.read_text()
    except FileNotFoundError:
        return None
    except (OSError, UnicodeDecodeError) as exc:
        raise GateUnreadable(f'{path} unreadable ({type(exc).__name__})') from exc
    lines = [line.strip() for line in text.splitlines() if line.strip() and not line.strip().startswith('#')]
    try:
        argv = shlex.split(lines[0]) if len(lines) == 1 else []
    except ValueError:
        argv = []
    if not argv or not os.path.isabs(argv[0]):
        raise GateUnreadable(f'{path} must hold one command line that starts with an absolute path')
    return argv


def kill_gate(child):
    with contextlib.suppress(ProcessLookupError, PermissionError):
        os.killpg(child.pid, signal.SIGKILL)


def ask_start_gate(gate, args, root, state, timeout):
    env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
    env.update(FM_BOAT_START_GATE_CALLER='fm-boat-run', FM_BOAT_STARTS=str(state / 'starts.jsonl'),
               FM_BOAT_UPLOAD_PRIORITY=args.upload_priority)
    try:
        child = subprocess.Popen([*gate, *sys.argv[1:]], cwd=root, env=env, stdin=subprocess.DEVNULL,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
    except OSError as exc:
        return None, f'cannot run ({type(exc).__name__})'
    problem = None
    try:
        out, err = child.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        kill_gate(child)
        problem = f'no answer in {int(timeout)} s'
        try:
            out, err = child.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            for stream in (child.stdout, child.stderr):
                stream.close()
            child.wait()
            out, err = b'', b''
    except BaseException:
        kill_gate(child)
        child.wait()
        raise
    for line in (out + err).decode('utf-8', 'replace').splitlines():
        print('boat-offload: start gate: ' + line, file=sys.stderr)
    if problem:
        return None, problem
    return child.returncode, f'exit {child.returncode}'


def env_seconds(name, default):
    try:
        value = float(os.environ.get(name, default))
    except ValueError:
        return default
    return value if 0 <= value <= 3600 else default


def write_start(state, row):
    try:
        with open(state / 'starts.jsonl', 'a') as handle:
            handle.write(json.dumps(dict(at=utc_stamp(), **row), sort_keys=True) + '\n')
    except OSError as exc:
        print(f'boat-offload: start not written to starts.jsonl ({type(exc).__name__})', file=sys.stderr)


def read_gate(home):
    try:
        return start_gate_command(home), None
    except GateUnreadable as exc:
        return None, str(exc)


def check_start(args, root, state, result, start):
    home = state.parent.parent
    gate, problem = read_gate(home)
    if (gate is None and problem is None) or args.reuse_only:
        return None
    result['start_gate'] = 'asking'
    urgent = os.environ.get('FM_BOAT_URGENT') or ('live-fix' if args.upload_priority == 'live-fix' else '')
    if urgent not in ('', *URGENT_STARTS):
        result['start_gate'] = 'refused'
        raise StartRefused('FM_BOAT_URGENT must be live-fix or security', 2)
    output = str(Path(args.output).resolve())
    wait = env_seconds('FM_BOAT_START_GATE_WAIT', 600)
    retry = max(1, env_seconds('FM_BOAT_START_GATE_RETRY', 15))
    timeout = max(1, env_seconds('FM_BOAT_START_GATE_TIMEOUT', 30))
    deadline = time.monotonic() + wait
    run_id = uuid.uuid4().hex
    row = dict(event='allowed', run_id=run_id, worktree=str(root), output=output, type=args.type,
               upload_priority=args.upload_priority, urgent=urgent or None,
               command_sha256=hashlib.sha256(shlex.join(args.command).encode()).hexdigest())
    while True:
        if gate is not None:
            held = wait_lock(state / 'start-gate.lock',
                             timeout if urgent else max(0.0, deadline - time.monotonic()))
            if held is None:
                code, problem = None, 'another run is asking it'
            else:
                with held:
                    code, problem = ask_start_gate(gate, args, root, state, timeout)
                    if code == 0:
                        result['start_gate'] = 'allowed'
                        start['id'] = run_id
                        write_start(state, row)
                        return run_id
            if code == START_GATE_REFUSED:
                result['start_gate'] = 'refused'
                raise StartRefused('start gate refused this start; nothing was started', 2)
        if urgent:
            result.update(start_gate='skipped', start_gate_skipped=dict(urgent=urgent, problem=problem))
            try:
                with open(state / 'start-gate-skipped.jsonl', 'a') as handle:
                    handle.write(json.dumps(dict(at=utc_stamp(), worktree=str(root), output=output,
                                                 urgent=urgent, problem=problem), sort_keys=True) + '\n')
                where = 'written to ' + str(state / 'start-gate-skipped.jsonl')
            except OSError as exc:
                where = f'not written down ({type(exc).__name__})'
            print(f'boat-offload: start gate not answering ({problem}); {urgent} start goes on, {where}',
                  file=sys.stderr)
            start['id'] = run_id
            write_start(state, row)
            return run_id
        left = deadline - time.monotonic()
        if left <= 0:
            result['start_gate'] = 'not-answering'
            raise StartRefused(
                f'start gate not answering ({problem}) after {int(wait)} s; nothing was started. '
                'A live fix or security start may set FM_BOAT_URGENT=live-fix or FM_BOAT_URGENT=security', 2)
        print(f'boat-offload: start gate not answering ({problem}); waiting, {int(left)} s left',
              file=sys.stderr)
        time.sleep(min(retry, left))
        gate, problem = read_gate(home)
        if gate is None and problem is None:
            result['start_gate'] = 'allowed'
            start['id'] = run_id
            write_start(state, row)
            return run_id


def run(args, boats):
    global JOB_SECRET
    boat = boats[0]
    secret = ''
    try:
        root = Path(args.worktree).resolve(strict=True)
        top = Path(os.fsdecode(git(root, 'rev-parse', '--show-toplevel')).strip()).resolve()
    except (OSError, subprocess.SubprocessError) as exc:
        raise Failure('--worktree must name an existing git root', 2) from exc
    if top != root:
        raise Failure('--worktree must name the git root', 2)
    if args.secret_file:
        if args.reuse_only:
            raise Failure('--secret-file cannot reuse, keep or snapshot a machine', 2)
        if args.history_depth is not None or args.history_input:
            raise Failure('--secret-file cannot upload git history', 2)
        secret = read_secret_file(args.secret_file, root)
        JOB_SECRET = secret
    output = Path(args.output).resolve()
    if output == root or root in output.parents:
        raise Failure('--output must be outside the source tree', 2)
    try:
        output.mkdir(parents=True, exist_ok=False)
    except OSError as exc:
        raise Failure('--output must be a new writable directory', 2) from exc
    result = {'kind': 'invalid', 'remote_exit': None, 'cleanup': 'not-created',
              'swap_gib': args.swap_gib, 'provider': 'boat',
              'requested_type': args.type, 'actual_size': args.type,
              'upload_priority': args.upload_priority, 'upload_mode': 'full'}
    result['delta_setting'], result['delta_setting_source'] = delta_setting(boat.state.parent.parent)
    if secret:
        result.update(secret_file=True, secret_scope='/'.join(SECRET_SCOPE),
                      secret_path=str(Path(args.secret_file)))
    slot = UploadSlot(args.upload_priority, root.name)
    job = None
    claim = None
    code = 2
    start = dict(id=None, started=False, admitting=False)
    archived = False
    delta = delta_dir = None
    try:
        if secret:
            doppler_scope(secret)
        check_start(args, root, boat.state, result, start)
        eligible = [b for b in boats if args.type in b.account.types]
        if args.boat_account is not None:
            selected = Path(args.boat_account).expanduser()
            if not selected.is_absolute():
                raise Failure('--boat-account requires an absolute configured key-file path', 2)
            selected = selected.resolve()
            if not any(b.account.key_file == selected for b in boats):
                raise Failure('--boat-account must match a configured Boat key-file path', 2)
            eligible = [b for b in eligible if b.account.key_file == selected]
        if not eligible:
            raise Failure('no Boat account permits machine type ' + args.type +
                          '; configure types= in config/boat-keys', 2)
        for name in args.artifact:
            relative(name)
            if excluded(name, artifact=True):
                raise Failure('credential/cache artifact refused', 2)
        upload = output / 'upload'
        upload.mkdir()
        claim = claim_upload(boat.state, upload)
        key_files = {upstash_key_file(), *(b.account.key_file for b in boats)}
        prebuild = (not secret and args.history_depth is None and not args.history_input
                    and os.environ.get('FM_BOAT_EARLY_SLOT') != '1' and not slot.parent_holds())
        slot.acquire(build=True, archive_only=prebuild)
        archive = upload / 'source.tar.gz'
        tree = hashlib.sha256() if prebuild else None
        home = delta_home(root, prebuild, args.reuse_only, args.upload_priority, result)
        head, digest, history_result = source(
            root, args.input, archive, key_files, args.history_depth, args.history_input, tree=tree)
        if home is not None:
            delta_dir = tempfile.TemporaryDirectory(dir=output, prefix='delta-')
            delta = build_delta(home, root, archive, Path(delta_dir.name), result)
        if prebuild:
            slot.acquire(prepared=True)
            current = hashlib.sha256()
            current_head, _, _ = source(root, args.input, archive, key_files, tree=current, verify=True)
            if current_head != head or current.digest() != tree.digest():
                if delta is not None:
                    result['upload_fallback_reason'] = 'source changed while waiting'
                    delta = None
                print('boat-offload: source changed while waiting; rebuilding full upload', file=sys.stderr)
                head, digest, history_result = source(root, args.input, archive, key_files)
        result['upload_wait_before_sandbox_seconds'] = round(slot.waited, 1)
        archived = True
        if secret and (any(secret in arg for arg in sys.argv) or secret_in_source(upload / 'source.tar.gz', secret)):
            result['upload_archive'] = drop_secret_archive(output, claim)
            raise Failure('--secret-file value appears in the command or the uploaded source', 2)
        slot.hold_through_admission()
        result.update(history_result)
        upload_kept, upload_reason = classify_upload(claim, root, head, args.input, digest, key_files)
        result.update(upload_kept=upload_kept, upload_reason=upload_reason)
        upload_bytes = (upload / 'source.tar.gz').stat().st_size
        # Allow 90s setup plus 128 KiB/s, within the existing TTL's transfer margin.
        push_timeout = min(600, max(300, 90 + (upload_bytes + 131071) // 131072))
        result.update(source_head=head, source_sha256=digest,
                      upload_bytes=upload_bytes, push_timeout_seconds=push_timeout)
        binding = execution_owner(boat.state.parent.parent, root)
        owner = binding.owner if binding else None
        if binding and binding.reference:
            result['execution_origin'] = dict(reference=binding.reference, checkout=str(root))
        if owner and not secret:
            result['lease'] = dict(owner=owner, state='busy', id=job_path(boat.state, owner).stem)
        if secret and owner:
            record = job_path(boat.state, owner)
            with lock(boat.state / (record.stem + '.lock')):
                if record.exists():
                    existing = json.loads(record.read_text())
                    if existing.get('cleanup') != 'deleted':
                        raise Failure('--secret-file cannot reuse an existing task lease; '
                                      'delete it with cleanup-task first', 2)

        def admit_available():
            nonlocal boat
            if args.reuse_only:
                raise Failure('reuse-only forbids fresh provider allocation', 70)
            start['admitting'] = True
            result['kind'] = 'unavailable'
            try:
                try:
                    boat = admit(eligible, job, record, delta)
                except Failure as exc:
                    if secret:
                        result['kind'] = 'refused'
                        raise Failure('--secret-file cannot fall back to another provider', 70) from exc
                    if args.boat_account or job['create_started'] or exc.code not in (69, 75):
                        raise
                    if delta is not None:
                        full_upload('non-Boat provider', result)
                    result['boat_unavailable'] = str(exc)
                    key_file = upstash_key_file()
                    if not key_file.exists():
                        raise
                    boat = Upstash(boat.state, key_file)
                    job.update(owner=None, ttl=args.timeout + 900)
                    result.pop('lease', None)
                    result.update(provider='upstash', actual_size='small',
                                  resources=dict(cpu=2, memory_gib=4, disk_gib=10))
                    boat.admit(job, record, args, upload_bytes)
            finally:
                if job.get('account_key_file') and job.get('provider') != 'upstash':
                    boat = next(b for b in boats if str(b.account.key_file) == job['account_key_file'])
            if start['id']:
                start['started'] = True
                write_start(boats[0].state, dict(event='started', run_id=start['id'],
                                                 provider=result['provider'], vm_id=job.get('vm_id')))

        with allocation(args, eligible, None if secret else binding) as (boat, job, record, reused):
            succeeded = False
            secret_installed = False
            try:
                result['kind'] = 'unavailable'
                if delta is not None and (reused or job.get('owner')):
                    full_upload('lease or reuse', result)
                    delta = None
                if not reused:
                    admit_available()
                vm = job['vm_id']
                result.update(vm_id=vm, kind='adapter-error', reused=reused,
                              creates=0 if reused else 1)
                remote_root = REMOTE_ROOT
                try:
                    result['upload_recovered'] = prepare_source(
                        boat, job, args, upload, digest, push_timeout, reused, slot, delta)
                    result['upload_archive'] = shed_archive(boat.state, output, claim)
                except Failure as exc:
                    if isinstance(exc, RestartFullUpload):
                        boat.cleanup(job, record)
                        delta = None
                        result['delta_restart_reason'] = str(exc)
                        print('boat-offload: retrying the full upload on one fresh sandbox: ' + str(exc),
                              file=sys.stderr, flush=True)
                        slot.acquire(prepared=True)
                        slot.hold_through_admission()
                        replacement_owner = None
                    else:
                        if (args.reuse_only or not reused or not job.get('owner') or job.get('provider') != 'boat'
                                or isinstance(exc, UploadGateError) or not binding.current()):
                            raise
                        boat.cleanup(job, record)
                        if not binding.current():
                            raise Failure('task ownership changed before Boat replacement', 70)
                        replacement_owner = None if isinstance(exc, ResetUnsupported) else owner
                        result['reuse_fallback'] = True
                    job = fresh_job(args, replacement_owner)
                    admit_available()
                    vm = job['vm_id']
                    reused = False
                    result.update(vm_id=vm, kind='adapter-error', reused=False, creates=result['creates'] + 1)
                    result['upload_recovered'] = prepare_source(
                        boat, job, args, upload, digest, push_timeout, False, slot)
                    result['upload_archive'] = shed_archive(boat.state, output, claim)
                if secret:
                    if not secret_mount_ok(boat, vm):
                        raise Failure('/dev/shm is not a tmpfs; refusing to place the secret file', 74)
                    secret_installed = True
                    secret_path = install_secret(boat, vm, secret, output)
                command = shlex.join(args.command)
                export = f'export FM_SECRET_FILE={shlex.quote(secret_path)}; ' if secret else ''
                remote = (f'cd {remote_root}/source || exit 125; {export}'
                          f'env -i PATH="$PATH" HOME={str(PurePosixPath(remote_root).parent)} CI=1 '
                          'NEXT_TELEMETRY_DISABLED=1 '
                          + ('FM_SECRET_FILE="$FM_SECRET_FILE" ' if secret else '') +
                          f'timeout -k 15 {args.timeout} {command}; '
                          f'rc=$?; printf "%s" "$rc" > {remote_root}/exit')
                result['kind'] = 'execution-unknown'
                save(output / 'result.json', result)
                if job.get('owner') and job.get('provider') == 'boat':
                    job['execution_started'] = True
                    save(record, job)
                    data = owned_processes(boat, job, 'run', args, output)
                else:
                    data = boat.command(vm, ['bash', '-c', remote],
                                 remote_timeout=args.timeout + 30,
                                 timeout=args.timeout + 90,
                                 capture_path=output / 'command.log')
                data = redact_bytes(data, secret)
                sys.stdout.buffer.write(data)
                sys.stdout.buffer.flush()
                status = boat.command(vm, ['cat', remote_root + '/exit'], remote_timeout=30)
                if not re.fullmatch(rb'[0-9]{1,3}', status.strip()) or int(status) > 255:
                    raise Failure('remote exit marker missing or invalid')
                code = int(status)
                result.update(kind='completed', remote_exit=code)
                if job.get('owner') and job.get('provider') == 'boat':
                    status = boat.command(vm, ['cat', remote_root + '/process-cleanup'],
                                          remote_timeout=30)
                    try:
                        cleanup = json.loads(status)
                    except ValueError as exc:
                        raise Failure('remote process cleanup marker invalid') from exc
                    if (not isinstance(cleanup, dict) or
                            cleanup.get('state') not in ('confirmed', 'refused')):
                        raise Failure('remote process cleanup marker invalid')
                    result['process_cleanup'] = cleanup
                    if cleanup['state'] != 'confirmed':
                        raise Failure('owned process cleanup refused; sandbox cannot be retained')
                artifacts(boat, vm, args.artifact, output)
                succeeded = True
            except Failure as exc:
                if result['kind'] == 'unavailable' and job['create_started']:
                    result['kind'] = 'adapter-error'
                result['execution_error'] = redact(str(exc), secret)
                raise
            finally:
                # Ignore a second interrupt while deleting; SIGKILL still leaves
                # the durable job record and bounded provider TTL.
                for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
                    signal.signal(sig, signal.SIG_IGN)
                slot.finish()
                try:
                    if job.get('account_key_file') and job.get('provider') == 'boat':
                        boat = next(b for b in boats if str(b.account.key_file) == job['account_key_file'])
                    if secret and secret_installed and job.get('vm_id'):
                        scrub_secret(boat, job['vm_id'])
                    retain = (not secret and succeeded and job.get('owner') and job.get('provider') == 'boat'
                              and binding.current() and
                              time.time() + LEASE_IDLE < job['hard_expires'])
                    if retain:
                        owned_processes(boat, job, 'finish')
                        try:
                            retain = compute_available(boat, LEASE_IDLE, args.type)
                        except Failure:
                            retain = False
                    if retain:
                        job.update(cleanup='retained', lease_state='idle',
                                   idle_expires=time.time() + LEASE_IDLE,
                                   commands=job.get('commands', 0) + 1)
                        save(record, job)
                        start_expiry(record)
                        result.update(cleanup='retained', lease=dict(
                            owner=job['owner'], state='idle', id=record.stem,
                            idle_expires=job['idle_expires'], hard_expires=job['hard_expires']))
                    else:
                        boat.cleanup(job, record)
                        result['cleanup'] = 'deleted'
                except Failure as exc:
                    result.update(cleanup='pending', cleanup_error=redact(str(exc), secret))
                    if secret:
                        print('boat-offload: secret machine delete failed: ' + redact(str(exc), secret),
                              file=sys.stderr)
                    raise Failure('cleanup unconfirmed; run reap', 70) from exc
    except Failure as exc:
        result['error'] = redact(str(exc), secret)
        code = exc.code
        if isinstance(exc, StartRefused):
            result['kind'] = 'refused'
        if isinstance(exc, UploadGateError):
            result['kind'] = ('upload-slot-timeout' if isinstance(exc, UploadSlotTimeout)
                              else 'upload-gate-error')
        if (isinstance(exc, UploadRejected) and result['provider'] == 'upstash' and
                result['kind'] == 'adapter-error' and job and job.get('vm_id') and
                result['cleanup'] == 'deleted'):
            result['kind'] = 'unavailable'
    except _Terminated as exc:
        result.update(kind='interrupted', error='interrupted')
        code = exc.code
    except (OSError, ValueError, subprocess.SubprocessError, tarfile.TarError) as exc:
        result.update(kind='adapter-error', error=type(exc).__name__)
        code = 74
    finally:
        slot.finish()
        if delta_dir is not None:
            delta_dir.cleanup()
        scrub_output(output, secret)
        if start['id'] and not start['started']:
            uncertain = bool(start['admitting'] and job and job.get('create_started'))
            write_start(boats[0].state, dict(event='create-uncertain' if uncertain else 'no-start',
                                             run_id=start['id'], vm_id=(job or {}).get('vm_id')))
        result['upload_wait_seconds'] = round(slot.waited, 1)
        result['upload_gave_way'] = slot.gave_way
        if args.boat_account and result['kind'] == 'unavailable':
            result['kind'] = 'refused'
        result['adapter_exit'] = code
        if claim is not None and 'upload_kept' not in result:
            result.update(upload_kept=True, upload_reason='snapshot-unknown')
        recorded = False
        try:
            save(output / 'result.json', result)
            recorded = True
        finally:
            if claim is not None:
                if result.get('upload_archive') in (None, 'delete-failed'):
                    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
                        signal.signal(sig, signal.SIG_IGN)
                    try:
                        shed = shed_archive(boats[0].state, output, claim, archived,
                                            warn=result.get('upload_archive') is None)
                    except Exception as exc:
                        print('boat-offload: could not delete upload archive: %s' % type(exc).__name__,
                              file=sys.stderr)
                        shed = 'delete-failed'
                    if shed != result.get('upload_archive') and recorded:
                        result['upload_archive'] = shed
                        with contextlib.suppress(OSError):
                            save(output / 'result.json', result)
                release_upload(output, claim, recorded)
    if result.get('error'):
        print('boat-offload: ' + redact(result['error'], secret), file=sys.stderr)
    JOB_SECRET = ''
    return code


RESERVE_REFUSED = 75


def resolve_account(boats, ident):
    """Resolve --org as a configured org= label, else an absolute key-file path."""
    if not ident:
        raise Failure('Boat org missing', 2)
    matches = [b for b in boats if b.account.org and b.account.org == ident]
    if not matches and ident.startswith(('/', '~')):
        selected = Path(ident).expanduser().resolve()
        matches = [b for b in boats if b.account.key_file == selected]
    if len(matches) != 1:
        raise Failure('Boat org unknown', 2)
    return matches[0]


def wait_lock(path, timeout):
    """Exclusive flock on path, polled until timeout seconds; None on timeout."""
    handle = path.open('a')
    deadline = time.monotonic() + timeout
    while True:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return handle
        except BlockingIOError:
            if time.monotonic() >= deadline:
                handle.close()
                return None
            time.sleep(0.05)


def audit(state, record):
    line = (json.dumps(record, sort_keys=True) + '\n').encode()
    fd = os.open(state / 'reserve-audit.jsonl', os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    try:
        os.write(fd, line)
        os.fsync(fd)
    finally:
        os.close(fd)


def reserve(home, org, lock_timeout, cli_home):
    """Reserve one Boat start against the shared ledger; print one JSON line."""
    audit_id = uuid.uuid4().hex
    state = home / 'state/boat-offload'
    record = dict(audit_id=audit_id, action='reserve', requested_org=org,
                  at=datetime.datetime.now(datetime.timezone.utc).isoformat(timespec='seconds'),
                  pid=os.getpid())
    held = None
    try:
        try:
            if not (math.isfinite(lock_timeout) and 0 < lock_timeout <= 60):
                raise Failure('lock timeout must be in (0, 60] seconds', 2)
            if not state.is_dir():
                raise Failure('Boat ledger directory missing', 69)
            boat = resolve_account([Boat(state, cli_home, a) for a in accounts(home)], org)
            record.update(org=boat.account.org or str(boat.account.key_file),
                          ledger=boat.account.daily_path(state).name)
            if (state / 'STOP').exists():
                raise Failure('Boat stop marker present', 75)
            held = wait_lock(state / 'admission.lock', lock_timeout)
            if held is None:
                raise Failure('Boat admission lock timeout', 75)
            if (state / 'STOP').exists():
                raise Failure('Boat stop marker present', 75)
            limits = boat.call('limits', '--json')
            if not isinstance(limits, dict):
                raise Failure('Boat start budget unavailable', 69)
            daily_path, entry, price = start_charge(boat, limits, require_ledger=True,
                                                    require_price=True)
            cap = boat.account.paid_daily_usd
            remaining = (cap - Decimal(entry['paid_usd'])) if cap is not None else Decimal(0)
            save(daily_path, entry)
            record.update(grant=True, utc_day=entry['date'],
                          cost_usd=float(price or 0), remaining_usd=float(remaining),
                          attempts=entry['attempts'], paid_usd=entry['paid_usd'])
        except Failure as exc:
            record.update(grant=False, reason=str(exc))
        except Exception as exc:  # any error refuses; never a grant
            record.update(grant=False, reason='Boat reservation error: ' + type(exc).__name__)
        try:
            audit(state, record)
        except OSError:
            if record['grant']:
                # The start is already counted and never refunded; refuse use.
                record = dict(audit_id=audit_id, grant=False,
                              reason='Boat reservation audit unavailable')
            else:
                record['reason'] += '; audit unavailable'
    finally:
        if held is not None:
            held.close()
    if record['grant']:
        print(json.dumps({k: record[k] for k in
                          ('grant', 'audit_id', 'org', 'cost_usd', 'remaining_usd', 'utc_day')}))
        return 0
    print(json.dumps({k: record[k] for k in ('grant', 'reason', 'audit_id')}))
    return RESERVE_REFUSED


def main():
    if sys.argv[1:] in (['--help'], ['-h'], []):
        print(Path(__file__).with_suffix('.sh').read_text().split('set -euo')[0])
        return 0
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='action', required=True)
    sub.add_parser('reap')
    origin = sub.add_parser('caller-origin')
    origin.add_argument('--worktree', required=True)
    check = sub.add_parser('check-result')
    check.add_argument('--worktree', required=True)
    check.add_argument('--result', required=True)
    check.add_argument('--exit', type=int, required=True)
    expiry = sub.add_parser('expire', help=argparse.SUPPRESS)
    expiry.add_argument('--lease', required=True)
    cleanup = sub.add_parser('cleanup-task')
    cleanup.add_argument('--task', required=True)
    cleanup.add_argument('--generation', required=True)
    reserver = sub.add_parser('reserve')
    reserver.add_argument('--org', default='')
    reserver.add_argument('--lock-timeout', type=float, default=10.0)
    runner = sub.add_parser('run')
    runner.add_argument('--worktree', required=True)
    runner.add_argument('--output', required=True)
    runner.add_argument('--boat-account', metavar='KEY_FILE',
                        help='select one configured Boat key-file path and forbid all fallback')
    runner.add_argument('--reuse-only', action='store_true',
                        default=os.environ.get('FM_BOAT_REUSE_ONLY') == '1')
    runner.add_argument('--secret-file', metavar='PATH',
                        help='install one Doppler service token on the machine as a file; '
                             'see fm-boat-run.sh --help, --secret-file')
    runner.add_argument('--input', action='append', default=[])
    runner.add_argument('--artifact', action='append', default=[])
    runner.add_argument('--timeout', type=int, default=1800)
    runner.add_argument('--type', choices=MACHINE_TYPES, default='default')
    runner.add_argument('--swap-gib', type=int, choices=range(5), default=0)
    runner.add_argument('--history-depth', type=int, default=None)
    runner.add_argument('--history-input', default=None)
    runner.add_argument('--upload-priority', default=os.environ.get('FM_BOAT_UPLOAD_PRIORITY') or None)
    runner.add_argument('command', nargs=argparse.REMAINDER)
    args = parser.parse_args()
    home = Path(os.environ.get('FM_HOME', ''))
    if args.action == 'reserve':
        os.umask(0o077)
        if not home.is_absolute():
            print(json.dumps(dict(grant=False, reason='FM_HOME must be explicit and absolute',
                                  audit_id=uuid.uuid4().hex)))
            return RESERVE_REFUSED
        with tempfile.TemporaryDirectory(prefix='fmb.', dir='/tmp') as cli_home:
            return reserve(home.resolve(), args.org, args.lock_timeout, Path(cli_home))
    if not home.is_absolute() and args.action != 'check-result':
        raise Failure('FM_HOME must be explicit and absolute', 2)
    home = home.resolve() if home.is_absolute() else None
    if args.action in ('caller-origin', 'check-result'):
        root = Path(args.worktree).resolve(strict=True)
        if args.action == 'caller-origin':
            binding = execution_owner(home, root, '', '')
            if binding is None:
                raise Failure('frozen worker launch ownership required', 70)
            print(json.dumps(dict(namespace='firstmate', home=str(home),
                                  task=binding.owner['task'], generation=binding.owner['generation'])))
        else:
            result = json.loads(Path(args.result).read_text())
            if (result.get('kind') == 'unavailable' and args.exit in (69, 75)
                    and result.get('adapter_exit') == args.exit):
                print('unavailable')
            elif (result.get('kind') == 'completed' and type(result.get('remote_exit')) is int
                  and result['remote_exit'] == args.exit and result.get('adapter_exit') == args.exit
                  and not result.get('error') and retained_result(result, home, root)):
                print('completed')
            else:
                print('adapter-failure')
        return 0
    os.umask(0o077)
    state = home / 'state/boat-offload'
    (state / 'jobs').mkdir(parents=True, exist_ok=True)
    if args.action == 'run' and args.command[:1] == ['--']:
        args.command.pop(0)
    if args.action == 'run' and (not args.command or not 1 <= args.timeout <= 2700):
        raise Failure('command required; timeout must be 1..2700 seconds', 2)
    if args.action == 'run':
        if args.upload_priority not in (None, *UPLOAD_RANK):
            raise Failure('upload priority must be one of ' + ', '.join(UPLOAD_RANK), 2)
        args.upload_priority = upload_priority(args.upload_priority, args.command)
    if args.action == 'run' and args.history_depth is not None and not 1 <= args.history_depth <= 1000:
        raise Failure('history depth must be 1..1000', 2)
    if args.action == 'run' and args.history_input and args.history_depth is not None:
        raise Failure('--history-input and --history-depth are mutually exclusive', 2)
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, terminate)
    if args.action == 'expire':
        if not re.fullmatch(r'task-[a-f0-9]{64}', args.lease):
            raise Failure('invalid lease record', 2)
        record = state / 'jobs' / (args.lease + '.json')
        with lock(state / (args.lease + '.expiry.lock'), wait=False) as acquired:
            if not acquired:
                return 0
            while record.exists():
                with lock(state / (record.stem + '.lock'), wait=False) as held:
                    if held:
                        job = json.loads(record.read_text())
                        if job.get('cleanup') == 'deleted':
                            return 0
                        if not lease_live(job, home):
                            break
                time.sleep(30)
            else:
                return 0
        # Reap rechecks under the job lock; a new command may have arrived.
        args.action = 'reap'
        args.only_lease = record
    # Boat derives SSH ControlPath from HOME. A long operational-home path
    # exceeds Unix socket limits even though all ordinary files fit there.
    with tempfile.TemporaryDirectory(prefix='fmb.', dir='/tmp') as cli_home:
        os.chmod(cli_home, 0o700)
        if args.action == 'cleanup-task':
            owner = task_owner(home, args.task)
            identity = dict(home=str(home), task=args.task)
            record = job_path(state, identity)
            if owner is None or owner['generation'] != args.generation:
                if record.exists():
                    prior = json.loads(record.read_text())
                    closed = prior.get('closing') or {}
                    if (prior.get('cleanup') == 'deleted' and closed.get('home') == str(home)
                            and closed.get('task') == args.task and closed.get('generation') == args.generation):
                        return 0
                    raise Failure('task cleanup ownership cannot be confirmed', 70)
                return 0
            with lock(state / (record.stem + '.lock'), wait=False) as acquired:
                if not acquired:
                    raise Failure('task Boat command active; retry cleanup after it finishes', 70)
                if owner != task_owner(home, args.task):
                    raise Failure('task ownership changed during cleanup', 70)
                job = json.loads(record.read_text()) if record.exists() else dict(cleanup='deleted')
                if job.get('owner') and (job['owner'].get('home') != str(home)
                                          or job['owner'].get('task') != args.task):
                    raise Failure('task cleanup differs from recorded lease owner', 70)
                job['closing'] = owner
                save(record, job)
                cleanup_job(state, Path(cli_home), job, record)
            return 0
        if args.action == 'reap':
            sweep_uploads(state)
            failed = False
            for record in sorted((state / 'jobs').glob('*.json')):
                if getattr(args, 'only_lease', record) != record:
                    continue
                with lock(state / (record.stem + '.lock'), wait=False) as acquired:
                    if not acquired:
                        continue
                    try:
                        job = json.loads(record.read_text())
                        if not lease_live(job, home):
                            cleanup_job(state, Path(cli_home), job, record)
                    except Failure as exc:
                        print('boat-offload: ' + str(exc), file=sys.stderr)
                        failed = True
            return 70 if failed else 0
        sweep_uploads(state)
        return run(args, [Boat(state, Path(cli_home), a) for a in accounts(home)])


if __name__ == '__main__':
    try:
        sys.exit(main())
    except Failure as error:
        print('boat-offload: ' + str(error), file=sys.stderr)
        sys.exit(error.code)
    except _Terminated as error:
        sys.exit(error.code)
