#!/usr/bin/env bash
# Behavior tests for the detached home watcher (config/detached-home-watcher).
#
# The switch ships off. These cases drive the real Stop hook and the real arm
# against a stub watcher and a fake t3, in a fixture primary checkout:
#   - switch on: a session process-group TERM leaves the watcher running
#   - a new session and a direct arm attach to that watcher and do not start
#     a second one; killing the attaching arm leaves the watcher
#   - a wake with no Claude process sends once when the thread is idle, and
#     does not send when a turn is running, show fails, send fails, or the
#     thread id cannot be read; the wake queue stays in place
#   - two sessions at once leave one watcher
#   - switch off keeps the watcher in the session process group, so the same
#     TERM stops it
#   - a bounded model (seed 20261231) keeps at most one live watcher and at
#     most one live park, and removing the switch stops the park
#   - a fake systemd-run records one per-home unit launch, a second session
#     does not launch another, and a failing systemd-run still parks
#   - where a real user scope can start, a park launched inside that scope
#     is still alive after the scope ends, and the hand-started home watcher
#     unit is unchanged
# shellcheck disable=SC2016
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-detached-home-watcher)
fm_git_identity fmtest fmtest@example.invalid
command -v jq >/dev/null 2>&1 || fail "jq is required"

FAKEBIN=$(fm_fakebin "$TMP_ROOT/fakebin")
ln -s /bin/bash "$FAKEBIN/claude"
FAKE_CLAUDE="$FAKEBIN/claude"

HOMES=()
SESSION_PIDS=()

kill_session_pid() {
  local pid=$1 pgid
  [ -n "$pid" ] || return 0
  pgid=$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d '[:space:]' || true)
  if [ -n "$pgid" ]; then
    kill -TERM -- -"$pgid" 2>/dev/null || true
  else
    kill -TERM "$pid" 2>/dev/null || true
  fi
  wait "$pid" 2>/dev/null || true
}

cleanup_detached() {
  local home pid
  for pid in "${SESSION_PIDS[@]+"${SESSION_PIDS[@]}"}"; do
    kill_session_pid "$pid"
  done
  for home in "${HOMES[@]+"${HOMES[@]}"}"; do
    if [ -x "$home/bin/fm-watch-arm.sh" ]; then
      FM_HOME="$home" "$home/bin/fm-watch-arm.sh" --stop >/dev/null 2>&1 || true
    fi
  done
  fm_test_cleanup
}
trap cleanup_detached EXIT
trap 'cleanup_detached; exit 130' INT
trap 'cleanup_detached; exit 143' TERM
trap 'cleanup_detached; exit 129' HUP

wait_until() {  # <seconds> <command...>
  local seconds=$1 now deadline
  shift
  now=$(date +%s)
  deadline=$((now + seconds))
  while :; do
    "$@" && return 0
    now=$(date +%s)
    [ "$now" -ge "$deadline" ] && return 1
    sleep 0.1
  done
}

pid_alive() {
  local pid=$1
  case "$pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  kill -0 "$pid" 2>/dev/null
}

# A signal can still be exiting when the next line runs.
# A process that must be gone gets five seconds.
# A process that must still be alive is checked at once.
wait_gone() {  # <pid>
  local pid=$1 now deadline
  now=$(date +%s)
  deadline=$((now + 5))
  while pid_alive "$pid"; do
    now=$(date +%s)
    [ "$now" -ge "$deadline" ] && return 1
    sleep 0.1
  done
}

file_has() {  # <file> <needle>
  [ -f "$1" ] && grep -F -q -- "$2" "$1"
}

send_count() {
  local n=0
  if [ -f "$1" ]; then
    n=$(grep -c '^send$' "$1" 2>/dev/null || true)
  fi
  printf '%s\n' "${n:-0}"
}

dump_home() {
  local dir=$1
  echo "--- hook ---" >&2
  cat "$dir/state/hook.out" 2>/dev/null >&2 || true
  echo "--- scope ---" >&2
  cat "$dir/state/scope.out" 2>/dev/null >&2 || true
  echo "--- park ---" >&2
  cat "$dir/state/.detached-home-watcher.log" 2>/dev/null >&2 || true
  echo "--- delivery ---" >&2
  cat "$dir/state/.detached-home-watcher.delivery" 2>/dev/null >&2 || true
  echo "--- t3 ---" >&2
  cat "$dir/state/t3.log" 2>/dev/null >&2 || true
  echo "--- starts ---" >&2
  cat "$dir/state/watcher-starts" 2>/dev/null >&2 || true
}

fail_home() {
  dump_home "$1"
  fail "$2"
}

