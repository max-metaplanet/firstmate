#!/usr/bin/env bash
# Cleanup stops one task's detached browser bridge and leaves another session's
# process running. The bridge is not a child of the worker and its cwd is not
# the task copy, which is the shape that outlives a worktree process scan.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-chrome-bridge-lib.sh disable=SC1091
. "$ROOT/bin/fm-chrome-bridge-lib.sh"
fm_git_identity fmtest fmtest@example.invalid

TEARDOWN="$ROOT/bin/fm-teardown.sh"
TMP_ROOT=$(fm_test_tmproot fm-chrome-bridge-reap)
ORPHANS="$TMP_ROOT/orphans"
: > "$ORPHANS"

reap_orphans() {
  local pid
  [ -f "$ORPHANS" ] || return 0
  while read -r pid; do
    [ -n "$pid" ] || continue
    kill -TERM "$pid" 2>/dev/null || true
    kill -KILL "$pid" 2>/dev/null || true
  done < "$ORPHANS"
}
trap 'reap_orphans; fm_test_cleanup' EXIT
trap 'reap_orphans; fm_test_cleanup; exit 130' INT
trap 'reap_orphans; fm_test_cleanup; exit 143' TERM

start_orphan() {  # <pidfile>
  local pidfile=$1 pid
  python3 - "$pidfile" <<'PY'
import os, sys, time
pidfile = sys.argv[1]
if os.fork() > 0:
    os._exit(0)
os.setsid()
if os.fork() > 0:
    os._exit(0)
os.chdir("/")
fd = os.open(pidfile, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
os.write(fd, str(os.getpid()).encode())
os.close(fd)
null = os.open("/dev/null", os.O_RDWR)
os.dup2(null, 0)
os.dup2(null, 1)
os.dup2(null, 2)
while True:
    time.sleep(3600)
PY
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    [ -s "$pidfile" ] && break
    sleep 0.1
  done
  [ -s "$pidfile" ] || fail "detached process did not write $pidfile"
  pid=$(cat "$pidfile")
  printf '%s\n' "$pid" >> "$ORPHANS"
  kill -0 "$pid" 2>/dev/null || fail "detached process $pid is not alive"
  printf '%s\n' "$pid"
}

process_alive() { kill -0 "$1" 2>/dev/null; }

wait_until_dead() {
  local pid=$1
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    process_alive "$pid" || return 0
    sleep 0.1
  done
  return 1
}

make_case() {
  local name=$1 case_dir fakebin
  case_dir="$TMP_ROOT/$name"
  fakebin="$case_dir/fakebin"
  mkdir -p "$case_dir/state" "$case_dir/config" "$case_dir/data" "$case_dir/home/state" "$fakebin"
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = return ] && [ "${FM_REAP_RETURN_RC:-0}" != 0 ]; then
  [ -f "${FM_REAP_CLOSE_MARKER:?}" ] || exit 99
  : > "${FM_REAP_MARKER_OBSERVED:?}"
  exit "$FM_REAP_RETURN_RC"
fi
exit 0
SH
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
if [ -n "${FM_REAP_FAIL_ENDPOINT:-}" ]; then
  case "${1:-}" in
    kill-window) exit 1 ;;
    list-windows) printf '%s\n' "$FM_REAP_FAIL_ENDPOINT"; exit 0 ;;
  esac
fi
if [ "${1:-}" = kill-window ] && [ -n "${FM_REAP_REPLACEMENT_PIDFILE:-}" ]; then
  kill -TERM "$(cat "$FM_REAP_PIDFILE")" 2>/dev/null || true
  cp "$FM_REAP_REPLACEMENT_PIDFILE" "$FM_REAP_PIDFILE"
fi
exit 0
SH
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "pr list") printf '%s\n' "count: 0 (showing first 0)" "pull_requests[]: []" ; exit 0 ;;
  "pr view") echo "error: pull request not found" >&2 ; exit 1 ;;
esac
exit 0
SH
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "pr view") echo "error: pull request not found" >&2 ; exit 1 ;;
esac
exit 0
SH
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$fakebin/chrome-devtools-axi" <<'SH'
#!/usr/bin/env bash
printf '%s %s\n' "${CHROME_DEVTOOLS_AXI_SESSION-unset}" "${CHROME_DEVTOOLS_AXI_PORT-unset}" >> "${FM_REAP_LOG:?}"
if [ "${1:-}" = stop ] && [ "${CHROME_DEVTOOLS_AXI_SESSION-}" = "${FM_REAP_KILL_SESSION-}" ]; then
  if [ -n "${FM_REAP_PIDFILE:-}" ] && [ -s "$FM_REAP_PIDFILE" ]; then
    kill -TERM "$(cat "$FM_REAP_PIDFILE")" 2>/dev/null || true
  fi
