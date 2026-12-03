import os, pathlib, subprocess, time, json, signal, shutil
R=pathlib.Path.cwd(); V=R/'.v'; E=pathlib.Path('~/.no-mistakes/evidence/01M8XVQ2KXA4057AW1YEJVFS2Y')
real={k:shutil.which(k) for k in ['treehouse','tmux','tasks-axi']}
base=os.environ.copy()
for k in list(base):
 if k.startswith(('FM_','TASKS_AXI_')) or k in ['TMUX','CODEX_HOME','CLAUDE_CONFIG_DIR','NODE_OPTIONS']: base.pop(k,None)
base.update(HOME=str(V/'user'), CODEX_HOME=str(V/'user/.codex'), CLAUDE_CONFIG_DIR=str(V/'user/.claude'), SHELL='/bin/bash', GIT_CONFIG_GLOBAL='/dev/null',GIT_CONFIG_NOSYSTEM='1',GIT_AUTHOR_NAME='Test',GIT_AUTHOR_EMAIL='test@example.invalid',GIT_COMMITTER_NAME='Test',GIT_COMMITTER_EMAIL='test@example.invalid',TMPDIR=str(V/'scratch'),FM_BUILD_LOCK_INSTALL_DIR=str(V/'buildlock'),FM_BUILD_LOCK_FILE=str(V/'buildlock.lock'))
S=str(V/'s'); results=[]
def call(args,env=base,**kw): return subprocess.run([str(x) for x in args],env=env,check=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,**kw).stdout