install_fixture_scripts() {
  local dir=$1
  mkdir -p "$dir/bin" "$dir/state" "$dir/config" "$dir/t3base"
  cp "$ROOT/bin/fm-claude-stop-autoarm.sh" "$dir/bin/fm-claude-stop-autoarm.sh"
  cp "$ROOT/bin/fm-turnend-guard.sh" "$dir/bin/fm-turnend-guard.sh"
  cp "$ROOT/bin/fm-secondmate-park-lib.sh" "$ROOT/bin/fm-secondmate-parent-lib.sh" "$dir/bin/"
  cp "$ROOT/bin/fm-primary-scope-lib.sh" "$dir/bin/fm-primary-scope-lib.sh"
  cp "$ROOT/bin/fm-supervision-lib.sh" "$dir/bin/fm-supervision-lib.sh"
  cp "$ROOT/bin/fm-wake-lib.sh" "$dir/bin/fm-wake-lib.sh"
  cp "$ROOT/bin/fm-path-lib.sh" "$dir/bin/fm-path-lib.sh"
  cp "$ROOT/bin/fm-load-lib.sh" "$dir/bin/fm-load-lib.sh"
  cp "$ROOT/bin/fm-session-lock-lib.sh" "$dir/bin/fm-session-lock-lib.sh"
  cp "$ROOT/bin/fm-cursor-lib.sh" "$dir/bin/fm-cursor-lib.sh"
  cp "$ROOT/bin/fm-hook-host-lib.sh" "$dir/bin/fm-hook-host-lib.sh"
  cp "$ROOT/bin/fm-lock.sh" "$dir/bin/fm-lock.sh"
  cp "$ROOT/bin/fm-afk-contract.sh" "$dir/bin/fm-afk-contract.sh"
  cp "$ROOT/bin/fm-classify-lib.sh" "$dir/bin/fm-classify-lib.sh"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$dir/bin/fm-timeout-lib.sh"
  cp "$ROOT/bin/fm-supervision-engine-lib.sh" "$dir/bin/fm-supervision-engine-lib.sh"
  cp "$ROOT/bin/fm-gate-refuse-lib.sh" "$dir/bin/fm-gate-refuse-lib.sh"
  cp "$ROOT/bin/fm-watch-arm.sh" "$dir/bin/fm-watch-arm.sh"
  cp "$ROOT/bin/fm-memcap.sh" "$dir/bin/fm-memcap.sh"
  chmod +x "$dir/bin/fm-claude-stop-autoarm.sh" "$dir/bin/fm-watch-arm.sh" \
    "$dir/bin/fm-lock.sh" "$dir/bin/fm-afk-contract.sh" "$dir/bin/fm-memcap.sh"
  cat > "$dir/bin/fm-watch.sh" <<'SH'
#!/usr/bin/env bash
set -u
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=bin/fm-wake-lib.sh
. "$here/fm-wake-lib.sh"
state=${FM_STATE_OVERRIDE:-$FM_HOME/state}
watch_path="$here/fm-watch.sh"
pid=${BASHPID:-$$}
ident=$(fm_pid_identity "$pid") || exit 1
mkdir -p "$state/.watch.lock"
printf '%s\n' "$pid" > "$state/.watch.lock/pid"
printf '%s\n' "$FM_HOME" > "$state/.watch.lock/fm-home"
printf '%s\n' "$watch_path" > "$state/.watch.lock/watcher-path"
printf '%s\n' "$ident" > "$state/.watch.lock/pid-identity"
now=$(date +%s)
printf 'heartbeat_epoch=%s\n' "$now" > "$state/.last-watcher-beat"
printf '%s\n' "$pid" >> "$state/watcher-starts"
bound=$((now + ${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}))
while [ ! -e "$state/release-wake" ]; do
  now=$(date +%s)
  [ "$now" -ge "$bound" ] && exit 0
  printf 'heartbeat_epoch=%s\n' "$now" > "$state/.last-watcher-beat"
  sleep 0.2
done
rm -f "$state/release-wake"
seq=0
if [ -e "$state/reuse-seq" ]; then
  seq=$(cat "$state/.wake-queue.seq" 2>/dev/null || echo 0)
  case "$seq" in ''|*[!0-9]*|0) seq=1 ;; esac
else
  seq=$(cat "$state/.wake-queue.seq" 2>/dev/null || echo 0)
  case "$seq" in ''|*[!0-9]*) seq=0 ;; esac
  seq=$((seq + 1))
fi
printf '%s\n' "$seq" > "$state/.wake-queue.seq"
printf '%s\t%s\tsignal:\tgap\twake\n' "$now" "$seq" >> "$state/.wake-queue"
printf 'signal: gap-wake\n'
exit 0
SH
  cat > "$dir/bin/fake-t3" <<'SH'
#!/usr/bin/env bash
set -u
log=${T3_LOG:-$FM_HOME/state/t3.log}
mode=$(cat "${T3_MODE:-$FM_HOME/state/t3-mode}")
printf '%s\n' "$*" >> "$log"
if [ "${1:-}" = thread ] && [ "${2:-}" = start ]; then
  printf 'start\n' >> "$log"
  exit 1
fi
if [ "${1:-}" = thread ] && [ "${2:-}" = show ]; then
  case "$mode" in
    show-fail) exit 1 ;;
    busy)
      printf '%s\n' '{"thread":{"id":"thread-1","activeRunId":"run-1","pendingRequestCount":0,"status":"running"}}'
      ;;
    *)
      printf '%s\n' '{"thread":{"id":"thread-1","activeRunId":null,"pendingRequestCount":0,"status":"idle"}}'
      ;;
  esac
  exit 0
fi
if [ "${1:-}" = thread ] && [ "${2:-}" = send ]; then
  for arg in "$@"; do
    if [ "$arg" = --wait ]; then
      printf 'wait\n' >> "$log"
      exit 1
    fi
  done
  cat > "${T3_MSG:-$FM_HOME/state/t3-msg}"
  if [ "$mode" = send-fail ]; then
    exit 1
  fi
  printf 'send\n' >> "${T3_SENDS:-$FM_HOME/state/t3-sends}"
  exit 0
fi
exit 1
SH
  chmod +x "$dir/bin/fm-watch.sh" "$dir/bin/fake-t3"
}

make_home() {
  local dir
  dir=$(fm_test_tmproot fm-detached-watcher)
  install_fixture_scripts "$dir"
  git init -q "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  : > "$dir/AGENTS.md"
  : > "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  printf 'idle\n' > "$dir/state/t3-mode"
  : > "$dir/state/t3.log"
  : > "$dir/state/t3-sends"
  : > "$dir/state/t3-msg"
  jq -n --arg home "$dir" --arg binary "$dir/bin/fake-t3" --arg base "$dir/t3base" \
    '{version:1,phase:"confirmed",destination:"t3",home:$home,threadId:"thread-1",binary:$binary,base:$base}' \
    > "$dir/state/.t3-leader-handover.json"
  printf '%s\n' "$dir"
}

enable_switch() {
  printf '1\n' > "$1/config/detached-home-watcher"
}

export_t3() {
  local dir=$1
  export T3_LOG="$dir/state/t3.log"
  export T3_MODE="$dir/state/t3-mode"
  export T3_SENDS="$dir/state/t3-sends"
  export T3_MSG="$dir/state/t3-msg"
}

start_session() {  # <home> <output>
  local dir=$1 out=$2 monitor=0
  case $- in *m*) monitor=1 ;; esac
  set -m
  printf '%s\n' '{"session_id":"sess-detached","stop_hook_active":false}' \
    | FM_HOME="$dir" "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/.lock"
        "$FM_HOME/bin/fm-claude-stop-autoarm.sh"
      ' >"$out" 2>&1 &
  SESSION_PID=$!
  if [ "$monitor" -eq 0 ]; then
    set +m
  fi
  SESSION_PIDS+=("$SESSION_PID")
  SESSION_PGID=
  wait_until 5 bash -c "ps -o pgid= -p $SESSION_PID >/dev/null 2>&1" || true
  SESSION_PGID=$(ps -o pgid= -p "$SESSION_PID" 2>/dev/null | tr -d '[:space:]' || true)
}

