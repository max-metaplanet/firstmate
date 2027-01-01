#!/usr/bin/env python3
"""Local-only Boat CLI fixture; exercises the adapter through its executable."""
import fcntl
import json
import os
import re
import shutil
import signal
import stat
import subprocess
import sys
import tarfile
import time
from pathlib import Path

# Test wrapper supplies its own record root outside the isolated CLI HOME.
root = Path(sys.argv[1])
account = {'boat_fixture_secret': '', 'boat_fixture_second': 'account-2'}[os.environ['BOAT_API_KEY']]
if account:
    root = root / account
fixture = json.loads((root / 'fixture.json').read_text())
state_path = root / 'fake-vms.json'
args = sys.argv[2:]
command = args[0]
with (root / 'cli-homes.jsonl').open('a') as log:
    log.write(json.dumps(str(Path.home())) + '\n')
assert Path.home().stat().st_mode & 0o777 == 0o700
socket_name = 'a_2132ad_bc475afe_7f03ead2afad3b1fe20707c8d2dbd1f2d5802bcc'
assert len(os.fsencode(Path.home() / '.ssh' / socket_name)) < 100
with (root / 'fake.lock').open('a') as handle:
    fcntl.flock(handle, fcntl.LOCK_EX)
    state = json.loads(state_path.read_text()) if state_path.exists() else []
    with (root / 'calls.jsonl').open('a') as log:
        log.write(json.dumps(args) + '\n')
    assert 'DEV_SECRET' not in os.environ
    assert 'NODE_OPTIONS' not in os.environ
    if fixture.get('unreachable') and command == 'limits':
        sys.exit(1)
    if command == 'limits':
        if fixture.get('malformed_limits'):
            print('unparseable provider response')
            sys.exit(0)
        limits = {'starts': {w: {'remaining': fixture.get(w + '_remaining', fixture.get('remaining', 10))}
                             for w in ('minute', 'hour', 'day')},
                  'creditBalanceSeconds': fixture.get('creditBalanceSeconds', 1000000),
                  'billingStatus': fixture.get('billingStatus', 'active'),
                  'canStart': fixture.get('canStart', True),
                  'nextStartDollars': fixture.get('nextStartDollars', 0)}
        if 'keepGoing' in fixture:
            limits['keepGoing'] = fixture['keepGoing']
        print(json.dumps(limits))
    elif command == 'list':
        print(json.dumps({'sandboxes': state, 'pageInfo': {'hasMore': fixture.get('hasMore', False)}}))
    elif command == 'new':
        assert '--no-env' in args and '--no-snapshots' in args
        if fixture.get('required_environment'):
            assert args[args.index('--environment') + 1] == fixture['required_environment']
        name = args[args.index('--name') + 1]
        # Upload-gate cases: a slow machine start.
        time.sleep(fixture.get('new_seconds', 0))
        if fixture.get('gate_block_on_new'):
            # Upload-gate case: another holder takes the slot once the VM exists.
            block = fixture['gate_block_on_new']
            Path(block['path']).write_text(block['text'])
        state.append({'id': 'bx_fixture' + str(len(state)), 'name': name})
        state_path.write_text(json.dumps(state))
        if fixture.get('lost_create'):
            sys.exit(1)
        print(json.dumps({'event': 'created', 'id': state[-1]['id']}))
        print(json.dumps({'event': 'ready', 'id': state[-1]['id']}))
    elif command == 'delete':
        if fixture.get('delete_failed'):
            sys.exit(1)
        for pidfile in (root / args[1]).glob('process-*'):
            try:
                os.killpg(int(pidfile.read_text()), signal.SIGKILL)
            except ProcessLookupError:
                pass
        shutil.rmtree(root / args[1] / 'dev', ignore_errors=True)
        state = [vm for vm in state if vm['id'] != args[1]]
        state_path.write_text(json.dumps(state))
        print(json.dumps({'id': 'bdop_fixture', 'status': 'completed'}))
    elif command == 'deletion':
        if fixture.get('deletion_forbidden'):
            sys.exit(1)
        print(json.dumps({'id': args[2], 'status': 'completed'}))
    elif command == 'push' and '--to' in args:
        # A file push to an explicit destination, used for the secret file.
        time.sleep(fixture.get('secret_push_seconds', 0))
        if fixture.get('secret_push_failed'):
            sys.exit(1)
        destination = args[args.index('--to') + 1]
        vm = args[1]
        source = Path(args[2])
        placed = root / vm / destination.lstrip('/')
        if placed.exists():
            shutil.rmtree(placed)
        shutil.copytree(source, placed)
        contents = {p.name: p.read_text() for p in source.iterdir() if p.is_file()}
        (root / 'secret-received.json').write_text(json.dumps(
            {'vm': vm, 'to': destination, 'files': sorted(contents), 'contents': contents}))
    elif command == 'push' or (command == 'scp' and not args[1].startswith('bx_')):
        if command == 'push' and fixture.get('directory_push_refused'):
            sys.exit(1)
        if fixture.get('push_failed'):
            sys.exit(1)
        if fixture.get('push_failed_once') and not (root / 'push-failed').exists():
            (root / 'push-failed').touch()
            sys.exit(1)
        if command == 'push':
            manifest = subprocess.check_output(['git', '-C', args[2], 'ls-files',
                                                '--cached', '--others', '--exclude-standard'])
            if b'source.tar.gz' not in manifest.splitlines():
                sys.exit(1)
            source = Path(args[2]) / 'source.tar.gz'
            vm = args[1]
        else:
            source = Path(args[1])
            vm, destination = args[2].split(':', 1)
            assert destination == '/home/user/fm-job/source.tar.gz'
        if fixture.get('upload_marks'):
            # Upload-gate cases: mark this upload as active and log its order.
            marks = Path(fixture['upload_marks'])
            with (marks / 'order.log').open('a') as order:
                order.write(fixture.get('upload_label', '') + '\n')
            (marks / ('direct-' + str(os.getpid()))).write_text(fixture.get('upload_label', ''))
            time.sleep(fixture.get('upload_seconds', 0))
            (marks / ('direct-' + str(os.getpid()))).unlink()
        remote = root / vm / 'fm-job'
        remote.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, remote / 'source.tar.gz')
        # The adapter deletes its local archive after the run; keep what was pushed.
        shutil.copyfile(source, root / 'pushed.tar.gz')
        if fixture.get('corrupt_upload'):
            with (remote / 'source.tar.gz').open('r+b') as archive:
                archive.write(b'corrupt')
        else:
            with tarfile.open(remote / 'source.tar.gz') as archive:
                (root / 'uploaded.json').write_text(json.dumps(archive.getnames()))
    elif command == 'scp':
        vm_id, name = args[1].split(':', 1)
        assert name == '/home/user/fm-job/artifacts.tar.gz'
        shutil.copyfile(root / vm_id / 'fm-job/artifacts.tar.gz', args[2])
        if fixture.get('unsafe_artifact'):
            with tarfile.open(args[2], 'w:gz') as archive:
                archive.addfile(tarfile.TarInfo('../escape'))
    elif command != 'exec':
        raise RuntimeError('unexpected Boat call')

