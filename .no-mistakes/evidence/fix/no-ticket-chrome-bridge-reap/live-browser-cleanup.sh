#!/usr/bin/env bash
set -euo pipefail
ROOT=$PWD
EVIDENCE=~/.no-mistakes/evidence/01M8XVXVCEQR2W9K3FN8ENJA6B
LAB="$ROOT/.live-browser/lab"
. bin/fm-chrome-bridge-lib.sh
[ -f "$LAB/.fm-lab-home" ] || bin/fm-lab-home.sh create "$LAB"
TASK=$(fm_chrome_bridge_session_name "$LAB" task-x1)
NEIGHBOR=$(fm_chrome_bridge_session_name "$LAB" neighbor)
TOOL=$(command -v chrome-devtools-axi)
export TMPDIR="$ROOT/.live-browser/tmp"
run_browser() { env -u CHROME_DEVTOOLS_AXI_PORT -u CHROME_DEVTOOLS_AXI_BROWSER_URL -u CHROME_DEVTOOLS_AXI_AUTO_CONNECT HOME="$ROOT/.live-browser/home" CHROME_DEVTOOLS_AXI_SESSION="$1" CHROME_DEVTOOLS_AXI_CHROME_ARGS=--no-sandbox "$TOOL" "${@:2}"; }
cleanup() {
  run_browser "$TASK" stop || true
  run_browser "$NEIGHBOR" stop || true
  run_browser fm-live-probe stop || true
}
trap cleanup EXIT
fm_chrome_bridge_install_shim "$LAB/shim" "$TASK"
printf 'Task session: %s\nNeighbor session: %s\n' "$TASK" "$NEIGHBOR"
env -u CHROME_DEVTOOLS_AXI_BROWSER_URL -u CHROME_DEVTOOLS_AXI_AUTO_CONNECT HOME="$ROOT/.live-browser/home" PATH="$LAB/shim:$PATH" CHROME_DEVTOOLS_AXI_SESSION=wrong-session CHROME_DEVTOOLS_AXI_PORT=9224 CHROME_DEVTOOLS_AXI_CHROME_ARGS=--no-sandbox chrome-devtools-axi open 'data:text/html,<title>Task browser</title><h1>Task browser</h1>'
run_browser "$NEIGHBOR" open 'data:text/html,<title>Neighbor browser</title><h1>Neighbor browser</h1>'
run_browser "$TASK" eval document.title
run_browser "$NEIGHBOR" eval document.title
# Session files are the bridge's public persisted ownership record.
python3 - "$ROOT/.live-browser/home" "$TASK" "$NEIGHBOR" "$EVIDENCE/before-processes.json" <<'PY'
import json,os,sys,subprocess
home,task,neighbor,out=sys.argv[1:]
rows={}
allps={int(a[0]):(int(a[1]),a[2]) for l in subprocess.check_output(['ps','-eo','pid=,ppid=,args='],text=True).splitlines() if len(a:=l.strip().split(None,2))==3}
for name in [task,neighbor]:
    pid=json.load(open(f'{home}/.chrome-devtools-axi/sessions/{name}/bridge.pid'))['pid']
    descendants={pid}
    for _ in range(20):
        descendants.update(p for p,(pp,c) in allps.items() if pp in descendants)
    assert len(descendants)>2
    rows[name]=[{'pid':p,'ppid':allps[p][0],'command':allps[p][1]} for p in sorted(descendants)]
    print(name,'bridge',pid,'session',os.getsid(pid),'cwd',os.readlink(f'/proc/{pid}/cwd'),'processes',len(descendants))
    assert any('chrome' in allps[p][1].lower() for p in descendants if p!=pid)
json.dump(rows,open(out,'w'),indent=2)
PY
mkdir -p "$LAB/data/task-x1"
printf 'Browser cleanup live report.\n' > "$LAB/data/task-x1/report.md"
cat > "$LAB/state/task-x1.meta" <<EOF
window=fm-lab-browser:fm-task-x1
endpoint_task_id=task-x1
spawn_gen=live-browser-proof
worktree=$ROOT/.live-browser/gone
project=$LAB/projects/demo
kind=scout
mode=no-mistakes
decisions_reviewed=1
EOF
touch "$LAB/state/.last-watcher-beat"
. "$ROOT/bin/fm-tasks-axi-lib.sh"
. "$ROOT/bin/fm-backlog-transition-lib.sh"
fm_backlog_close_marker_write "$LAB/state" task-x1 "$LAB/data" live-browser-proof --note "local main"
cp "$LAB/state/task-x1.meta" "$LAB/saved.meta"
sed '/^worktree=/d' "$LAB/saved.meta" > "$LAB/state/task-x1.meta"
set +e
env -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE TMUX="$ROOT/.b,0,0" HOME="$ROOT/.live-browser/home" FM_HOME="$LAB" "$ROOT/bin/fm-teardown.sh" task-x1
refusal=$?
set -e
[ "$refusal" -ne 0 ]
[ -f "$LAB/state/task-x1.meta" ]
[ ! -e "$LAB/state/task-x1.backlog-close" ]
run_browser "$TASK" eval document.title
printf 'Early cleanup refusal retained the live browser and task record, and cleared the pending close.\n'
cp "$LAB/saved.meta" "$LAB/state/task-x1.meta"
env -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE TMUX="$ROOT/.b,0,0" HOME="$ROOT/.live-browser/home" FM_HOME="$LAB" CHROME_DEVTOOLS_AXI_SESSION=wrong-session CHROME_DEVTOOLS_AXI_PORT=9224 "$ROOT/bin/fm-teardown.sh" task-x1
[ ! -f "$LAB/state/task-x1.meta" ]
python3 - "$EVIDENCE/before-processes.json" "$TASK" <<'PY'
import json,sys,os,time
rows=json.load(open(sys.argv[1]))
for _ in range(50):
    alive=[]
    for p in rows[sys.argv[2]]:
        try:
            stat=open(f'/proc/{p["pid"]}/stat').read().split(') ',1)[1].split()[0]
            if stat!='Z': alive.append(p)
        except FileNotFoundError: pass
    if not alive:break
    time.sleep(.1)
assert not alive,alive
print('All recorded task bridge/MCP/Chrome processes exited.')
PY
run_browser "$NEIGHBOR" eval document.title
HOME="$ROOT/.live-browser/home" fm_chrome_bridge_stop "$LAB" task-x1
printf 'Retry stop succeeded; neighboring browser remained usable.\n'
