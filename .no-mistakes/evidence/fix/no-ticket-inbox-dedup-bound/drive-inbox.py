import os, pathlib, subprocess, tempfile, shutil, time, json, threading
ROOT = pathlib.Path.cwd()
EVIDENCE = pathlib.Path('~/.no-mistakes/evidence/01M8ZQTWA4XKYB64EF526MCFSW')
LAB = pathlib.Path(tempfile.mkdtemp(prefix='.nm-inbox-live-', dir=ROOT))
rows = []
# Oracle: durable enqueue contract and the recorded R1/R2/review-1 decisions.
# Each subprocess executes the unmodified production library; no fake library,
# hash function, record writer, or filesystem implementation is installed.
def call(state, fn, *args, pre=''):
    env = os.environ.copy()
    env.update(FM_HOME=str(LAB/'home'), FM_STATE_OVERRIDE=str(state))
    script = '. "$1"; shift; ' + pre + '\n"$@"'
    start = time.monotonic()
    p = subprocess.run(['bash', '-c', script, '_', str(ROOT/'bin/fm-task-inbox-lib.sh'), fn, str(state), 't1', *args], env=env, capture_output=True, text=True, timeout=30)
    row = dict(function=fn, state=str(state.relative_to(LAB)), args=list(args), exit=p.returncode, stdout=p.stdout, stderr=p.stderr, seconds=round(time.monotonic()-start, 3))
    rows.append(row)
    assert p.returncode == 0, row
    return p.stdout

def enqueue(state, body, mode='', pre=''):
    return pathlib.Path(call(state, 'fm_task_inbox_write_idempotent', body, mode, pre=pre))

def state_for(name):
    s = LAB/name/'state'
    s.mkdir(parents=True)
    return s

def seed(path, body, mode=''):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(('schema=fm-task-inbox.v1\nat=2020-01-01T00:00:00Z\n' + ('delivery=fire-and-forget\n' if mode else '') + '--\n' + body).encode())

def body(path):
    return path.read_bytes().split(b'\n--\n',1)[1]

def complete_index(path):
    data = path.read_bytes()
    assert data.endswith(b'\n'), data[-100:]
    assert data.splitlines()[0] == b'schema=fm-task-inbox-body-index.v1'
    for line in data.splitlines()[1:]:
        h, seq = line.split(b' ')
        assert len(h)==64 and all(c in b'0123456789abcdef' for c in h) and seq.isdigit(), line

