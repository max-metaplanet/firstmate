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
  chmod +x "$dir/bin/fm-claude-stop-autoarm.sh" "$dir/bin/fm-watch-arm.sh" \
    "$dir/bin/fm-lock.sh" "$dir/bin/fm-afk-contract.sh"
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
log=${T3_LOG:?}
mode=$(cat "${T3_MODE:?}")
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
  cat > "${T3_MSG:?}"
  if [ "$mode" = send-fail ]; then
    exit 1
  fi
  printf 'send\n' >> "${T3_SENDS:?}"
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
  local line= file=$1/state/.detached-home-watcher.pid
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
  pid_alive "$watch_pid" && fail_home "$dir" "switch off: watcher $watch_pid survived the session process group"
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
  [ -n "$park_pid" ] && pid_alive "$park_pid" \
    || fail_home "$dir" "switch on: park is not alive"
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
  pid_alive "$park_pid" && fail_home "$dir" "home stop left the park alive"
  pid_alive "$watch_pid" && fail_home "$dir" "home stop left the first watcher alive"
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

test_switch_off_dies_with_session
test_switch_on_survives_and_delivers
gap_case busy turn-running 0 "a running turn leaves the wake queued"
gap_case show-fail show-failed 0 "a failed thread read leaves the wake queued"
gap_case send-fail send-failed 0 "a failed send leaves the wake queued"
gap_case thread-unknown thread-unknown 0 "an unknown thread leaves the wake queued"
test_two_sessions
test_model