pgid_of() {
  ps -o pgid= -p "$1" 2>/dev/null | tr -d '[:space:]' || true
}

watcher_pid_of() {
  cat "$1/state/.watch.lock/pid" 2>/dev/null || true
}

park_pid_of() {
  local line='' file=$1/state/.detached-home-watcher.pid
  [ -f "$file" ] && [ ! -L "$file" ] || return 0
  IFS= read -r line < "$file" || true
  printf '%s\n' "$line"
}

alive_start_count() {
  local dir=$1 pid n=0
  [ -f "$dir/state/watcher-starts" ] || { printf '0\n'; return 0; }
  while IFS= read -r pid; do
    pid_alive "$pid" && n=$((n + 1))
  done < "$dir/state/watcher-starts"
  printf '%s\n' "$n"
}

stop_home() {
  FM_HOME="$1" "$1/bin/fm-watch-arm.sh" --stop >/dev/null 2>&1 || true
}

test_switch_off_dies_with_session() {
  local dir my_pgid watch_pid watch_pgid
  dir=$(make_home)
  HOMES+=("$dir")
  fm_test_track_watcher_state "$dir/state"
  export_t3 "$dir"
  start_session "$dir" "$dir/state/hook.out"
  my_pgid=$(pgid_of "$$")
  [ -n "$SESSION_PGID" ] && [ "$SESSION_PGID" != "$my_pgid" ] \
    || fail_home "$dir" "switch off: session did not leave the test process group"
  wait_until 25 bash -c "test -s '$dir/state/.watch.lock/pid'" \
    || fail_home "$dir" "switch off: watcher did not publish a lock"
  watch_pid=$(watcher_pid_of "$dir")
  watch_pgid=$(pgid_of "$watch_pid")
  [ "$watch_pgid" = "$SESSION_PGID" ] \
    || fail_home "$dir" "switch off: watcher pgid $watch_pgid is not the session pgid $SESSION_PGID"
  [ ! -e "$dir/state/.detached-home-watcher.pid" ] \
    || fail_home "$dir" "switch off: a detached park pid file appeared"
  kill_session_pid "$SESSION_PID"
  wait_gone "$watch_pid" \
    || fail_home "$dir" "switch off: watcher $watch_pid survived the session process group"
  pass "switch off keeps the in-process arm inside the session process group"
}

test_switch_on_survives_and_delivers() {
  local dir my_pgid watch_pid watch_pgid park_pid park_pgid starts arm_pid line sends
  dir=$(make_home)
  HOMES+=("$dir")
  fm_test_track_watcher_state "$dir/state"
  enable_switch "$dir"
  export_t3 "$dir"
  start_session "$dir" "$dir/state/hook.out"
  my_pgid=$(pgid_of "$$")
  [ -n "$SESSION_PGID" ] && [ "$SESSION_PGID" != "$my_pgid" ] \
    || fail_home "$dir" "switch on: session did not leave the test process group"
  wait_until 25 bash -c "test -s '$dir/state/.watch.lock/pid'" \
    || fail_home "$dir" "switch on: watcher did not publish a lock"
  watch_pid=$(watcher_pid_of "$dir")
  watch_pgid=$(pgid_of "$watch_pid")
  park_pid=$(park_pid_of "$dir")
  park_pgid=$(pgid_of "$park_pid")
  if [ -z "$park_pid" ] || ! pid_alive "$park_pid"; then
    fail_home "$dir" "switch on: park is not alive"
  fi
  [ "$watch_pgid" != "$SESSION_PGID" ] \
    || fail_home "$dir" "switch on: watcher stayed in the session process group"
  [ "$park_pgid" != "$SESSION_PGID" ] \
    || fail_home "$dir" "switch on: park stayed in the session process group"
  kill_session_pid "$SESSION_PID"
  pid_alive "$watch_pid" || fail_home "$dir" "switch on: session TERM killed the watcher"
  pid_alive "$park_pid" || fail_home "$dir" "switch on: session TERM killed the park"
  starts=$(wc -l < "$dir/state/watcher-starts" | tr -d '[:space:]')
  [ "$starts" = 1 ] || fail_home "$dir" "switch on: expected one watcher start before attach, saw $starts"

  set +m
  FM_HOME="$dir" FM_GUARD_GRACE=300 "$dir/bin/fm-watch-arm.sh" >"$dir/state/attach.out" 2>&1 &
  arm_pid=$!
  wait_until 15 bash -c "grep -q 'watcher: attached pid=$watch_pid' '$dir/state/attach.out'" \
    || fail_home "$dir" "direct arm did not attach to the live watcher"
  starts=$(wc -l < "$dir/state/watcher-starts" | tr -d '[:space:]')
  [ "$starts" = 1 ] || fail_home "$dir" "direct arm started a second watcher"
  kill -TERM "$arm_pid" 2>/dev/null || true
  wait "$arm_pid" 2>/dev/null || true
  pid_alive "$watch_pid" || fail_home "$dir" "killing the attaching arm killed the watcher"

  export_t3 "$dir"
  start_session "$dir" "$dir/state/hook-next.out"
  sleep 1
  starts=$(wc -l < "$dir/state/watcher-starts" | tr -d '[:space:]')
  [ "$starts" = 1 ] || fail_home "$dir" "a new session started a second watcher"
  [ "$(park_pid_of "$dir")" = "$park_pid" ] || fail_home "$dir" "a new session replaced the park"
  kill_session_pid "$SESSION_PID"

  : > "$dir/state/release-wake"
  wait_until 20 bash -c "grep -q 'outcome=sent' '$dir/state/.detached-home-watcher.delivery' 2>/dev/null" \
    || fail_home "$dir" "idle gap did not send"
  sends=$(send_count "$dir/state/t3-sends")
  [ "$sends" = 1 ] || fail_home "$dir" "idle gap send count is $sends"
  file_has "$dir/state/t3.log" "thread send" || fail_home "$dir" "idle gap did not invoke thread send"
  file_has "$dir/state/t3.log" "thread start" && fail_home "$dir" "gap delivery called thread start"
  file_has "$dir/state/t3.log" "--wait" && fail_home "$dir" "gap delivery passed --wait"
  [ -s "$dir/state/.wake-queue" ] || fail_home "$dir" "idle gap removed the wake queue"
  file_has "$dir/state/t3-msg" "firstmate watcher wake - one supervision event needs a handling turn now." \
    || fail_home "$dir" "idle gap message did not carry the wake banner"

  : > "$dir/state/reuse-seq"
  : > "$dir/state/release-wake"
  wait_until 20 bash -c "grep -q 'outcome=already-posted' '$dir/state/.detached-home-watcher.delivery' 2>/dev/null" \
    || fail_home "$dir" "a second close of the same wake was not recorded as already posted"
  sends=$(send_count "$dir/state/t3-sends")
  [ "$sends" = 1 ] || fail_home "$dir" "the same wake was sent $sends times"

  stop_home "$dir"
  wait_gone "$park_pid" || fail_home "$dir" "home stop left the park alive"
  wait_gone "$watch_pid" || fail_home "$dir" "home stop left the first watcher alive"
  wait_until 10 bash -c "! kill -0 $(park_pid_of "$dir") 2>/dev/null" || true
  pass "switch on survives session TERM, attaches, sends one idle gap wake, and stops with the home"
}