results=[]
try:
    s=state_for('large'); inbox=s/'t1.inbox'; handled=inbox/'handled'
    for i in range(1,2001):
        seed(handled/f'{i:03}.msg', 'line 1\nline 2\n' if i==1500 else f'historical steer {i}')
    for name in ('.dedup.killedleft','.dedup.other','.body-index.tmp.killed'):
        (inbox/name).touch()
    new='from-firstmate corr=isolated-request\nnew steer\n'
    rec=enqueue(s,new)
    assert rec==inbox/'2001.msg' and body(rec)==new.encode()
    assert enqueue(s,new)==rec
    for i in (1,1500,2000):
        expected=handled/f'{i:03}.msg'
        assert enqueue(s,body(expected).decode())==expected
    assert not list(inbox.glob('.dedup.*')) and not list(inbox.glob('.body-index.tmp.*'))
    rec.rename(handled/rec.name)
    assert enqueue(s,new)==handled/rec.name
    assert len(list(inbox.rglob('*.msg')))==2001
    complete_index(inbox/'.body-index')
    results.append('PASS large history: 2,000 handled records; cold enqueue, retries, oldest/last/multiline handled bodies, acknowledgement, and stale-temp cleanup; every invocation completed inside 30-second deadline')

    for mode in ('','fire-and-forget'):
        for tail in (b'broken', b'0'*64+b' 001', b'schema=fm-task-inbox-body-index.v1'):
            s=state_for(f'tail-{mode or "ordinary"}-{len(tail)}')
            rec=pathlib.Path(call(s,'fm_task_inbox_write','recover steer',mode))
            index=s/'t1.inbox/.body-index'
            index.write_bytes((b'schema=fm-task-inbox-body-index.v1\n' if len(tail)!=len(b'schema=fm-task-inbox-body-index.v1') else b'')+tail)
            other=enqueue(s,'different steer',mode)
            assert other.name=='002.msg'
            (rec.parent/'handled').mkdir(exist_ok=True)
            rec.rename(rec.parent/'handled'/rec.name)
            assert enqueue(s,'recover steer',mode)==rec.parent/'handled'/rec.name
            assert len(list(rec.parent.rglob('*.msg')))==2
            complete_index(index)
    results.append('PASS interrupted index: partial row, full row without newline, and unterminated schema recover without duplicate ordinary or fire-and-forget delivery; all stored rows end with newline')

    # A DEBUG scheduling barrier performs the real worker acknowledgement rename
    # immediately before a selected production operation. It does not replace
    # that operation or its result.
    for mode in ('','fire-and-forget'):
        for boundary in ('lookup','mode','body'):
            s=state_for(f'ack-{mode or "ordinary"}-{boundary}')
            rec=enqueue(s,'moving steer',mode)
            patterns={
                'lookup': '*\'-f "$dir/$stem.msg"\'*',
                'mode': "'fm_task_inbox_is_fire_and_forget \"$f\"'",
                'body': "'fm_task_inbox_body \"$f\"'",
            }
            pre='''set -T
trap 'case "$BASH_COMMAND" in PATTERN)
  if [ -f "$FM_STATE_OVERRIDE/t1.inbox/001.msg" ]; then
    mv "$FM_STATE_OVERRIDE/t1.inbox/001.msg" "$FM_STATE_OVERRIDE/t1.inbox/handled/" || exit 81
  fi ;;
esac' DEBUG
'''.replace('PATTERN',patterns[boundary])
            # Quote the trap body without nested single quotes.
            trapbody='case "$BASH_COMMAND" in '+patterns[boundary]+') if [ -f "$FM_STATE_OVERRIDE/t1.inbox/001.msg" ]; then mv "$FM_STATE_OVERRIDE/t1.inbox/001.msg" "$FM_STATE_OVERRIDE/t1.inbox/handled/" || exit 81; fi ;; esac'
            import shlex
            pre='set -T; trap '+shlex.quote(trapbody)+' DEBUG;'
            got=enqueue(s,'moving steer',mode,pre=pre)
            assert got==rec.parent/'handled'/rec.name, (boundary,got)
            assert len(list(rec.parent.rglob('*.msg')))==1
    results.append('PASS acknowledgement boundaries: real rename before root lookup, delivery-mode read, and body read returns the handled path without duplicates for both delivery modes')

    # Cold index with a separate actual worker process acknowledging a full
    # inbox while the real Perl index builder is running.
    s=state_for('cold-concurrent-ack'); inbox=s/'t1.inbox'; (inbox/'handled').mkdir(parents=True)
    for i in range(1,2001): seed(inbox/f'{i:03}.msg', f'cold steer {i}')
    env=os.environ.copy(); env['FM_HOME']=str(LAB/'home'); env['FM_STATE_OVERRIDE']=str(s)
    p=subprocess.Popen(['bash','-c','. "$1"; fm_task_inbox_write_idempotent "$2" t1 "cold steer 2000"','_',str(ROOT/'bin/fm-task-inbox-lib.sh'),str(s)],env=env,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
    moved=0
    deadline=time.monotonic()+10
    while not (inbox/'.seq.lock').exists() and p.poll() is None and time.monotonic()<deadline: time.sleep(.001)
    for rec in sorted(inbox.glob('*.msg')):
        rec.rename(inbox/'handled'/rec.name); moved+=1
    out,err=p.communicate(timeout=30)
    rows.append(dict(scenario='cold concurrent worker acknowledgement',exit=p.returncode,stdout=out,stderr=err,moved=moved))
    assert p.returncode==0 and pathlib.Path(out)==inbox/'handled/2000.msg', (out,err)
    assert len(list(inbox.rglob('*.msg')))==2000
    assert enqueue(s,'cold steer 2000')==inbox/'handled/2000.msg'
    results.append('PASS cold index concurrent acknowledgement: separate process enqueued while 2,000 records moved to handled; existing record returned on initial request and retry')

    for mode in ('','fire-and-forget'):
        s=state_for('append-failure-'+(mode or 'ordinary'))
        # Real redirection failure, after durable creation, caused by replacing
        # the index file with a directory at the append boundary.
        trapbody='case "$BASH_COMMAND" in \'printf \\\'%s %s\\n\\\' "$hash" "$stem" >> "$dir/.body-index"\') rm -f "$FM_STATE_OVERRIDE/t1.inbox/.body-index"; mkdir "$FM_STATE_OVERRIDE/t1.inbox/.body-index" ;; esac'
        # Match the append operation using its actual arguments, not source inspection.
        trapbody='case "$BASH_COMMAND" in *\'"$hash" "$stem" >> "$dir/.body-index"\'*) rm -f "$FM_STATE_OVERRIDE/t1.inbox/.body-index"; mkdir "$FM_STATE_OVERRIDE/t1.inbox/.body-index" ;; esac'
        pre='set -T; trap '+shlex.quote(trapbody)+' DEBUG;'
        rec=enqueue(s,'durable steer',mode,pre=pre)
        assert rec==s/'t1.inbox/001.msg' and body(rec)==b'durable steer'
        assert 'body index update failed' in rows[-1]['stderr'] and str(rec) in rows[-1]['stderr'], rows[-1]
        index=rec.parent/'.body-index'; assert index.is_dir(); index.rmdir()
        assert enqueue(s,'durable steer',mode)==rec
        assert len(list(rec.parent.rglob('*.msg')))==1
        complete_index(index)
    results.append('PASS index append I/O failure: real filesystem redirection failure reports warning and returns success with durable path; subsequent enqueue rebuilds missing index and dedups in both delivery modes')

    s=state_for('modes'); ordinary=enqueue(s,'shared body'); fire=enqueue(s,'shared body','fire-and-forget')
    assert ordinary!=fire
    assert enqueue(s,'shared body')==ordinary and enqueue(s,'shared body','fire-and-forget')==fire
    assert enqueue(s,'shared body\n') not in (ordinary,fire)
    assert len(list((s/'t1.inbox').rglob('*.msg')))==3
    results.append('PASS exact-byte and delivery-mode separation: ordinary and fire-and-forget retry independently; trailing newline creates a distinct record')
finally:
    (EVIDENCE/'inbox-live-transcript.json').write_text(json.dumps(dict(results=results,calls=rows),indent=2)+'\n')
    shutil.rmtree(LAB)
for result in results: print(result)
