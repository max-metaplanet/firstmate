import os, pathlib, tempfile, subprocess, json, importlib.util, shutil
root = pathlib.Path.cwd()
evidence = pathlib.Path('~/.no-mistakes/evidence/01M8XPYF2TRHTYA72Q3SDHP6E4')
lab = pathlib.Path(tempfile.mkdtemp(prefix='.seat-validation-', dir=root))
log = (evidence/'seat-cli-transcript.txt').open('w')
def note(s):
    print(s, flush=True)
    log.write(s+'\n'); log.flush()
try:
    home=lab/'user'; fm=lab/'fm'; seats=lab/'seats'
    for d in [home/'.codex', home/'.claude', fm/'config', fm/'state', fm/'data', fm/'projects', seats/'codex-cliproxy', seats/'codex-oauth', seats/'codex-malformed', seats/'codex-wrong-mode']:
        d.mkdir(parents=True, exist_ok=True)
    key={'auth_mode':'apikey','OPENAI_API_KEY':'sk-disposable-validation-no-real-key'}
    for d in [home/'.codex',seats/'codex-cliproxy']:
        (d/'auth.json').write_text(json.dumps(key))
        (d/'config.toml').write_text('openai_base_url = "http://127.0.0.1:8317/v1"\n')
    (seats/'codex-oauth'/'auth.json').write_text('{"auth_mode":"chatgpt","tokens":{}}')
    (seats/'codex-malformed'/'auth.json').write_text('{broken')
    (seats/'codex-wrong-mode'/'auth.json').write_text('{"auth_mode":"APIKEY"}')
    (fm/'config'/'codex-seats-root').write_text(str(seats)+'\n')
    (fm/'config'/'claude-seats-root').write_text(str(lab/'no-claude-seats')+'\n')
    env=os.environ.copy()
    for k in list(env):
        if k.startswith(('FM_', 'CODEX_', 'CLAUDE_', 'GROK_', 'XDG_')) or k in ['OPENAI_API_KEY','OPENAI_BASE_URL','ANTHROPIC_API_KEY']:
            env.pop(k)
    env.update(HOME=str(home), FM_HOME=str(fm), FM_SEAT_LOCK_ROOT=str(lab/'locks'),
               FM_SEAT_BOARD_CACHE_DIR=str(lab/'board'), XDG_CACHE_HOME=str(lab/'cache'),
               XDG_CONFIG_HOME=str(lab/'xdg-config'), XDG_DATA_HOME=str(lab/'xdg-data'),
               XDG_STATE_HOME=str(lab/'xdg-state'), PYTHONDONTWRITEBYTECODE='1', TMPDIR=str(lab))
    def run(args, overrides=None, expected=0, artifact=None):
        e=env.copy()
        for k,v in (overrides or {}).items():
            if v is None: e.pop(k,None)
            else: e[k]=v
        p=subprocess.run(args,env=e,text=True,stdout=subprocess.PIPE,stderr=subprocess.PIPE,timeout=45)
        note('$ '+' '.join(map(str,args)))
        if artifact:
            (evidence/artifact).write_text(p.stdout)
            note('output saved as '+artifact)
        else: note(p.stdout.rstrip())
        if p.stderr: note('stderr: '+p.stderr.rstrip())
        note('exit='+str(p.returncode))
        assert p.returncode==expected,(args,p.returncode,p.stdout,p.stderr)
        return p.stdout
    for selector,value in [('unset',None),('empty',''),('explicit',str(seats/'codex-cliproxy'))]:
        note('SCENARIO profiles with CODEX_HOME '+selector)
        rows=[json.loads(s) for s in run(['bash','bin/fm-seat-renew.sh','--profiles'], {'CODEX_HOME':value}).splitlines()]
        names={r['name'] for r in rows if r['provider']=='codex'}
        assert 'default' not in names and 'codex-cliproxy' not in names
        assert {'codex-oauth','codex-malformed','codex-wrong-mode'} <= names
    spec=importlib.util.spec_from_file_location('locks',root/'bin/fm-seat-lock.py')
    locks=importlib.util.module_from_spec(spec); spec.loader.exec_module(locks)
    os.environ['FM_SEAT_LOCK_ROOT']=env['FM_SEAT_LOCK_ROOT']
    with locks.seat_lock('codex',str(seats/'codex-cliproxy'),exclusive=True) as lease:
        lease.write_state({'outcome':'invalid','invalidLatched':True,'invalidNotified':True,'loginCommand':'codex login'})
    note('SCENARIO API-key renewal after a previous false invalid latch')
    before=(seats/'codex-cliproxy'/'auth.json').read_bytes()
    for args in [['--check','codex-cliproxy'],['codex-cliproxy']]:
        result=json.loads(run(['bash','bin/fm-seat-renew.sh','--provider','codex']+args))
        assert result['state']=='skipped' and not result.get('loginCommand')
    state=json.loads(run(['python3','bin/fm-seat-lock.py','state','--provider','codex','--profile',str(seats/'codex-cliproxy')]))
    assert state['outcome']=='skipped' and state['invalidLatched'] is False and state['invalidNotified'] is False
    queue=fm/'state'/'.wake-queue'
    assert not queue.exists() or not queue.read_text()
    assert before==(seats/'codex-cliproxy'/'auth.json').read_bytes()
    note('No wake emitted; API-key auth.json unchanged.')
    note('SCENARIO OAuth invalid credentials retain personal login guidance')
    result=json.loads(run(['bash','bin/fm-seat-renew.sh','--provider','codex','--check','codex-oauth']))
    assert result['state']=='invalid' and 'codex login' in result['loginCommand']
    note('SCENARIO explicit API-key seat switch')
    out=run(['bash','bin/fm-seat.sh','--provider','codex','switch','codex-cliproxy'])
    assert 'codex login' not in out
    assert (fm/'config'/'codex-seat').read_text().strip()=='codex-cliproxy'
    note('SCENARIO board JSON and rendered HTML do not offer API-key login')
    for selector,value in [('unset',None),('empty',''),('explicit',str(seats/'codex-cliproxy'))]:
        out=run(['bash','bin/fm-seat-board.sh','json'],{'CODEX_HOME':value},artifact='board-'+selector+'.json')
        board=json.loads(out)
        for seat in board['seats']:
            if seat['provider']=='codex' and seat['name'] in ('default','codex-cliproxy'):
                assert seat['attention'] is None and seat['renewal']['state']=='skipped' and seat['renewal']['loginCommand'] is None,seat
    run(['bash','bin/fm-seat-board.sh','render'],artifact='seat-board.html')
    note('ALL TARGETED LIVE CHECKS PASSED')
finally:
    shutil.rmtree(lab)
    log.close()
