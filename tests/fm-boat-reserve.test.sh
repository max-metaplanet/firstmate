#!/usr/bin/env bash
# Boat start reservation: grants, refusals, audit, stop marker, lock timeout,
# and concurrent reservations sharing one ledger, through the public wrapper.
set -euo pipefail
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
CASE_ROOT=$(fm_test_tmproot fm-boat-reserve)
export CASE_ROOT
python3 - "$ROOT" <<'PY'
import datetime
import fcntl
import json
import os
import shlex
import subprocess
import sys
from pathlib import Path

repo = Path(sys.argv[1])
base = Path(os.environ['CASE_ROOT'])
fixture = repo / 'tests/fixtures/boat-cli.py'
reserve_sh = repo / 'bin/fm-boat-reserve.sh'
today = datetime.datetime.now(datetime.timezone.utc).date().isoformat()


def case(name, limits=None, keys_line='org=mpai paid_daily_usd=3', ledger=None):
    p = base / name
    state = p / 'home/state/boat-offload'
    (state / 'jobs').mkdir(parents=True)
    (state / 'fixture.json').write_text(json.dumps(limits or {}))
    wrapper = p / 'boat'
    wrapper.write_text('#!/bin/sh\nexec python3 ' + shlex.quote(str(fixture)) + ' ' +
                       shlex.quote(str(state)) + ' "$@"\n')
    wrapper.chmod(0o755)
    key = p / 'user/.config/boat/api-key'
    key.parent.mkdir(parents=True)
    key.write_text('boat_fixture_secret')
    if keys_line is not None:
        (p / 'home/config').mkdir(parents=True)
        (p / 'home/config/boat-keys').write_text(shlex.quote(str(key)) + ' ' + keys_line + '\n')
    if ledger is not None:
        (state / 'daily.json').write_text(ledger if isinstance(ledger, str) else json.dumps(ledger))
    env = dict(os.environ, HOME=str(p / 'user'), FM_HOME=str(p / 'home'), FM_BOAT_BIN=str(wrapper))
    return p, state, env