if command == 'exec':
    with (root / 'exec-calls.jsonl').open('a') as log:
        log.write(json.dumps(args) + '\n')
    remote = root / args[1] / 'fm-job'
    remote.parent.mkdir(parents=True, exist_ok=True)
    secret_root = root / args[1] / 'dev/shm'
    argv = [a.replace('/home/user/fm-job', str(remote)).replace('/dev/shm', str(secret_root))
            for a in args[args.index('--') + 1:]]
    if fixture.get('prepare_failed') and 'prepare' in argv:
        print(json.dumps({'exitCode': 1, 'stdout': '', 'stderr': 'reset unavailable'}))
        sys.exit(0)
    if len(argv) == 3 and argv[:2] == ['bash', '-c'] and argv[2].startswith('mkdir -m 700 '):
        target = Path(argv[2].split()[-1])
        if fixture.get('secret_dir_exists') or target.exists():
            print(json.dumps({'exitCode': 1, 'stdout': '', 'stderr': 'file exists'}))
            sys.exit(0)
        target.mkdir(parents=True)
        target.chmod(0o700)
        print(json.dumps({'exitCode': 0, 'stdout': '', 'stderr': ''}))
        sys.exit(0)
    if len(argv) == 3 and argv[:2] == ['bash', '-c'] and 'id -un' in argv[2] and 'fm-secret' in argv[2]:
        directory = secret_root / 'fm-secret'
        token_file = directory / 'token'
        file_owner = fixture.get('secret_owner', 'user')
        filesystem = fixture.get('secret_file_fstype', 'tmpfs')
        if 'secret_modes' in fixture:
            reported = fixture['secret_modes'].splitlines()
            modes = reported + [filesystem, 'user']
        else:
            modes = [f'{stat.S_IMODE(directory.stat().st_mode):03o} {file_owner}',
                     f'{stat.S_IMODE(token_file.stat().st_mode):03o} {file_owner} regular file',
                     filesystem, 'user']
        print(json.dumps({'exitCode': 0, 'stdout': '\n'.join(modes) + '\n', 'stderr': ''}))
        sys.exit(0)
    if (len(argv) == 3 and argv[:2] == ['bash', '-c']
            and 'FSTYPE ' in argv[2] and str(secret_root) in argv[2]):
        kind = fixture.get('shm_fstype', 'tmpfs')
        print(json.dumps({'exitCode': 0, 'stdout': kind + '\n', 'stderr': ''}))
        sys.exit(0)
    if len(argv) == 3 and argv[:2] == ['bash', '-c'] and argv[2].startswith('sudo -n fallocate'):
        size = re.search(r'fallocate -l ([1-4])G ', argv[2])
        assert size
        (root / 'swap.json').write_text(json.dumps(int(size[1])))
        print(json.dumps({'exitCode': 0, 'stdout': '', 'stderr': ''}))
        sys.exit(0)
    if fixture.get('transport_failed') and '--stream' in args:
        sys.exit(1)
    # The credential stays in the fake CLI process, never the simulated VM.
    # remote_path simulates a VM image's tool set, such as one without git.
    env = {'PATH': fixture.get('remote_path', os.environ['PATH']), 'HOME': str(root / 'remote-home')}
    # Simulated remote processes do not keep the CLI's local stdout pipe open
    # after a transport interrupt. Deleting the fake VM terminates their group.
    argv = [a.replace('timeout -k', 'timeout --foreground -k') for a in argv]
    proc = subprocess.Popen(argv, env=env, start_new_session=True,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    (remote.parent / ('process-' + str(proc.pid))).write_text(str(proc.pid))
    out, err = proc.communicate()
    terminal = {'exitCode': proc.returncode, 'stdoutTruncated': False,
                'stderrTruncated': False, 'success': proc.returncode == 0}
    if 'exit_marker' in fixture and argv[0] == 'cat' and argv[1].endswith('/fm-job/exit'):
        out = fixture['exit_marker'].encode()
    if '--stream' in args and 'stream' in fixture:
        # The frames Boat 1.0.207 prints, with one fault applied.
        fault = fixture['stream']
        cut = 1 if fault == 'lost-output' else 0
        frames = [{'type': 'attached', 'processId': 7, 'stdoutOffset': 0, 'stderrOffset': 0},
                  {'type': 'stdout', 'data': out.decode(errors='replace')[cut:], 'nextOffset': len(out)},
                  {'type': 'stderr', 'data': err.decode(errors='replace'), 'nextOffset': len(err)},
                  {'type': 'exit', 'exitCode': 0, 'signal': 'SIGKILL' if fault == 'signal' else None,
                   'status': 'exited', 'stdoutOffset': len(out), 'stderrOffset': len(err)}]
        if fault == 'no-result':
            frames.pop()
        elif fault == 'two-results':
            frames.append(frames[-1])
        elif fault == 'output-after-result':
            frames.append({'type': 'stdout', 'data': 'late', 'nextOffset': len(out) + 4})
        elif fault == 'two-processes':
            frames.insert(1, {'type': 'attached', 'processId': 8, 'stdoutOffset': 0, 'stderrOffset': 0})
        elif fault == 'lost-total':
            del frames[1]
        elif fault == 'false-status':
            frames[-1]['exitCode'] = False
        elif fault == 'null-output':
            frames[-1]['stdout'] = None
        elif fault == 'bad-process':
            frames[0]['processId'] = [7]
        elif fault == 'bare-result':
            frames = [{'exitCode': 0}]
        elif fault == 'unknown-result-type':
            frames = [{'type': 'unexpected', 'exitCode': 0}]
        elif fault in ('blocking-no-stdout', 'blocking-no-stderr'):
            frames = [dict(terminal, stdout=out.decode(), stderr=err.decode())]
            del frames[0][fault.removeprefix('blocking-no-')]
        if fault in ('split-secret', 'split-secret-warning'):
            secret = fixture['split_secret']
            head, tail = secret[: len(secret) // 2], secret[len(secret) // 2:]
            frames = [{'type': 'attached', 'processId': 7, 'stdoutOffset': 0, 'stderrOffset': 0},
                      {'type': 'stdout', 'data': head, 'nextOffset': len(head)},
                      {'type': 'stderr', 'data': 'between', 'nextOffset': len('between')},
                      {'type': 'stdout', 'data': tail, 'nextOffset': len(secret)},
                      {'type': 'exit', 'exitCode': 0, 'signal': None, 'status': 'exited',
                       'stdoutOffset': len(secret), 'stderrOffset': len('between')}]
            if fault == 'split-secret-warning':
                frames.insert(2, None)
        text = ''.join((frame if isinstance(frame, str) else json.dumps(frame)) + '\n' for frame in frames)
        text = text.replace('null\n', 'warning: unread support response\n', 1)
        warning = 'warning: unread support response. Read it with: boat support --list'
        if fault == 'key-in-warning':
            warning += ' ' + os.environ['BOAT_API_KEY']
        print(warning, file=sys.stdout if fault == 'warning-in-output' else sys.stderr, flush=True)
        sys.stdout.write(text[:-10] if fault == 'cut-short' else text)
    elif '--stream' in args and not fixture.get('blocking_exec'):
        print(json.dumps({'type': 'started', 'commandId': 'cmd_fixture'}))
        print(json.dumps({'type': 'stdout', 'data': out.decode(), 'nextOffset': len(out)}))
        print(json.dumps({'type': 'stderr', 'data': err.decode(), 'nextOffset': len(err)}))
        if not fixture.get('missing_terminal'):
            print(json.dumps(dict(terminal, type='exit', stdoutOffset=len(out), stderrOffset=len(err))))
    else:
        print(json.dumps(dict(terminal, stdout=out.decode(), stderr=err.decode())))
    sys.exit(proc.returncode)