fi
if [ "${1:-}" = stop ] && [ "${CHROME_DEVTOOLS_AXI_SESSION-}" = "${FM_REAP_NEIGHBOR_SESSION-}" ]; then
  if [ -n "${FM_REAP_NEIGHBOR_PIDFILE:-}" ] && [ -s "$FM_REAP_NEIGHBOR_PIDFILE" ]; then
    kill -TERM "$(cat "$FM_REAP_NEIGHBOR_PIDFILE")" 2>/dev/null || true
  fi
fi
exit "${FM_REAP_STOP_RC:-0}"
SH
  chmod +x "$fakebin/treehouse" "$fakebin/tmux" "$fakebin/gh-axi" "$fakebin/gh" \
    "$fakebin/no-mistakes" "$fakebin/chrome-devtools-axi"
  git init -q --bare "$case_dir/origin.git"
  git -C "$case_dir/origin.git" symbolic-ref HEAD refs/heads/main
  git clone -q "$case_dir/origin.git" "$case_dir/_seed" 2>/dev/null
  git -C "$case_dir/_seed" -c user.email=t@t -c user.name=t \
    commit -q --allow-empty -m "origin baseline"
  git -C "$case_dir/_seed" push -q origin main
  rm -rf "$case_dir/_seed"
  git clone -q "$case_dir/origin.git" "$case_dir/project"
  git -C "$case_dir/project" remote set-head origin main 2>/dev/null || true
  git -C "$case_dir/project" worktree add -q -b fm/task-x1 "$case_dir/wt" main
  touch "$case_dir/state/.last-watcher-beat"
  printf '%s\n' "$case_dir"
}

run_teardown() {
  local case_dir=$1
  shift
  FM_HOME="$case_dir/home" \
  FM_ROOT_OVERRIDE="$ROOT" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  FM_DATA_OVERRIDE="$case_dir/data" \
  FM_CONFIG_OVERRIDE="$case_dir/config" \
  PATH="${FM_REAP_SHIM_PATH:+$FM_REAP_SHIM_PATH:}$case_dir/fakebin:$PATH" \
  CHROME_DEVTOOLS_AXI_SESSION=default \
  CHROME_DEVTOOLS_AXI_PORT=9224 \
    "$TEARDOWN" task-x1 "$@"
}

run_bootstrap() {
  local case_dir=$1
  FM_HOME="$case_dir/home" \
  FM_ROOT_OVERRIDE="$ROOT" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  FM_DATA_OVERRIDE="$case_dir/data" \
  FM_CONFIG_OVERRIDE="$case_dir/config" \
  FM_BOOTSTRAP_NETWORK=skip \
  PATH="$case_dir/fakebin:$PATH" \
    "$ROOT/bin/fm-bootstrap.sh" 2>&1
}

prepare_scout() {
  local case_dir=$1
  mkdir -p "$case_dir/data/task-x1"
  printf '%s\n' 'Scout report.' > "$case_dir/data/task-x1/report.md"
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=firstmate:fm-task-x1" \
    "endpoint_task_id=task-x1" \
    "worktree=$case_dir/wt" \
    "project=$case_dir/project" \
    "kind=scout" \
    "mode=no-mistakes" \
    "spawn_gen=teardown-test-task-x1" \
    "decisions_reviewed=1"
}

assert_orphan_shape() {
  local pid=$1 label=$2 ppid parent_ppid sid own_sid cwd
  ppid=$(ps -o ppid= -p "$pid" | tr -d ' ')
  parent_ppid=$(ps -o ppid= -p "$ppid" | tr -d ' ')
  sid=$(python3 -c 'import os, sys; print(os.getsid(int(sys.argv[1])))' "$pid") \
    || fail "could not read the session for $label"
  own_sid=$(python3 -c 'import os, sys; print(os.getsid(int(sys.argv[1])))' "$$") \
    || fail "could not read the test session"
  if [ -L "/proc/$pid/cwd" ]; then
    cwd=$(readlink "/proc/$pid/cwd")
  else
    cwd=$(lsof -a -p "$pid" -d cwd -Fn | sed -n 's/^n//p')
  fi
  [ "$ppid" != "$$" ] || fail "$label is still a child of this test"
  [ "$sid" != "$own_sid" ] || fail "$label stayed in this test's session"
  [ "$cwd" = / ] || fail "$label cwd is $cwd, so a worktree scan could see it"
  # Adopted by pid 1, or by the user service manager whose own parent is pid 1.
  # Either way the process is outside the task and a worktree scan cannot own it.
  [ "$ppid" = 1 ] || [ "$parent_ppid" = 1 ] \
    || fail "$label parent $ppid (parent $parent_ppid) is still inside the test"
}