def reserve(env, *args, wait=True):
    argv = ['bash', str(reserve_sh), *args]
    if not wait:
        return subprocess.Popen(argv, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    return subprocess.run(argv, env=env, capture_output=True, text=True, timeout=60)


def outcome(r):
    lines = r.stdout.splitlines()
    assert len(lines) == 1, (r.stdout, r.stderr)
    return json.loads(lines[0])


def refused(r, reason):
    body = outcome(r)
    assert r.returncode == 75, (r.returncode, r.stdout, r.stderr)
    assert body['grant'] is False and set(body) == {'grant', 'reason', 'audit_id'}, body
    assert reason in body['reason'], body
    return body


def audit(state):
    path = state / 'reserve-audit.jsonl'
    return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []


def ledger(state):
    return json.loads((state / 'daily.json').read_text())


paid = {'day_remaining': 0, 'nextStartDollars': 1.0}

# Grant: an included (free) start counts one attempt at zero cost.
p, state, env = case('grant-free', ledger={})
r = reserve(env, '--org', 'mpai')
body = outcome(r)
assert r.returncode == 0, r.stderr
assert set(body) == {'grant', 'audit_id', 'org', 'cost_usd', 'remaining_usd', 'utc_day'}, body
assert body['grant'] is True and body['org'] == 'mpai' and body['utc_day'] == today
assert body['cost_usd'] == 0 and body['remaining_usd'] == 3
assert ledger(state) == {'date': today, 'attempts': 1, 'paid_usd': '0'}
entries = audit(state)
assert len(entries) == 1 and entries[0]['audit_id'] == body['audit_id'] and entries[0]['grant'] is True
print('ok - an included start is granted, counted in the shared ledger and audited')

# Grant: a paid start charges its price and reports the remaining headroom.
p, state, env = case('grant-paid', paid, ledger={'date': today, 'attempts': 4, 'paid_usd': '1.5'})
body = outcome(r := reserve(env, '--org', 'mpai'))
assert r.returncode == 0, r.stderr
assert body['cost_usd'] == 1.0 and body['remaining_usd'] == 0.5, body
assert ledger(state) == {'date': today, 'attempts': 5, 'paid_usd': '2.5'}
print('ok - a paid start charges its price and reports remaining paid headroom')

# Key-file path resolves the same account deterministically.
p, state, env = case('grant-key-path', ledger={})
key = Path(env['HOME']) / '.config/boat/api-key'
body = outcome(r := reserve(env, '--org', str(key)))
assert r.returncode == 0 and body['org'] == 'mpai', (r.stdout, r.stderr)
print('ok - a configured key-file path resolves to the same account')

# Exhausted: no paid headroom under the cap refuses and leaves the ledger alone.
p, state, env = case('exhausted', paid, ledger={'date': today, 'attempts': 9, 'paid_usd': '2.5'})
before = (state / 'daily.json').read_text()
body = refused(reserve(env, '--org', 'mpai'), 'paid daily cap reached')
assert (state / 'daily.json').read_text() == before
assert audit(state)[-1]['audit_id'] == body['audit_id'] and audit(state)[-1]['grant'] is False
print('ok - exhausted paid headroom refuses without charging and is audited')

# Unknown cost refuses.
p, state, env = case('unknown-cost', {'nextStartDollars': 'free'}, ledger={})
refused(reserve(env, '--org', 'mpai'), 'start cost unknown')
assert ledger(state) == {}
print('ok - an unknown start cost refuses')

# Unknown and missing org refuse.
p, state, env = case('unknown-org', ledger={})
refused(reserve(env, '--org', 'other'), 'org unknown')
refused(reserve(env, '--org', '/no/such/key'), 'org unknown')
refused(reserve(env), 'org missing')
assert ledger(state) == {} and len(audit(state)) == 3
print('ok - unknown and missing orgs refuse and are audited')

# Missing and corrupt ledgers refuse.
p, state, env = case('missing-ledger')
refused(reserve(env, '--org', 'mpai'), 'ledger missing')
assert not (state / 'daily.json').exists()
for index, corrupt in enumerate(('{not json', '[]', json.dumps({'date': today, 'attempts': 'x'}),
                                 json.dumps({'date': today, 'attempts': 1, 'paid_usd': 'nan'}))):
    p, state, env = case('corrupt-ledger-' + str(index), ledger=corrupt)
    refused(reserve(env, '--org', 'mpai'), 'corrupt' if index < 3 else 'invalid recorded paid spend')
    assert (state / 'daily.json').read_text() == corrupt
print('ok - missing and corrupt ledgers refuse without rewriting them')

# FM_HOME must be explicit.
refused(reserve(dict(env, FM_HOME='')), 'FM_HOME must be explicit')
print('ok - an implicit FM_HOME refuses')

# Stop marker refuses reserve and fresh run admission alike.
p, state, env = case('stop', ledger={})
(state / 'STOP').write_text('')
refused(reserve(env, '--org', 'mpai'), 'stop marker present')
assert ledger(state) == {}
work = p / 'work'
work.mkdir()
for args in (['init', '-q'], ['config', 'user.email', 'f@example.invalid'], ['config', 'user.name', 'F']):
    subprocess.run(['git', '-C', str(work), *args], check=True)
(work / 'f.txt').write_text('x\n')
subprocess.run(['git', '-C', str(work), 'add', '.'], check=True)
subprocess.run(['git', '-C', str(work), 'commit', '-qm', 'f'], check=True)
run = subprocess.run(['bash', str(repo / 'bin/fm-boat-run.sh'), 'run', '--worktree', str(work),
                      '--output', str(p / 'out'), '--', 'true'],
                     env=env, capture_output=True, text=True, timeout=60)
assert run.returncode == 75, (run.returncode, run.stderr)
assert json.loads((p / 'out/result.json').read_text())['error'] == 'Boat stop marker present'
calls = (state / 'calls.jsonl').read_text() if (state / 'calls.jsonl').exists() else ''
assert '"new"' not in calls and ledger(state) == {}
print('ok - the stop marker refuses both reserve and fresh run admission')

# Lock timeout is bounded and refuses.
p, state, env = case('lock-timeout', ledger={})
with (state / 'admission.lock').open('a') as handle:
    fcntl.flock(handle, fcntl.LOCK_EX)
    refused(reserve(env, '--org', 'mpai', '--lock-timeout', '0.3'), 'lock timeout')
refused(reserve(env, '--org', 'mpai', '--lock-timeout', '0'), 'lock timeout must be')
assert ledger(state) == {}
print('ok - a held admission lock times out into a refusal without charging')

# N concurrent reservations yield exactly the headroom's worth of grants.
p, state, env = case('concurrent', paid, ledger={'date': today, 'attempts': 0, 'paid_usd': '0'})
procs = [reserve(env, '--org', 'mpai', '--lock-timeout', '50', wait=False) for _ in range(8)]
results = []
for proc in procs:
    out, err = proc.communicate(timeout=120)
    results.append((proc.returncode, json.loads(out.strip()), err))
grants = [b for code, b, _ in results if code == 0 and b['grant'] is True]
refusals = [b for code, b, _ in results if code == 75 and b['grant'] is False]
assert len(grants) == 3 and len(refusals) == 5, results
assert all(b['reason'] == 'paid daily cap reached' for b in refusals), refusals
assert sorted(b['remaining_usd'] for b in grants) == [0, 1, 2]
assert ledger(state) == {'date': today, 'attempts': 3, 'paid_usd': '3.0'}
assert len(audit(state)) == 8 and len({e['audit_id'] for e in audit(state)}) == 8
print('ok - eight concurrent reservations grant exactly the three starts of headroom')
PY