gap_case() {  # <mode> <outcome> <send-count> <label>
  local mode=$1 outcome=$2 expect_sends=$3 label=$4
  local dir
  dir=$(make_home)
  HOMES+=("$dir")
  fm_test_track_watcher_state "$dir/state"
  enable_switch "$dir"
  printf '%s\n' "$mode" > "$dir/state/t3-mode"
  if [ "$mode" = thread-unknown ]; then
    rm -f "$dir/state/.t3-leader-handover.json"
  fi
  export_t3 "$dir"
  start_session "$dir" "$dir/state/hook.out"
  wait_until 25 bash -c "test -s '$dir/state/.watch.lock/pid'" \
    || fail_home "$dir" "$label: watcher did not start"
  kill_session_pid "$SESSION_PID"
  pid_alive "$(watcher_pid_of "$dir")" || fail_home "$dir" "$label: watcher died with the session"
  : > "$dir/state/release-wake"
  wait_until 20 bash -c "grep -q 'outcome=$outcome' '$dir/state/.detached-home-watcher.delivery' 2>/dev/null" \
    || fail_home "$dir" "$label: did not record outcome=$outcome"
  [ "$(send_count "$dir/state/t3-sends")" = "$expect_sends" ] \
    || fail_home "$dir" "$label: send count is not $expect_sends"
  [ -s "$dir/state/.wake-queue" ] || fail_home "$dir" "$label: wake queue was not left in place"
  # send-fail invokes thread send and the fake exits 1 before recording a send.
  # The other zero-send modes must not invoke thread send at all.
  if [ "$expect_sends" = 0 ] && [ "$mode" != send-fail ]; then
    file_has "$dir/state/t3.log" "thread send" && fail_home "$dir" "$label: thread send ran"
  fi
  stop_home "$dir"
  pass "$label"
}

test_two_sessions() {
  local dir first second starts
  dir=$(make_home)
  HOMES+=("$dir")
  fm_test_track_watcher_state "$dir/state"
  enable_switch "$dir"
  export_t3 "$dir"
  start_session "$dir" "$dir/state/hook-a.out"
  first=$SESSION_PID
  wait_until 25 bash -c "test -s '$dir/state/watcher-starts'" \
    || fail_home "$dir" "two sessions: first watcher did not start"
  start_session "$dir" "$dir/state/hook-b.out"
  second=$SESSION_PID
  sleep 2
  starts=$(wc -l < "$dir/state/watcher-starts" | tr -d '[:space:]')
  [ "$starts" = 1 ] || fail_home "$dir" "two sessions started $starts watchers"
  [ "$(alive_start_count "$dir")" = 1 ] || fail_home "$dir" "two sessions left more than one live watcher"
  kill_session_pid "$first"
  kill_session_pid "$second"
  pid_alive "$(watcher_pid_of "$dir")" || fail_home "$dir" "two sessions: watcher died when both sessions were stopped"
  stop_home "$dir"
  pass "two sessions at once leave one watcher"
}

test_model() {
  local dir seed=20261231 step op session="" watch park alive my_pgid
  dir=$(make_home)
  HOMES+=("$dir")
  fm_test_track_watcher_state "$dir/state"
  enable_switch "$dir"
  export_t3 "$dir"
  RANDOM=$seed
  my_pgid=$(pgid_of "$$")
  for step in 1 2 3 4 5 6 7 8; do
    op=$((RANDOM % 3))
    case "$op" in
      0)
        if [ -z "$session" ] || ! pid_alive "$session"; then
          start_session "$dir" "$dir/state/hook-model-$step.out"
          session=$SESSION_PID
          [ "$SESSION_PGID" != "$my_pgid" ] || fail_home "$dir" "model seed $seed step $step stayed in the test group"
          wait_until 25 bash -c "test -s '$dir/state/.watch.lock/pid'" \
            || fail_home "$dir" "model seed $seed step $step did not arm"
        fi
        ;;
      1)
        if [ -n "$session" ] && pid_alive "$session"; then
          watch=$(watcher_pid_of "$dir")
          kill_session_pid "$session"
          session=
          if [ -n "$watch" ]; then
            pid_alive "$watch" || fail_home "$dir" "model seed $seed step $step lost the watcher"
          fi
        fi
        ;;
      2)
        if [ -n "$session" ] && pid_alive "$session"; then
          watch=$(watcher_pid_of "$dir")
          [ -z "$watch" ] || pid_alive "$watch" || fail_home "$dir" "model seed $seed step $step watcher already dead"
        fi
        ;;
    esac
    alive=$(alive_start_count "$dir")
    [ "$alive" -le 1 ] || fail_home "$dir" "model seed $seed step $step had $alive live watchers"
    park=$(park_pid_of "$dir")
    if [ -n "$park" ]; then
      pid_alive "$park" || park=
    fi
  done
  rm -f "$dir/config/detached-home-watcher"
  if [ -n "$session" ] && pid_alive "$session"; then
    kill_session_pid "$session"
  fi
  wait_until 10 bash -c '! kill -0 '"$(park_pid_of "$dir")"' 2>/dev/null' \
    || fail_home "$dir" "model seed $seed: removing the switch left the park running"
  pass "model seed $seed kept one watcher and stopped the park when the switch went off"
}