test_session_name_is_stable_and_not_the_shared_default() {
  local home other first second foreign
  home="$TMP_ROOT/name-home"
  other="$TMP_ROOT/other-home"
  mkdir -p "$home" "$other"
  first=$(fm_chrome_bridge_session_name "$home" default) \
    || fail "a task id of default must still name a session"
  second=$(fm_chrome_bridge_session_name "$home" default) || fail "session naming failed on retry"
  foreign=$(fm_chrome_bridge_session_name "$other" default) || fail "a second home must name a session"
  [ "$first" != default ] || fail "the shared default session must not be a task session"
  [ "$first" != "default" ] || fail "session name collided with the task id"
  fm_chrome_bridge_session_valid "$first" || fail "session name $first is not a task session"
  [ "$first" = "$second" ] || fail "the same home and id named $first then $second"
  [ "$first" != "$foreign" ] || fail "two homes named the same session $first"
  ! fm_chrome_bridge_session_name "$home" '../x' >/dev/null 2>&1 \
    || fail "a path-like id was accepted as a task id"
  pass "a task session is stable, distinct per home, and never the shared default"
}

test_shim_forces_the_session_over_a_command_prefix() {
  local home session dir seen parent
  home="$TMP_ROOT/shim-home"
  mkdir -p "$home" "$TMP_ROOT/shim-fake"
  session=$(fm_chrome_bridge_session_name "$home" task-x1) || fail "shim session naming failed"
  dir="$TMP_ROOT/shim"
  fm_chrome_bridge_install_shim "$dir" "$session" || fail "shim install failed"
  parent="$TMP_ROOT/parent-shim"
  fm_chrome_bridge_install_shim "$parent" "$(fm_chrome_bridge_session_name "$home" parent)" \
    || fail "parent shim install failed"
  ln -s "$parent" "$TMP_ROOT/parent-alias"
  cat > "$TMP_ROOT/shim-fake/chrome-devtools-axi" <<'SH'
#!/bin/sh
port=${CHROME_DEVTOOLS_AXI_PORT-unset}
printf '%s %s\n' "${CHROME_DEVTOOLS_AXI_SESSION-unset}" "$port"
SH
  chmod +x "$TMP_ROOT/shim-fake/chrome-devtools-axi"
  seen=$(env -i PATH="$dir:$parent:$TMP_ROOT/parent-alias:$TMP_ROOT/shim-fake" \
    CHROME_DEVTOOLS_AXI_SESSION=not-this-task CHROME_DEVTOOLS_AXI_PORT=9224 \
    "$dir/chrome-devtools-axi") || fail "shim invocation failed"
  seen="$seen
$(env -i PATH="$dir:$parent:$TMP_ROOT/parent-alias:$TMP_ROOT/shim-fake" \
    CHROME_DEVTOOLS_AXI_SESSION=not-this-task CHROME_DEVTOOLS_AXI_PORT=9224 \
    "$dir/chrome-devtools-axi" stop)" || fail "prefixed shim invocation failed"
  # The second line is produced by a command that sets the session and the port
  # itself. The shim has to win both.
  assert_equals "$session unset
$session unset" "$seen" "the shim must force the task session and drop the shared port"
  pass "the bridge shim forces the task session over a per-command override"
}