def run(mode):
 d=V/mode; d.mkdir(); h=d/'home'; p=d/'project'; p.mkdir(); b=d/'bin'; b.mkdir(); id='live-'+mode+'-z22'
 call([R/'bin/fm-lab-home.sh','create',h]); (h/'config/crew-harness').write_text('codex\n'); (h/'state/.last-watcher-beat').touch()
 call(['git','init','-q','-b','main',p]); (p/'README.md').write_text('disposable\n'); call(['git','-C',p,'add','.']); call(['git','-C',p,'commit','-qm','initial']); call(['git','clone','-q','--bare',p,d/'origin.git']); call(['git','-C',p,'remote','add','origin','file://'+str(d/'origin.git')])
 (h/'data'/id).mkdir(); (h/'data'/id/'brief.md').write_text(f'''# Task
## Captain's intent
Validate disposable lifecycle. Exit without changing any files.
## Firstmate spec
Exit immediately without running commands or modifying files.
# Definition of done
Delivery contract: mode=no-mistakes
Ship branch: chore/no-ticket-{id}
Ticket: no-ticket
Commit type: chore
''')
 env=base|{'FM_HOME':str(h),'TREEHOUSE_ROOT':str(d/'pool'),'FM_SPAWN_NO_GUARD':'1','PATH':str(b)+':'+base['PATH'],'LAB_CASE':str(d),'LAB_MODE':mode,'FM_TREEHOUSE_GET_TIMEOUT':'2' if mode=='timeout' else '30'}
 def shim(name,body):
  x=b/name; x.write_text('#!/usr/bin/env bash\nset -eu\n'+body); x.chmod(0o755)
 shim('treehouse',f'''
case " $* " in
 *' get '*) printf '%s %s\\n' "$$" "$PPID" > "$LAB_CASE/pids"; if [ "$LAB_MODE" = timeout ]; then /bin/sleep 15; fi ;;
 *' lease '*)
   if [ "$LAB_MODE" = leasefail ]; then echo 'injected durable lease refusal' >&2; exit 1; fi
   '{real['treehouse']}' "$@"
   touch "$LAB_CASE/leased"
   exit 0 ;;
 *' return '*) printf '%s\\n' "$*" >> "$LAB_CASE/returned" ;;
esac
exec '{real['treehouse']}' "$@"
''')
 shim('tmux',f'''
if [ "$LAB_MODE" = before ] && [ -e "$LAB_CASE/leased" ]; then
  for arg in "$@"; do case "$arg" in 'cd -- '*) echo 'injected pane re-entry refusal' >&2; exit 1 ;; esac; done
fi
if [ "$LAB_MODE" = after ]; then
 for arg in "$@"; do
  case "$arg" in '. '*launch*.sh*)
   findpath=$(git -C "$LAB_CASE/project" worktree list --porcelain | sed -n 's/^worktree //p' | tail -1)
   printf 'worker work\\n' > "$findpath/worker-output"
   touch "$LAB_CASE/launched"
   ;;
  esac
 done
fi
exec '{real['tmux']}' "$@"
''')
 if mode=='after':
  (h/'.tasks.toml').write_text('backend="markdown"\n[markdown]\npath="data/backlog.md"\narchive="data/done-archive.md"\ndone_keep=10\n'); (h/'data/backlog.md').write_text('# Backlog\n\n## In flight\n\n## Queued\n\n## Done\n')
  call([real['tasks-axi'],'add',id,'Lifecycle lab','--kind','ship','--file',h/'data/backlog.md'],env=env)
  shim('tasks-axi',f'''if [ "${{1:-}}" = start ]; then echo start >> "$LAB_CASE/commit-attempts"; echo 'injected backlog commit refusal' >&2; exit 1; fi
exec '{real['tasks-axi']}' "$@"
''')
 log=E/(mode+'.log'); status=d/'status'
 runner=d/'run.sh'; runner.write_text('#!/bin/bash\n'+ '\n'.join('export '+k+'='+__import__('shlex').quote(v) for k,v in env.items() if k not in ['TMUX','BASH_FUNC_module%%'])+'\n'+f'echo $$ > "{d}/spawn-pid"\n'+__import__('shlex').join([str(R/'bin/fm-spawn.sh'),id,str(p),'--mode','no-mistakes','--yolo','off','--ticket','no-ticket','--commit-type','chore'])+f' > "{log}" 2>&1 &\nchild=$!\necho $child > "{d}/child-pid"\nwait $child\necho $? > "{status}"\n')
 call([real['tmux'],'-S',S,'-f','/dev/null','new-session','-d','-s','fm-lab','-x','100','-y','30','-c',R,'/bin/bash --noprofile --norc'],env=env)
 try:
  call([real['tmux'],'-S',S,'send-keys','-t','fm-lab','bash '+str(runner),'Enter'],env=env)
  deadline=time.monotonic()+35; injected=False
  while not status.exists() and time.monotonic()<deadline:
   state=list((d/'pool').glob('.treehouse/*/treehouse-state.json')) if (d/'pool').exists() else []
   entries=json.loads(state[0].read_text()).get('worktrees',[]) if state else []
   if mode in ['cancel','claim'] and entries and (d/'pids').exists() and not injected:
    wt=pathlib.Path(entries[0]['path'])
    if wt.exists():
     if mode=='claim': (wt.parent/'.fm-slot-owner').mkdir(exist_ok=True)
     else:
      # Let real get enter its subshell before interrupting the pending spawn.
      time.sleep(.15); os.kill(int((d/'child-pid').read_text()),signal.SIGTERM)
     injected=True
   time.sleep(.015)
  assert status.exists(), 'spawn completion deadline exceeded'
  rc=int(status.read_text()); text=log.read_text()
  assert (d/'pids').exists(), 'real Treehouse get never started'
  pids=list(map(int,(d/'pids').read_text().split())); checks=[]
  for pid in pids:
   q=subprocess.run(['ps','-p',str(pid),'-o','stat=,args='],text=True,capture_output=True)
   checks.append({'pid':pid,'process':q.stdout.strip() or 'absent'})
   assert not q.stdout.strip() or q.stdout.lstrip().startswith('Z'),checks
  state=list((d/'pool').glob('.treehouse/*/treehouse-state.json')); entries=json.loads(state[0].read_text())['worktrees'] if state else []; wt=pathlib.Path(entries[0]['path']) if entries else d/'absent'; leased=entries[0].get('leased',False) if entries else False
  if mode=='success': assert rc==0 and leased and (h/'state'/f'{id}.meta').exists(),text
  else: assert rc!=0 and not (h/'state'/f'{id}.meta').exists(),text
  if mode=='timeout': assert 'pending acquisition stopped' in text and not entries,text
  if mode=='claim': assert injected and 'could not claim' in text,text
  if mode=='cancel': assert injected,text
  if mode=='leasefail': assert 'could not durably lease' in text and not leased and not (d/'returned').exists(),text
  if mode=='before': assert (d/'returned').exists() and not leased,text
  if mode=='after': assert leased and (wt/'worker-output').read_text()=='worker work\n' and not (d/'returned').exists() and len((d/'commit-attempts').read_text().splitlines())==2,text
  report={'scenario':mode,'spawn_exit':rc,'processes_after_spawn':checks,'leased':leased,'return_called':(d/'returned').exists(),'worker_output_preserved':(wt/'worker-output').exists(),'pane':call([real['tmux'],'-S',S,'list-panes','-a','-F','#{window_name} #{pane_current_path} #{pane_current_command}'],env=env)}
  with log.open('a') as f: f.write('\nDirect observations\n'+json.dumps(report,indent=2)+'\n')
  results.append(report); print(json.dumps(report),flush=True)
 finally:
  subprocess.run([real['tmux'],'-S',S,'kill-server'],env=env,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
for mode in ['success','cancel','claim','leasefail','before','after','timeout']:
 run(mode)
(E/'live-results.json').write_text(json.dumps(results,indent=2)+'\n')