write_fake_systemd_run() {  # <bin-dir>
  mkdir -p "$1"
  cat > "$1/systemd-run" <<'SH'
#!/usr/bin/env bash
set -u
record=${FM_FAKE_SYSTEMD_RUN_RECORD:?}
{
  printf 'invoke\n'
  for arg in "$@"; do
    printf 'arg %s\n' "$arg"
  done
} >> "$record"
if [ "${FM_FAKE_SYSTEMD_RUN_MODE:-ok}" = fail ]; then
  exit 1
fi
last=
if [ "$#" -gt 0 ]; then
  last=${*: -1}
fi
if [ "$last" = true ]; then
  exit 0
fi
cmd=()
take=0
working_directory=${HOME:-/}
for arg in "$@"; do
  if [ "$take" -eq 1 ]; then
    cmd+=("$arg")
  elif [ "$arg" = -- ]; then
    take=1
  elif [ "${arg#--setenv=}" != "$arg" ]; then
    export "${arg#--setenv=}"
  elif [ "${arg#WorkingDirectory=}" != "$arg" ]; then
    working_directory=${arg#WorkingDirectory=}
  elif [ "${arg#StandardOutput=append:}" != "$arg" ] || [ "${arg#StandardError=append:}" != "$arg" ]; then
    case "${arg#*=append:}" in
      */./*|*/../*|*//*) exit 1 ;;
      /*) ;;
      *) exit 1 ;;
    esac
  fi
done
if [ "${#cmd[@]}" -eq 0 ]; then
  exit 0
fi
(
  cd "$working_directory" || exit 1
  "${cmd[@]}"
) </dev/null >/dev/null 2>&1 &
exit 0
SH
  chmod +x "$1/systemd-run"
}

unit_arg_of() {  # <record>
  local line
  line=$(grep -F -- '--unit=' "$1" | head -n 1 || true)
  printf '%s\n' "${line#arg --unit=}"
}

home_watcher_snapshot() {
  systemctl --user show fm-home-watcher.service \
    -p ActiveState -p MainPID -p NRestarts --no-page 2>/dev/null || true
}

test_watcher_home_identity() {
  local dir other
  dir=$(make_home)
  other=$(make_home)
  HOMES+=("$dir" "$other")
  ln -s "$dir" "$dir/alias"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" bash -s -- "$dir" "$other" <<'SH' \
    || fail_home "$dir" "watcher home equivalence or pid identity validation failed"
. "$1/bin/fm-wake-lib.sh"
cd "$1" || exit 1
fm_watcher_home_matches . "$1" || exit 1
fm_watcher_home_matches "$1" . || exit 1
fm_watcher_home_matches alias "$1" || exit 1
fm_watcher_home_matches "$1" alias || exit 1
fm_watcher_home_matches missing missing || exit 1
if fm_watcher_home_matches missing ./missing; then exit 1; fi
if fm_watcher_home_matches . "$2"; then exit 1; fi
mkdir -p "$STATE/.watch.lock"
printf '%s\n' "$1" > "$STATE/.watch.lock/fm-home"
printf '%s\n' "$1/bin/fm-watch.sh" > "$STATE/.watch.lock/watcher-path"
identity=$(fm_pid_identity "$$") || exit 1
printf '%s\n' "$identity" > "$STATE/.watch.lock/pid-identity"
fm_watcher_lock_matches_pid "$STATE" "$1/bin/fm-watch.sh" "$$" . || exit 1
printf 'wrong-identity\n' > "$STATE/.watch.lock/pid-identity"
if fm_watcher_lock_matches_pid "$STATE" "$1/bin/fm-watch.sh" "$$" .; then exit 1; fi
SH
  pass "watcher home identity accepts physical aliases and preserves pid identity checks"
}

test_relative_home_systemd_launch() {
  local dir record binpath park watch expected working_directory out rc launches arm starts
  dir=$(make_home)
  HOMES+=("$dir")
  fm_test_track_watcher_state "$dir/state"
  enable_switch "$dir"
  export_t3 "$dir"
  record=$dir/state/systemd-run.args
  binpath=$dir/state/fake-systemd-bin
  write_fake_systemd_run "$binpath"
  working_directory=$(pwd -P)
  cd "$dir" || fail "relative home: could not enter fixture"
  FM_ROOT_OVERRIDE=. FM_STATE_OVERRIDE=./state FM_CONFIG_OVERRIDE=./config \
    FM_FAKE_SYSTEMD_RUN_RECORD=$record FM_FAKE_SYSTEMD_RUN_MODE=ok \
    PATH="$binpath:$PATH" start_session . "$dir/state/hook.out"
  wait_until 25 bash -c "test -s '$dir/state/.detached-home-watcher.pid'" \
    || fail_home "$dir" "relative home: park did not publish a pid"
  wait_until 25 bash -c "test -s '$dir/state/.watch.lock/pid'" \
    || fail_home "$dir" "relative home: watcher did not publish a lock"
  park=$(park_pid_of "$dir")
  watch=$(watcher_pid_of "$dir")
  pid_alive "$park" || fail_home "$dir" "relative home: park is not alive"
  pid_alive "$watch" || fail_home "$dir" "relative home: watcher is not alive"
  for expected in "FM_HOME=$dir" "FM_ROOT_OVERRIDE=$dir" "FM_STATE_OVERRIDE=$dir/state" "FM_CONFIG_OVERRIDE=$dir/config"; do
    grep -F -x -q -- "arg --setenv=$expected" "$record" \
      || fail_home "$dir" "relative home: service did not receive canonical $expected"
  done
  grep -F -q -- "arg WorkingDirectory=$dir" "$record" \
    || fail_home "$dir" "relative home: service did not preserve the hook working directory"
  for out in "$dir/state/hook.out" "$dir/state/hook-next.out"; do
    if [ "$out" = "$dir/state/hook-next.out" ]; then
      FM_ROOT_OVERRIDE=. FM_STATE_OVERRIDE=./state FM_CONFIG_OVERRIDE=./config \
        FM_FAKE_SYSTEMD_RUN_RECORD=$record FM_FAKE_SYSTEMD_RUN_MODE=ok \
        PATH="$binpath:$PATH" start_session . "$out"
    fi
    sleep 1
    : > "$dir/state/release-wake"
    wait_until 20 grep -Eq '^(signal:|stale:|check:|heartbeat($|:))' "$out" \
      || fail_home "$dir" "relative home: $out did not receive an actionable wake"
    rc=0
    wait "$SESSION_PID" || rc=$?
    [ "$rc" -eq 0 ] || [ "$rc" -eq 2 ] \
      || fail_home "$dir" "relative home: wake returned unexpected hook status $rc"
    if grep -Eq 'auto-arm FAILED|did not confirm|watcher: FAILED' "$out"; then
      fail_home "$dir" "relative home: $out reported an arm failure"
    fi
    if [ "$(park_pid_of "$dir")" != "$park" ] || ! pid_alive "$park"; then
      fail_home "$dir" "relative home: session replaced or stopped the park"
    fi
  done
  launches=$(grep -c -- '--detached-park' "$record" || true)
  [ "$launches" = 1 ] || fail_home "$dir" "relative home: attaching session launched another park"
  watch=$(watcher_pid_of "$dir")
  starts=$(wc -l < "$dir/state/watcher-starts")
  FM_HOME=. "$dir/bin/fm-watch-arm.sh" >"$dir/state/attach-relative.out" 2>&1 &
  arm=$!
  wait_until 10 file_has "$dir/state/attach-relative.out" "watcher: attached pid=$watch " \
    || fail_home "$dir" "relative home: direct arm did not attach to the parked watcher"
  kill -TERM "$arm" 2>/dev/null || true
  wait "$arm" 2>/dev/null || true
  if grep -q 'watcher: FAILED' "$dir/state/attach-relative.out"; then
    fail_home "$dir" "relative home: direct arm reported failure"
  fi
  [ "$(wc -l < "$dir/state/watcher-starts")" = "$starts" ] \
    || fail_home "$dir" "relative home: direct arm started another watcher"
  sleep 2
  rc=0
  printf '%s\n' '{"stop_hook_active":false,"session_id":"sess-claude-mode"}' \
    | CLAUDECODE=1 FM_HOME=. FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=0 FM_CLAUDE_AUTOARM_EPOCH_FRESH=1 \
      bash "$dir/bin/fm-turnend-guard.sh" --claude >"$dir/state/guard-relative.out" 2>&1 || rc=$?
  [ "$rc" -eq 0 ] && [ ! -s "$dir/state/guard-relative.out" ] \
    || fail_home "$dir" "relative home: guard did not recognize healthy supervision"
  [ ! -e "$dir/state/.claude-autoarm-failure-alarmed" ] \
    || fail_home "$dir" "relative home: guard wrote a failure alarm"
  if [ "$(watcher_pid_of "$dir")" != "$watch" ] || ! pid_alive "$watch"; then
    fail_home "$dir" "relative home: direct arm or guard replaced or stopped the watcher"
  fi
  if [ "$(park_pid_of "$dir")" != "$park" ] || ! pid_alive "$park"; then
    fail_home "$dir" "relative home: direct arm or guard replaced or stopped the park"
  fi
  cd "$working_directory" || fail "relative home: could not restore working directory"
  stop_home "$dir"
  pass "relative home sessions receive actionable wakes and attach to the same healthy park"
}

test_fake_systemd_run_records_one_launch_per_home() {
  local dir other record binpath saved_path unit_a unit_b launches park
  local saved_record saved_mode first second other_session watch
  saved_path=$PATH
  saved_record=${FM_FAKE_SYSTEMD_RUN_RECORD:-}
  saved_mode=${FM_FAKE_SYSTEMD_RUN_MODE:-}
  dir=$(make_home)
  other=$(make_home)
  HOMES+=("$dir" "$other")
  fm_test_track_watcher_state "$dir/state"
  fm_test_track_watcher_state "$other/state"
  enable_switch "$dir"
  enable_switch "$other"
  export_t3 "$dir"
  record=$dir/state/systemd-run.args
  binpath=$dir/state/fake-systemd-bin
  write_fake_systemd_run "$binpath"
  : > "$record"
  export FM_FAKE_SYSTEMD_RUN_RECORD=$record
  export FM_FAKE_SYSTEMD_RUN_MODE=ok
  export PATH="$binpath:$saved_path"
  start_session "$dir" "$dir/state/hook.out"
  first=$SESSION_PID
  wait_until 25 bash -c "test -s '$dir/state/.detached-home-watcher.pid'" \
    || fail_home "$dir" "fake systemd-run: park did not publish a pid"
  park=$(park_pid_of "$dir")
  pid_alive "$park" || fail_home "$dir" "fake systemd-run: park is not alive"
  launches=$(grep -c -- '--detached-park' "$record" || true)
  [ "$launches" = 1 ] || fail_home "$dir" "fake systemd-run: expected one park launch, saw $launches"
  grep -F -q -- '--user' "$record" || fail_home "$dir" "fake systemd-run: launch missed --user"
  grep -F -q -- '--collect' "$record" || fail_home "$dir" "fake systemd-run: launch missed --collect"
  grep -F -q -- 'Restart=on-failure' "$record" || fail_home "$dir" "fake systemd-run: launch missed Restart=on-failure"
  grep -F -q -- "--setenv=FM_HOME=$dir" "$record" \
    || fail_home "$dir" "fake systemd-run: launch missed this home"
  unit_a=$(unit_arg_of "$record")
  case "$unit_a" in
    fm-detached-park-*) ;;
    *) fail_home "$dir" "fake systemd-run: unit is '$unit_a'" ;;
  esac

  start_session "$dir" "$dir/state/hook-next.out"
  second=$SESSION_PID
  sleep 1
  launches=$(grep -c -- '--detached-park' "$record" || true)
  [ "$launches" = 1 ] || fail_home "$dir" "fake systemd-run: a second session launched again ($launches)"
  [ "$(park_pid_of "$dir")" = "$park" ] || fail_home "$dir" "fake systemd-run: a second session replaced the park"
  kill_session_pid "$first"
  kill_session_pid "$second"
  stop_home "$dir"
  wait_gone "$park" || fail_home "$dir" "fake systemd-run: stop left the park alive"

  cat > "$binpath/systemctl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_HOME/state/systemctl.calls"
case "$2" in
  show) printf '0\n' ;;
  stop) exit 0 ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$binpath/systemctl"
  local record_state dead
  sleep 0 &
  dead=$!
  wait "$dead"
  for record_state in missing dead malformed symlink mismatched; do
    rm -f "$dir/state/.detached-home-watcher.pid"
    case "$record_state" in
      dead) printf '%s\nstale-identity\n' "$dead" > "$dir/state/.detached-home-watcher.pid" ;;
      malformed) printf 'invalid\n' > "$dir/state/.detached-home-watcher.pid" ;;
      symlink) ln -s "$dir/state/absent" "$dir/state/.detached-home-watcher.pid" ;;
      mismatched) printf '%s\nstale-identity\n' "$$" > "$dir/state/.detached-home-watcher.pid" ;;
    esac
    : > "$dir/state/systemctl.calls"
    FM_HOME="$dir" "$dir/bin/fm-watch-arm.sh" --stop >"$dir/state/stop.out" 2>&1 \
      || fail_home "$dir" "public stop failed for $record_state pid record"
    [ "$(cat "$dir/state/systemctl.calls")" = "--user stop $unit_a" ] \
      || fail_home "$dir" "stop did not cancel the owned unit for $record_state pid record"
  done

  rm -f "$dir/config/detached-home-watcher" "$dir/state/.watch.lock/pid"
  start_session "$dir" "$dir/state/hook-in-process.out"
  first=$SESSION_PID
  wait_until 25 bash -c "test -s '$dir/state/.watch.lock/pid'" \
    || fail_home "$dir" "in-process watcher did not publish a lock"
  watch=$(watcher_pid_of "$dir")
  wait_until 5 pid_alive "$watch" || fail_home "$dir" "in-process watcher is not alive"
  : > "$dir/state/.afk"
  : > "$dir/state/systemctl.calls"
  start_session "$dir" "$dir/state/hook-afk.out"
  wait "$SESSION_PID" || fail_home "$dir" "AFK stand-down failed with no pid record"
  [ "$(cat "$dir/state/systemctl.calls")" = "--user stop $unit_a" ] \
    || fail_home "$dir" "AFK stand-down did not cancel the owned unit with no pid record"
  pid_alive "$watch" || fail_home "$dir" "AFK stand-down stopped the in-process watcher"
  kill_session_pid "$first"

  record=$other/state/systemd-run.args
  : > "$record"
  export FM_FAKE_SYSTEMD_RUN_RECORD=$record
  export_t3 "$other"
  start_session "$other" "$other/state/hook.out"
  other_session=$SESSION_PID
  wait_until 25 bash -c "test -s '$other/state/.detached-home-watcher.pid'" \
    || fail_home "$other" "fake systemd-run: second home did not park"
  unit_b=$(unit_arg_of "$record")
  [ -n "$unit_b" ] && [ "$unit_b" != "$unit_a" ] \
    || fail_home "$other" "fake systemd-run: homes shared unit '$unit_b'"
  kill_session_pid "$other_session"
  stop_home "$other"

  : > "$record"
  export FM_FAKE_SYSTEMD_RUN_MODE=fail
  start_session "$other" "$other/state/hook-fallback.out"
  wait_until 25 bash -c "test -s '$other/state/.detached-home-watcher.pid'" \
    || fail_home "$other" "fake systemd-run: fallback did not park"
  park=$(park_pid_of "$other")
  pid_alive "$park" || fail_home "$other" "fake systemd-run: fallback park is not alive"
  if grep -F -q -- '--detached-park' "$record"; then
    fail_home "$other" "fake systemd-run: a failed probe still launched a unit"
  fi
  grep -F -q -- '--scope' "$record" \
    || fail_home "$other" "fake systemd-run: fallback did not probe systemd-run"
  other_session=$SESSION_PID
  kill_session_pid "$other_session"
  stop_home "$other"

  export PATH="$saved_path"
  if [ -n "$saved_record" ]; then
    export FM_FAKE_SYSTEMD_RUN_RECORD=$saved_record
  else
    unset FM_FAKE_SYSTEMD_RUN_RECORD
  fi
  if [ -n "$saved_mode" ]; then
    export FM_FAKE_SYSTEMD_RUN_MODE=$saved_mode
  else
    unset FM_FAKE_SYSTEMD_RUN_MODE
  fi
  pass "fake systemd-run records one unit per home, attaches, and falls back when the probe fails"
}

start_scope_session() {  # <home> <scope-unit>
  local dir=$1 scope=$2 monitor=0
  cat > "$dir/state/scope-session.sh" <<'SH'
#!/usr/bin/env bash
set -u
cd "$FM_HOME" || exit 1
export FM_HOME=. FM_ROOT_OVERRIDE=. FM_STATE_OVERRIDE=./state FM_CONFIG_OVERRIDE=./config
printf '%s\n' '{"session_id":"sess-scope","stop_hook_active":false}' \
  | "$FAKE_CLAUDE" -c '
      printf "%s\n" "$$" > "$FM_HOME/state/.lock"
      "$FM_HOME/bin/fm-claude-stop-autoarm.sh"
    '
SH
  chmod +x "$dir/state/scope-session.sh"
  case $- in *m*) monitor=1 ;; esac
  set -m
  systemd-run --user --scope --collect --unit="$scope" \
    --setenv="FM_HOME=$dir" \
    --setenv="T3_LOG=$dir/state/t3.log" \
    --setenv="T3_MODE=$dir/state/t3-mode" \
    --setenv="T3_SENDS=$dir/state/t3-sends" \
    --setenv="T3_MSG=$dir/state/t3-msg" \
    --setenv="PATH=$PATH" \
    --setenv="HOME=${HOME:-}" \
    --setenv="FAKE_CLAUDE=$FAKE_CLAUDE" \
    -- "$dir/state/scope-session.sh" >"$dir/state/scope.out" 2>&1 &
  SESSION_PID=$!
  if [ "$monitor" -eq 0 ]; then
    set +m
  fi
  SESSION_PIDS+=("$SESSION_PID")
}

test_scope_launcher_cleanup_isolated() {
  local dir binpath launcher
  dir=$(make_home)
  HOMES+=("$dir")
  binpath=$dir/state/fake-scope-bin
  mkdir -p "$binpath"
  printf '#!/usr/bin/env bash\nexec sleep 30\n' > "$binpath/systemd-run"
  chmod +x "$binpath/systemd-run"
  PATH="$binpath:$PATH" start_scope_session "$dir" fm-test-scope
  launcher=$SESSION_PID
  wait_until 5 pid_alive "$launcher" || fail_home "$dir" "scope launcher did not start"
  [ "$(pgid_of "$launcher")" = "$launcher" ] \
    || fail_home "$dir" "scope launcher shares its caller's process group"
  kill_session_pid "$launcher"
  wait_gone "$launcher" || fail_home "$dir" "scope launcher survived cleanup"
  pass "scope launcher cleanup leaves the calling process group alive"
}

test_scope_end_leaves_the_park() {
  local mechanism dir scope park watch cgroup before after unit main
  mechanism=$("$ROOT/bin/fm-memcap.sh" --mechanism 2>/dev/null || true)
  if [ "$mechanism" != cgroup ]; then
    pass "scope survival skipped: this host cannot start a systemd user scope"
    return
  fi
  before=$(home_watcher_snapshot)
  dir=$(make_home)
  HOMES+=("$dir")
  fm_test_track_watcher_state "$dir/state"
  enable_switch "$dir"
  export_t3 "$dir"
  scope=fm-scope-park-$RANDOM-$$
  start_scope_session "$dir" "$scope"
  wait_until 25 bash -c "test -s '$dir/state/.detached-home-watcher.pid'" \
    || fail_home "$dir" "scope: park did not publish a pid"
  wait_until 25 bash -c "test -s '$dir/state/.watch.lock/pid'" \
    || fail_home "$dir" "scope: watcher did not publish a lock"
  park=$(park_pid_of "$dir")
  watch=$(watcher_pid_of "$dir")
  pid_alive "$park" || fail_home "$dir" "scope: park died before the scope ended"
  systemctl --user stop "$scope.scope" >/dev/null 2>&1 \
    || fail_home "$dir" "scope: could not stop the transient scope"
  wait "$SESSION_PID" 2>/dev/null || true
  pid_alive "$park" || fail_home "$dir" "scope: ending the scope killed the park"
  pid_alive "$watch" || fail_home "$dir" "scope: ending the scope killed the watcher"
  cgroup=$(sed -n 's/^0:://p' "/proc/$park/cgroup" 2>/dev/null | head -n 1 || true)
  case "$cgroup" in
    *"$scope"*) fail_home "$dir" "scope: park cgroup still names the dead scope ($cgroup)" ;;
  esac
  case "$cgroup" in
    *fm-detached-park-*) ;;
    *) fail_home "$dir" "scope: park cgroup is not its own unit ($cgroup)" ;;
  esac
  unit=
  main=
  while read -r candidate _; do
    [ -n "$candidate" ] || continue
    main=$(systemctl --user show -p MainPID --value "$candidate" 2>/dev/null || true)
    if [ "$main" = "$park" ]; then
      unit=$candidate
      break
    fi
  done < <(systemctl --user list-units 'fm-detached-park-*.service' --no-legend --no-pager --plain 2>/dev/null || true)
  [ -n "$unit" ] || fail_home "$dir" "scope: no per-home unit owns the park"
  start_scope_session "$dir" "${scope}-again"
  sleep 1
  [ "$(park_pid_of "$dir")" = "$park" ] || fail_home "$dir" "scope: a later session replaced the park"
  systemctl --user stop "${scope}-again.scope" >/dev/null 2>&1 || true
  wait "$SESSION_PID" 2>/dev/null || true
  pid_alive "$park" || fail_home "$dir" "scope: the later session's end killed the park"
  systemctl --user kill --kill-whom=main --signal=KILL "$unit" \
    || fail_home "$dir" "scope: could not crash the isolated park"
  wait_until 5 bash -c '[ "$(systemctl --user show -p SubState --value "$1")" = auto-restart ]' _ "$unit" \
    || fail_home "$dir" "scope: crashed park did not schedule a restart"
  main=$(systemctl --user show -p MainPID --value "$unit")
  [ "$main" = 0 ] || fail_home "$dir" "scope: pending restart still has MainPID=$main"
  rm -f "$dir/state/.detached-home-watcher.pid"
  FM_HOME="$dir" "$dir/bin/fm-watch-arm.sh" --stop >"$dir/state/stop.out" 2>&1 \
    || fail_home "$dir" "scope: public stop failed with no pid record"
  sleep 2
  wait_gone "$park" || fail_home "$dir" "scope: stop left the park alive"
  [ ! -e "$dir/state/.detached-home-watcher.pid" ] \
    || fail_home "$dir" "scope: public stop allowed the park to restart"
  if systemctl --user is-active --quiet "$unit"; then
    fail_home "$dir" "scope: stop left $unit active"
  fi
  after=$(home_watcher_snapshot)
  [ "$before" = "$after" ] || fail_home "$dir" "scope: the hand-started home watcher unit changed"
  pass "a park outlives its scope and public stop cancels a pending restart without a pid record"
}

test_switch_off_dies_with_session
test_switch_on_survives_and_delivers
gap_case busy turn-running 0 "a running turn leaves the wake queued"
gap_case show-fail show-failed 0 "a failed thread read leaves the wake queued"
gap_case send-fail send-failed 0 "a failed send leaves the wake queued"
gap_case thread-unknown thread-unknown 0 "an unknown thread leaves the wake queued"
test_two_sessions
test_model
test_fake_systemd_run_records_one_launch_per_home
test_watcher_home_identity
test_relative_home_systemd_launch
test_scope_launcher_cleanup_isolated
test_scope_end_leaves_the_park