test_teardown_stops_only_this_task_bridge() {
  local case_dir home session neighbor task_pid neighbor_pid rc
  case_dir=$(make_case reap-ok)
  home="$case_dir/home"
  prepare_scout "$case_dir"
  session=$(fm_chrome_bridge_session_name "$home" task-x1) || fail "task session naming failed"
  neighbor=$(fm_chrome_bridge_session_name "$home" other-task) || fail "neighbor session naming failed"
  [ "$session" != "$neighbor" ] || fail "task and neighbor sessions collided"
  task_pid=$(start_orphan "$case_dir/task.pid")
  neighbor_pid=$(start_orphan "$case_dir/neighbor.pid")
  assert_orphan_shape "$task_pid" "task bridge"
  assert_orphan_shape "$neighbor_pid" "neighbor bridge"
  export FM_REAP_LOG="$case_dir/stop.log" FM_REAP_KILL_SESSION="$session" \
    FM_REAP_PIDFILE="$case_dir/task.pid" FM_REAP_NEIGHBOR_SESSION="$neighbor" \
    FM_REAP_NEIGHBOR_PIDFILE="$case_dir/neighbor.pid" FM_REAP_STOP_RC=0
  fm_chrome_bridge_install_shim "$case_dir/parent-shim" "$neighbor" || fail "parent shim install failed"
  export FM_REAP_SHIM_PATH="$case_dir/parent-shim"
  : > "$FM_REAP_LOG"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "reap-ok: teardown should succeed: $(cat "$case_dir/stderr")"
  wait_until_dead "$task_pid" \
    || fail "reap-ok: task bridge $task_pid outlived teardown; log=$(cat "$FM_REAP_LOG" 2>/dev/null)"
  process_alive "$neighbor_pid" || fail "reap-ok: neighbor bridge was stopped"
  assert_equals "$session unset" "$(cat "$FM_REAP_LOG")" \
    "reap-ok: teardown must stop this task's session and no other"
  [ ! -e "$case_dir/state/task-x1.meta" ] || fail "reap-ok: task record survived a successful cleanup"

  set +e
  FM_HOME="$home" PATH="$case_dir/fakebin:$PATH" \
    CHROME_DEVTOOLS_AXI_SESSION=default CHROME_DEVTOOLS_AXI_PORT=9224 \
    fm_chrome_bridge_stop "$home" task-x1
  rc=$?
  set -e
  expect_code 0 "$rc" "reap-ok: a second stop must succeed after the bridge is gone"
  process_alive "$neighbor_pid" || fail "reap-ok: the retry stopped the neighbor"
  assert_equals "$session unset
$session unset" "$(cat "$FM_REAP_LOG")" \
    "reap-ok: the retry must stop the same session again"
  unset FM_REAP_SHIM_PATH
  pass "cleanup stops the detached task bridge, leaves the neighbor, and a retry succeeds"
}

test_failed_stop_keeps_the_bridge_and_the_task_record() {
  local case_dir home session task_pid rc
  case_dir=$(make_case reap-fail)
  home="$case_dir/home"
  prepare_scout "$case_dir"
  session=$(fm_chrome_bridge_session_name "$home" task-x1) || fail "task session naming failed"
  task_pid=$(start_orphan "$case_dir/task.pid")
  assert_orphan_shape "$task_pid" "task bridge"
  export FM_REAP_LOG="$case_dir/stop.log" FM_REAP_KILL_SESSION="" \
    FM_REAP_PIDFILE="$case_dir/task.pid" FM_REAP_NEIGHBOR_SESSION="" \
    FM_REAP_NEIGHBOR_PIDFILE="" FM_REAP_STOP_RC=1
  : > "$FM_REAP_LOG"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  [ "$rc" -ne 0 ] || fail "reap-fail: teardown reported cleanup after stop failed"
  process_alive "$task_pid" || fail "reap-fail: the bridge died even though stop failed"
  [ -f "$case_dir/state/task-x1.meta" ] || fail "reap-fail: the task record was removed"
  assert_equals "$session unset" "$(cat "$FM_REAP_LOG")" \
    "reap-fail: the failed stop must still have targeted this task's session"
  pass "a failed bridge stop keeps the process and the task record"
}

