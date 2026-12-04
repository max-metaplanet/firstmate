import os, json, pathlib, tempfile, subprocess, shutil
root = pathlib.Path.cwd()
evidence = pathlib.Path('~/.no-mistakes/evidence/01M90ZVYKYTT1WWJ0C4T5AYX96')
lab = pathlib.Path(tempfile.mkdtemp(prefix='.nm-status-', dir=root))
old = root / 'bin/.nm-base-snapshot.sh'
try:
    env = {k:v for k,v in os.environ.items() if not k.startswith('FM_') and k != 'TMUX'}
    env.update(FM_HOME=str(lab/'parent'), FM_ROOT_OVERRIDE=str(lab/'root'), TMUX_TMPDIR=str(lab/'tmux'), TMPDIR=str(lab/'tmp'), FM_SNAPSHOT_PARENT_ACTIVITY_BYTES='800000', FM_SNAPSHOT_PARENT_ACTIVITY_LINES='8', FM_SNAPSHOT_PARENT_ACTIVITY_TIMEOUT='15')
    for home in ['parent','bulk','short','root','tmux','tmp']:
        for d in ['state','data','config','projects']:
            (lab/home/d).mkdir(parents=True)
    for name in ['bulk','short']:
        (lab/name/'.fm-secondmate-home').write_text(name+'\n')
        (lab/name/'AGENTS.md').symlink_to(root/'AGENTS.md')
        (lab/name/'bin').mkdir()
        (lab/name/'data/backlog.md').write_text('## In flight\n\n## Queued\n\n## Done\n')
        e = env | {'FM_HOME':str(lab/name)}
        p = subprocess.run(['bash','bin/fm-fleet-snapshot.sh','--secondmate-home-summary'], env=e, capture_output=True)
        assert p.returncode == 0, p.stderr.decode()
        (lab/name/'state/home-summary.json').write_bytes(p.stdout)
    registry=[]
    notes={}
    for name in ['bulk','short','fallback']:
        home=lab/name
        registry.append(f'- {name} - {name} (home: {home}; scope: test; projects: alpha; added 2026-12-04)\n')
        meta={'window':f'fm-lab-validation:fm-{name}', 'endpoint_task_id':name, 'worktree':str(home), 'project':str(home), 'harness':'codex','kind':'secondmate','mode':'secondmate','yolo':'off','home':str(home),'projects':'alpha'}
        (lab/'parent/state'/f'{name}.meta').write_text(''.join(f'{k}={v}\n' for k,v in meta.items()))
        # Quotes, slashes, tabs and UTF-8 must survive file transport exactly.
        activity=(('a"\\\t雪'*24000)+'ACTIVITY_END') if name!='short' else 'ordinary activity'
        decision=(('n"\\\t雪'*24000)+'DECISION_END') if name!='short' else 'keep the short note intact'
        notes[name]=(activity,decision)
        (lab/'parent/state'/f'{name}.status').write_text(f'working [key=wave]: {activity}\nneeds-decision [key=bulk]: {decision}\n')
    (lab/'parent/data/secondmates.md').write_text(''.join(registry))
    old.write_bytes(subprocess.check_output(['git','show','7a3533135ed9497d5e80bf56fceaf86ce0cf049c:bin/fm-fleet-snapshot.sh']))
    before=subprocess.run(['bash',str(old),'--json'],env=env,capture_output=True)
    (evidence/'before.stderr.txt').write_bytes(before.stderr)
    assert b'Argument list too long' in before.stderr, (before.returncode,before.stderr)
    p=subprocess.run(['bash','bin/fm-fleet-snapshot.sh','--json'],env=env,capture_output=True)
    (evidence/'snapshot.json').write_bytes(p.stdout)
    (evidence/'snapshot.stderr.txt').write_bytes(p.stderr)
    assert p.returncode == 0, p.stderr.decode()
    doc=json.loads(p.stdout)
    rows={r['id']:r for r in doc['secondmate_current']['records']}
    tasks={r['id']:r for r in doc['tasks']}
    checks=[]
    for name,(activity,decision) in notes.items():
        r=rows[name]
        assert tasks[name]['hints']['last_event_text']==f'needs-decision [key=bulk]: {decision}', name
        assert tasks[name]['hints']['open_decisions'][0]['summary']==decision, name
        assert r['parent_event']['note']==decision, name
        assert r['parent_event']['open_decisions'][0]['summary']==decision, name
        assert r['parent_event']['open_activities'][0]['summary']==activity, name
        expected='parent-event-fallback' if name=='fallback' else 'structured-home'
        assert r['provenance']['selected']==expected, (name,r['provenance'])
        if name!='fallback':
            assert r['current']['state']=='no_active_work', r['current']
            assert r['parent_event']['reconciliation']['decisions'][0]['summary']==decision
            assert r['parent_event']['reconciliation']['activities'][0]['summary']==activity
        checks.append({'id':name,'provenance':expected,'note_bytes':len(decision.encode()),'exact_note_preserved':True,'exact_activity_preserved':True,'structured_state':r['current']['state']})
    view=subprocess.run(['bash','bin/fm-fleet-view.sh'],env=env,capture_output=True)
    (evidence/'fleet-view.md').write_bytes(view.stdout)
    (evidence/'fleet-view.stderr.txt').write_bytes(view.stderr)
    assert view.returncode==0,view.stderr.decode()
    for name in notes:
        assert name.encode() in view.stdout
    result={'before_exit':before.returncode,'before_error':before.stderr.decode()[-2000:], 'snapshot_exit':p.returncode,'fleet_view_exit':view.returncode,'checks':checks}
    (evidence/'result.json').write_text(json.dumps(result,ensure_ascii=False,indent=2)+'\n')
    print(json.dumps(result,ensure_ascii=False,indent=2))
finally:
    old.unlink(missing_ok=True)
    shutil.rmtree(lab)
