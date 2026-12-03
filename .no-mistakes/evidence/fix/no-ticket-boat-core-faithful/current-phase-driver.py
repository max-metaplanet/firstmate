import json, os, pathlib, shutil, subprocess, tarfile
repo=pathlib.Path.cwd()
evidence=pathlib.Path('~/.no-mistakes/evidence/01M8XMA86083XN910GEMZGEDKC/current-phase-final')
evidence.mkdir()
lab=repo/'.nm-boat-phase-check'
lab.mkdir()
work=lab/'source'; work.mkdir()
user=lab/'user'; user.mkdir()
home=lab/'home'; home.mkdir()
env={k:v for k,v in os.environ.items() if not k.startswith(('FM_', 'GIT_', 'NO_MISTAKES_'))}
env.update(HOME=str(user), FM_HOME=str(home), GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL='/dev/null', GIT_CEILING_DIRECTORIES=str(lab), PYTHONDONTWRITEBYTECODE='1')
env['TMPDIR']=str(lab)
env['BOAT_NO_UPDATE']='1'
log=[]
def git(*args):
 return subprocess.run(['git','-C',str(work),*args],env=env,check=True,capture_output=True)
def put(name,content):
 path=work/name; path.parent.mkdir(parents=True,exist_ok=True); path.write_text(content)
def launch(label,opts=()):
 output=evidence/label
 command=['bash',str(repo/'bin/fm-boat-run.sh'),'run','--worktree',str(work),'--output',str(output),*opts,'--','bash','-c','echo executed > command-ran']
 result=subprocess.run(command,env=env,capture_output=True,text=True,timeout=30)
 log.append('$ fm-boat-run.sh run '+label+' '+' '.join(opts)+'\nexit='+str(result.returncode)+'\n'+result.stdout+result.stderr)
 data=json.loads((output/'result.json').read_text())
 log.append(json.dumps(data,indent=2))
 return result,data,output
try:
 git('init','-q'); git('config','user.name','Disposable'); git('config','user.email','disposable@example.invalid')
 put('tracked.txt','uploaded source\n')
 put('.npmrc','registry=https://registry.npmjs.org/\n')
 put('.github/tools/jev/vendor/library.txt','vendored input\n')
 put('.env','API_TOKEN=disposable-test-only\n')
 git('add','--force','.'); git('commit','-qm','disposable input'); git('update-ref','refs/remotes/origin/main','HEAD')
 r,data,out=launch('screened-source')
 assert r.returncode==69 and data['kind']=='unavailable' and data['cleanup']=='deleted', data
 assert 'Boat key unavailable' in r.stderr
 with tarfile.open(out/'upload/source.tar.gz') as archive:
  names=archive.getnames()
  log.append('Screened archive members\n'+'\n'.join(names))
  assert '.npmrc' in names and '.github/tools/jev/vendor/library.txt' in names and '.env' not in names
 assert not (work/'command-ran').exists()
 put('.npmrc','//registry.npmjs.org/:_authToken=disposable-test-only\n')
 r,data,out=launch('credential-screen')
 with tarfile.open(out/'upload/source.tar.gz') as archive:
  names=archive.getnames(); assert '.npmrc' not in names and '.env' not in names
  log.append('Credential-bearing .npmrc and .env absent from generated archive. Members\n'+'\n'.join(names))
 assert r.returncode==69 and not (work/'command-ran').exists()
 r,data,out=launch('history-refusal',('--history-depth','1'))
 assert r.returncode==2 and data['kind']=='invalid' and data['cleanup']=='not-created', data
 assert not (work/'command-ran').exists()
 log.append('PASS: selected secret-bearing history refused before allocation or command execution.')
 r,data,out=launch('no-git-attempt')
 assert r.returncode==69 and data['error']=='Boat key unavailable'
 env.update(FM_BOAT_TEST_LOCAL_FALLBACK='0',FM_BOAT_TEST_UNAVAILABLE_WAIT_SECS='0')
 r=subprocess.run(['bash',str(repo/'bin/fm-boat-test-wrapper.sh'),'command -v git >/dev/null 2>&1 && exit 99; printf NO_GIT_COMMAND_EXECUTED'],cwd=work,env=env,capture_output=True,text=True,timeout=30)
 log.append('Wrapper, local fallback disabled\nexit='+str(r.returncode)+'\n'+r.stdout+r.stderr)
 assert r.returncode==69 and 'NO_GIT_COMMAND_EXECUTED' not in r.stdout
 results=list(lab.rglob('boat-*/result.json'))
 assert len(results)==1,results
 shutil.copytree(results[0].parent,evidence/'wrapper-unavailable')
 log.append(results[0].read_text())
finally:
 (evidence/'boat-live-cli.txt').write_text('\n\n'.join(log)+'\n')
 shutil.rmtree(lab)