test_endpoint_cannot_replace_a_stopped_bridge() {
  local case_dir session old_pid replacement_pid rc
  case_dir=$(make_case reap-replacement)
  prepare_scout "$case_dir"
  session=$(fm_chrome_bridge_session_name "$case_dir/home" task-x1) || fail "session naming failed"
  old_pid=$(start_orphan "$case_dir/task.pid")
  replacement_pid=$(start_orphan "$case_dir/replacement.pid")
  export FM_REAP_LOG="$case_dir/stop.log" FM_REAP_KILL_SESSION="$session" \
    FM_REAP_PIDFILE="$case_dir/task.pid" FM_REAP_NEIGHBOR_SESSION="" \
    FM_REAP_NEIGHBOR_PIDFILE="" FM_REAP_STOP_RC=0 \
    FM_REAP_REPLACEMENT_PIDFILE="$case_dir/replacement.pid"
  : > "$FM_REAP_LOG"
  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  unset FM_REAP_REPLACEMENT_PIDFILE
  expect_code 0 "$rc" "replacement: cleanup should succeed: $(cat "$case_dir/stderr")"
  wait_until_dead "$old_pid" || fail "endpoint did not retire the old bridge"
  wait_until_dead "$replacement_pid" || fail "bridge replaced during endpoint close survived cleanup"
  assert_equals "$session unset" "$(cat "$FM_REAP_LOG")" "cleanup must stop the final bridge"
  pass "cleanup stops the replacement bridge after closing the worker endpoint"
}

test_failed_cleanup_keeps_a_recoverable_close() {
  local case_dir session rc failure out
  for failure in stop return; do
    case_dir=$(make_case "reap-backlog-fail-$failure")
    prepare_scout "$case_dir"
    printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' \
      > "$case_dir/data/backlog.md"
    tasks-axi add task-x1 "browser cleanup" --kind scout --file "$case_dir/data/backlog.md" >/dev/null
    tasks-axi start task-x1 --file "$case_dir/data/backlog.md" >/dev/null
    session=$(fm_chrome_bridge_session_name "$case_dir/home" task-x1) || fail "session naming failed"
    export FM_REAP_LOG="$case_dir/stop.log" FM_REAP_KILL_SESSION="" \
      FM_REAP_NEIGHBOR_SESSION="" FM_REAP_STOP_RC=0 FM_REAP_RETURN_RC=0 \
      FM_REAP_CLOSE_MARKER="$case_dir/state/task-x1.backlog-close" \
      FM_REAP_MARKER_OBSERVED="$case_dir/marker-observed"
    case "$failure" in
      stop) FM_REAP_STOP_RC=1 ;;
      return) FM_REAP_RETURN_RC=1 ;;
    esac
    : > "$FM_REAP_LOG"
    set +e
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    [ "$rc" -ne 0 ] || fail "$failure failure was reported as successful"
    if [ "$failure" = stop ]; then
      assert_equals "$session unset" "$(cat "$FM_REAP_LOG")" "backlog cleanup must reach the bridge stop"
    else
      [ -f "$FM_REAP_MARKER_OBSERVED" ] || fail "worktree return did not observe the pending close"
      [ ! -s "$FM_REAP_LOG" ] || fail "bridge stopped before worker cleanup succeeded"
    fi
    [ -f "$case_dir/state/task-x1.meta" ] || fail "$failure failure lost its task identity"
    [ -f "$FM_REAP_CLOSE_MARKER" ] || fail "$failure failure lost its pending close"

    # A session start may not finish the close while the browser cannot be stopped.
    : > "$FM_REAP_LOG"
    FM_REAP_STOP_RC=1
    out=$(run_bootstrap "$case_dir") || fail "$failure: session start failed: $out"
    assert_contains "$out" "could not stop the browser bridge for task-x1" \
      "$failure: session start did not report the failed browser stop"
    [ -f "$case_dir/state/task-x1.meta" ] || fail "$failure: a failed browser stop lost the task record"
    [ -f "$FM_REAP_CLOSE_MARKER" ] || fail "$failure: a failed browser stop lost the pending close"

    : > "$FM_REAP_LOG"
    FM_REAP_STOP_RC=0 FM_REAP_RETURN_RC=0
    if [ "$failure" = stop ]; then
      out=$(run_bootstrap "$case_dir") || fail "$failure: recovery failed: $out"
      assert_contains "$out" "closed the backlog item for task-x1" "recovery did not finish the close"
    else
      run_teardown "$case_dir" > "$case_dir/retry.stdout" 2> "$case_dir/retry.stderr" \
        || fail "retry failed: $(cat "$case_dir/retry.stderr")"
    fi
    assert_equals "$session unset" "$(cat "$FM_REAP_LOG")" "$failure: finishing the close must stop this task's bridge"
    [ ! -e "$case_dir/state/task-x1.meta" ] || fail "$failure: the finished close retained its task record"
    [ ! -e "$FM_REAP_CLOSE_MARKER" ] || fail "$failure: the finished close retained its pending record"
    unset FM_REAP_RETURN_RC FM_REAP_CLOSE_MARKER FM_REAP_MARKER_OBSERVED
  done
  pass "failed stop and failed worktree return keep the pending close until the browser is stopped"
}

test_stale_close_leaves_a_newer_browser_alone() {
  local case_dir out
  case_dir=$(make_case reap-stale-close)
  prepare_scout "$case_dir"
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' > "$case_dir/data/backlog.md"
  tasks-axi add task-x1 "browser cleanup" --kind scout --file "$case_dir/data/backlog.md" >/dev/null
  tasks-axi start task-x1 --file "$case_dir/data/backlog.md" >/dev/null
  (
    . "$ROOT/bin/fm-tasks-axi-lib.sh"
    . "$ROOT/bin/fm-backlog-transition-lib.sh"
    fm_backlog_close_marker_write "$case_dir/state" task-x1 "$case_dir/data" older-generation --note "local main"
  ) || fail "could not seed the older pending close"
  export FM_REAP_LOG="$case_dir/stop.log" FM_REAP_STOP_RC=0
  : > "$FM_REAP_LOG"
  out=$(run_bootstrap "$case_dir") || fail "session start failed: $out"
  [ ! -s "$FM_REAP_LOG" ] || fail "a close from an older run stopped the current run's browser"
  [ -f "$case_dir/state/task-x1.meta" ] || fail "a close from an older run removed the current task record"
  [ ! -e "$case_dir/state/task-x1.backlog-close" ] || fail "the older pending close was kept"
  pass "a pending close from an older run leaves the current browser alone"
}

test_refused_rerun_keeps_an_earlier_pending_close() {
  local case_dir marker before rc
  case_dir=$(make_case reap-refused-rerun)
  prepare_scout "$case_dir"
  marker="$case_dir/state/task-x1.backlog-close"
  (
    . "$ROOT/bin/fm-tasks-axi-lib.sh"
    . "$ROOT/bin/fm-backlog-transition-lib.sh"
    fm_backlog_close_marker_write "$case_dir/state" task-x1 "$case_dir/data" teardown-test-task-x1 --note "local main"
  ) || fail "could not seed the earlier pending close"
  before=$(cat "$marker")
  rm "$case_dir/data/task-x1/report.md"
  export FM_REAP_LOG="$case_dir/stop.log" FM_REAP_STOP_RC=0
  : > "$FM_REAP_LOG"
  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "teardown without a scout report was not refused"
  assert_grep "has no report" "$case_dir/stderr" "teardown was refused for another reason"
  [ -f "$marker" ] || fail "a refused rerun deleted the earlier pending close"
  assert_equals "$before" "$(cat "$marker")" "a refused rerun changed the earlier pending close"
  [ ! -s "$FM_REAP_LOG" ] || fail "a refused rerun stopped the task's browser"
  pass "a refused rerun keeps the earlier pending close"
}

test_long_task_id_names_a_session() {
  local home id session sibling
  home="$TMP_ROOT/long-home"
  mkdir -p "$home"
  id=$(printf 'a%.0s' $(seq 1 65))
  session=$(fm_chrome_bridge_session_name "$home" "$id") || fail "a 65-character task id names no session"
  fm_chrome_bridge_session_valid "$session" || fail "session name $session is not a task session"
  sibling=$(fm_chrome_bridge_session_name "$home" "${id}b") || fail "a 66-character task id names no session"
  [ "$session" != "$sibling" ] || fail "two long ids with the same first 65 characters share a session"
  pass "task ids longer than 64 characters name distinct sessions"
}

test_failed_child_cleanup_keeps_its_pending_close() {
  local case_dir home rc
  case_dir=$(make_case reap-child-fail)
  home="$case_dir/secondmate-home"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects"
  printf '%s\n' task-x1 > "$home/.fm-secondmate-home"
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=firstmate:fm-task-x1" "endpoint_task_id=task-x1" \
    "worktree=$case_dir/wt" "project=$case_dir/project" "kind=secondmate" \
    "home=$home" "spawn_gen=teardown-test-task-x1"
  git -C "$case_dir/project" worktree add -q -b fm/child-a "$case_dir/child-wt" main
  fm_write_meta "$home/state/child-a.meta" \
    "window=firstmate:fm-child-a" "endpoint_task_id=child-a" "kind=ship" \
    "worktree=$case_dir/child-wt" "project=$case_dir/project" \
    "mode=local-only" "spawn_gen=child-generation"
  (
    . "$ROOT/bin/fm-tasks-axi-lib.sh"
    . "$ROOT/bin/fm-backlog-transition-lib.sh"
    fm_backlog_close_marker_write "$home/state" child-a "$home/data" child-generation --note "local main"
  ) || fail "could not seed the child's pending close"
  export FM_REAP_LOG="$case_dir/stop.log" FM_REAP_FAIL_ENDPOINT=fm-child-a
  : > "$FM_REAP_LOG"
  set +e
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  unset FM_REAP_FAIL_ENDPOINT
  [ "$rc" -ne 0 ] || fail "child endpoint failure was reported as successful"
  [ -f "$home/state/child-a.meta" ] || fail "child failure lost the task identity: $(cat "$case_dir/stderr")"
  [ -f "$home/state/child-a.backlog-close" ] || fail "child failure lost its pending close: $(cat "$case_dir/stderr")"
  [ ! -s "$FM_REAP_LOG" ] || fail "child bridge stopped before worker cleanup succeeded"
  pass "child endpoint failure keeps its pending close"
}

test_shim_install_puts_the_mode_after_end_of_options() {
  local home session dir standin real log abs rc mode_dir mode_tool seen
  home="$TMP_ROOT/chmod-order-home"
  mkdir -p "$home"
  session=$(fm_chrome_bridge_session_name "$home" task-x1) \
    || fail "chmod-order session naming failed"
  dir="$TMP_ROOT/chmod-order-shim"
  standin="$TMP_ROOT/macos-chmod"
  log="$TMP_ROOT/chmod-order-argv.log"
  mkdir -p "$standin"
  real=$(command -v chmod) || fail "chmod-order: no chmod on PATH"
  cat > "$standin/chmod" <<'SH'
#!/bin/sh
log=${FM_CHMOD_ARGV_LOG:?}
real=${FM_REAL_CHMOD:?}
printf '%s\n' "$*" >> "$log"
# macOS /bin/chmod accepts "--" only before the mode. After the mode, "--" is a path.
if [ "${1-}" = "--" ]; then
  shift
  exec "$real" "$@"
fi
if [ "${2-}" = "--" ]; then
  printf '%s\n' 'chmod: --: No such file or directory' >&2
  exit 1
fi
printf '%s\n' 'chmod: refusing an invocation that is not "-- <mode> <path>"' >&2
exit 1
SH
  chmod +x "$standin/chmod"
  : > "$log"
  set +e
  FM_CHMOD_ARGV_LOG="$log" FM_REAL_CHMOD="$real" PATH="$standin:$PATH" \
    fm_chrome_bridge_install_shim "$dir" "$session" \
    >"$TMP_ROOT/chmod-order.out" 2>"$TMP_ROOT/chmod-order.err"
  rc=$?
  set -e
  expect_code 0 "$rc" \
    "shim install must succeed when chmod rejects a mode before -- ($(cat "$TMP_ROOT/chmod-order.err"); argv=$(cat "$log"))"
  abs=$(CDPATH='' cd -- "$dir" && pwd -P) || fail "chmod-order: shim dir disappeared"
  mode_dir=$(stat -c %a "$abs" 2>/dev/null || stat -f %Lp "$abs")
  mode_tool=$(stat -c %a "$abs/chrome-devtools-axi" 2>/dev/null || stat -f %Lp "$abs/chrome-devtools-axi")
  [ "$mode_dir" = 700 ] || fail "shim directory mode is $mode_dir, want 700"
  [ "$mode_tool" = 700 ] || fail "shim mode is $mode_tool, want 700"
  seen=$(cat "$log")
  assert_equals "-- 700 $abs
-- 700 $abs/chrome-devtools-axi" "$seen" \
    "shim install must invoke chmod with end-of-options before mode 700"
  pass "shim install puts chmod's end-of-options before mode 700"
}

test_shim_install_puts_the_mode_after_end_of_options
test_session_name_is_stable_and_not_the_shared_default
test_shim_forces_the_session_over_a_command_prefix
test_teardown_stops_only_this_task_bridge
test_failed_stop_keeps_the_bridge_and_the_task_record
test_endpoint_cannot_replace_a_stopped_bridge
test_failed_cleanup_keeps_a_recoverable_close
test_failed_child_cleanup_keeps_its_pending_close
test_stale_close_leaves_a_newer_browser_alone
test_long_task_id_names_a_session
test_refused_rerun_keeps_an_earlier_pending_close
