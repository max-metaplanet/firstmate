#!/usr/bin/env bash
# tests/fm-remote-job-idle-starts.test.sh
# An idle worker whose three lanes each run a real fm-remote-delta-read.sh long
# poll on a quiet state/parent-replies.status starts a bounded number of
# programs, and a line appended to one of those logs reaches its caller within
# 5 seconds through the same worker and lane.
#
# The counter sees every program start in the worker's tree:
#   - a shim for every executable in the system directories, first on the
#     worker's PATH and, as ~/.local/bin, second on each job's composed PATH
#     (after the checkout's own bin), so a program started by name anywhere,
#     including inside an env -i job, logs itself to a path written into it;
#   - BASH_ENV: the worker, its lanes and its heartbeat are bash scripts, and
#     each counts its own start unless a shim just counted it;
#   - a DEBUG trap in those scripts and their subshells for a non-bash program
#     named by a path (/bin/ps, "$ps_bin", /usr/bin/env). Jobs run under env -i,
#     which drops BASH_ENV, so the delta reader is held to programs by name: a
#     static check below fails if it ever names one by path.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

if [ "${BASH_VERSINFO[0]}" -lt 4 ] || { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -lt 1 ]; }; then
  printf 'skip: idle-start sampler needs a fractional builtin read timeout (Bash 4.1+)\n'
  exit 0
fi

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
TMP_ROOT=$(fm_test_tmproot fm-remote-job-idle-starts)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)
REMOTE_ROOT="$TMP_ROOT/remote-root"
ACCOUNT_HOME="$TMP_ROOT/account"
STATE_ROOT="$TMP_ROOT/state"
SHIM="$TMP_ROOT/shims"
EVENTS="$TMP_ROOT/events"
INSTRUMENT="$TMP_ROOT/instrument"
WORKER_BASH=${FM_IDLE_WORKER_BASH:-$BASH}
WORKER_PID=
LANES=3
MEASURE_SECONDS=${FM_IDLE_MEASURE_SECONDS:-30}
# Measured on Boat (Linux, bash 5.2) at 7d6caf06: 315 program starts in the
# 30-second window (178 stat from the delta readers' 0.5-second samples, 102
# ps from the dispatcher's lane identity checks and the heartbeat's ownership
# checks every five seconds, plus chmod, touch, dirname and basename). The
# limit is that measurement plus about 10%.
IDLE_LIMIT=${FM_IDLE_LIMIT:-350}
READER_WAIT=120
SYSTEM_PATH=/usr/bin:/bin:/usr/sbin:/sbin

# The worker leads its own process group (set -m below), which its heartbeat,
# lanes and their output readers inherit; each job runs in the group its lane
# recorded in .claim/group. Stopping is by those recorded IDs only, and every
# wait is bounded: TERM, up to STOP_SECONDS for the worker to exit, then KILL.
STOP_SECONDS=10
WORKER_STOP_DIAG=
job_groups() {
  local group_file group
  for group_file in "$STATE_ROOT"/jobs/job-*/.claim/group; do
    [ -f "$group_file" ] || continue
    IFS= read -r group < "$group_file" 2>/dev/null || continue
    case "$group" in ''|*[!0-9]*) continue ;; esac
    printf '%s\n' "$group"
  done
}
process_tree() {  # <pgid>...: the processes left in these groups
  ps -A -o pid= -o ppid= -o pgid= -o stat= -o args= 2>/dev/null \
    | awk -v groups=" $* " 'index(groups, " " $3 " ")'
}
# Stop the worker and everything it started. Sets WORKER_STOP_DIAG when TERM
# did not end the worker within STOP_SECONDS (it is then killed).
stop_worker_tree() {
  local pid=$WORKER_PID groups group i=0
  [ -n "$pid" ] || return 0
  groups=$(job_groups)
  kill -TERM "$pid" 2>/dev/null || true
  while kill -0 "$pid" 2>/dev/null && [ "$i" -lt "$((STOP_SECONDS * 10))" ]; do
    sleep 0.1
    i=$((i + 1))
  done
  if kill -0 "$pid" 2>/dev/null; then
    # shellcheck disable=SC2086 # one pgid per word
    WORKER_STOP_DIAG="the worker outlived TERM by ${STOP_SECONDS}s"$'\n'"$(process_tree "$pid" $groups)"$'\n'"worker stderr:"$'\n'"$(tail -40 "$TMP_ROOT/worker.err" 2>/dev/null)"
  fi
  kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
  for group in $groups $(job_groups); do
    kill -KILL -- "-$group" 2>/dev/null || true
  done
  # The worker is dead by now (KILL cannot be ignored), so this wait returns.
  wait "$pid" 2>/dev/null || true
  WORKER_PID=
}
cleanup() {
  stop_worker_tree
}
trap cleanup EXIT

# The reader runs under env -i, where only the shims see its starts.
if grep -nE '(^|[[:space:];|&(`"])/(usr/)?s?bin/[A-Za-z]' "$ROOT/bin/fm-remote-delta-read.sh" \
  | grep -vE '^[0-9]+:[[:space:]]*#' >&2; then
  fail "fm-remote-delta-read.sh names a program by path, which this count cannot see inside a job"
fi

mkdir -p "$REMOTE_ROOT/bin" "$ACCOUNT_HOME/.local/bin" "$SHIM"
cp "$ROOT/bin/fm-remote-job-lib.sh" "$ROOT/bin/fm-remote-job-worker.sh" \
  "$ROOT/bin/fm-remote-delta-read.sh" "$REMOTE_ROOT/bin/"
printf 'fixture\n' > "$REMOTE_ROOT/AGENTS.md"
git -C "$REMOTE_ROOT" init -q -b main
git -C "$REMOTE_ROOT" config user.email test@example.com
git -C "$REMOTE_ROOT" config user.name Test
git -C "$REMOTE_ROOT" add AGENTS.md bin
git -C "$REMOTE_ROOT" commit -qm 'idle fixture'

IFS=: read -r -a system_dirs <<< "$SYSTEM_PATH"
for dir in "${system_dirs[@]}"; do
  [ -d "$dir" ] || continue
  for real in "$dir"/*; do
    name=${real##*/}
    case "$name" in ''|*[!A-Za-z0-9._+-]*) continue ;; esac
    [ -f "$real" ] && [ -x "$real" ] || continue
    [ ! -e "$SHIM/$name" ] || continue
    {
      printf '#!/bin/sh\n'
      printf 'printf "program %%s\\n" %s >> %s\n' "$name" "$EVENTS"
      printf 'BUDGET_SHIMMED=%s; export BUDGET_SHIMMED\n' "$name"
      printf 'exec %s "$@"\n' "$real"
    } > "$SHIM/$name"
    chmod +x "$SHIM/$name"
    cp -p "$SHIM/$name" "$ACCOUNT_HOME/.local/bin/$name"
  done
done

cat > "$INSTRUMENT" <<'SH'
case "${BUDGET_SHIMMED-}" in
  "${0##*/}"|bash|sh) ;;
  *) printf 'program %s\n' "${0##*/}" >> "$EVENTS" ;;
esac
unset BUDGET_SHIMMED
budget_debug() {
  local __bd_cmd=$1 __bd_word __bd_name __bd_path __bd_head __bd_i=0 __bd_open __bd_close
  local -a __bd_words=()
  shift
  case "$__bd_cmd" in */*|*'$'*) ;; *) return 0 ;; esac
  read -r -a __bd_words <<< "$__bd_cmd" || true
  while [ "$__bd_i" -lt "${#__bd_words[@]}" ]; do
    __bd_word=${__bd_words[$__bd_i]}
    case "$__bd_word" in
      [A-Za-z_]*=*)
        __bd_name=${__bd_word%%=*}
        case "$__bd_name" in *[!A-Za-z0-9_]*) break ;; esac
        __bd_open=${__bd_word//[!(]/}
        __bd_close=${__bd_word//[!)]/}
        [ "${#__bd_open}" -le "${#__bd_close}" ] || return 0
        ;;
      exec|'!'|command|local) ;;
      -p) [ "$__bd_i" -gt 0 ] && [ "${__bd_words[$((__bd_i - 1))]}" = command ] || break ;;
      *) break ;;
    esac
    __bd_i=$((__bd_i + 1))
  done
  [ "$__bd_i" -lt "${#__bd_words[@]}" ] || return 0
  __bd_word=${__bd_words[$__bd_i]}
  case "$__bd_word" in
    \"*\") __bd_word=${__bd_word#\"}; __bd_word=${__bd_word%\"} ;;
    \'*\') __bd_word=${__bd_word#\'}; __bd_word=${__bd_word%\'} ;;
  esac
  __bd_i=0
  while [ "$__bd_i" -lt 8 ] && [[ "$__bd_word" =~ \$\{?([A-Za-z_][A-Za-z0-9_]*|[0-9@])\}? ]]; do
    __bd_name=${BASH_REMATCH[1]}
    case "$__bd_name" in
      @) __bd_path=${1-} ;;
      0) __bd_path=$0 ;;
      [1-9]) __bd_path=${@:__bd_name:1} ;;
      *) __bd_path=${!__bd_name-} ;;
    esac
    __bd_word=${__bd_word/"${BASH_REMATCH[0]}"/$__bd_path}
    __bd_i=$((__bd_i + 1))
  done
  case "$__bd_word" in */*) ;; *) return 0 ;; esac
  case "$__bd_word" in
    *'$'*|*'`'*) printf 'program ?%s\n' "$__bd_word" >> "$EVENTS"; return 0 ;;
  esac
  [ -f "$__bd_word" ] && [ -x "$__bd_word" ] || return 0
  __bd_head=
  IFS= read -r __bd_head < "$__bd_word" 2>/dev/null || true
  case "$__bd_head" in '#!'*bash*) return 0 ;; esac
  printf 'program %s\n' "${__bd_word##*/}" >> "$EVENTS"
}
set -T
trap 'budget_debug "$BASH_COMMAND" "$@"' DEBUG
SH

: > "$EVENTS"
set -m
HOME="$ACCOUNT_HOME" PATH="$SHIM:$SYSTEM_PATH" EVENTS="$EVENTS" BASH_ENV="$INSTRUMENT" \
  FM_ROOT_OVERRIDE="$REMOTE_ROOT" \
  FM_REMOTE_JOB_STATE_ROOT="$STATE_ROOT" FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux \
  FM_REMOTE_JOB_STAGE_REAP_SECONDS=3600 FM_REMOTE_JOB_REAP_SECONDS=3600 \
  "$WORKER_BASH" "$REMOTE_ROOT/bin/fm-remote-job-worker.sh" --serve \
  > "$TMP_ROOT/worker.out" 2> "$TMP_ROOT/worker.err" &
WORKER_PID=$!
set +m

deadline=$((SECONDS + 20))
until [ -f "$STATE_ROOT/worker.ready" ] || [ "$SECONDS" -ge "$deadline" ]; do
  sleep 0.05
done
[ -f "$STATE_ROOT/worker.ready" ] || fail "the idle worker did not become ready: $(tail -20 "$TMP_ROOT/worker.err")"

# shellcheck source=bin/fm-remote-job-lib.sh
. "$ROOT/bin/fm-remote-job-lib.sh"
export FM_REMOTE_JOB_STATE_ROOT="$STATE_ROOT"
empty_sha=$(: | shasum -a 256 | awk '{print $1}')
JOB_IDS=()
lane=1
while [ "$lane" -le "$LANES" ]; do
  reply_home="$TMP_ROOT/reply-$lane"
  mkdir -p "$reply_home/state"
  : > "$reply_home/state/parent-replies.status"
  FM_REMOTE_JOB_QUEUE_TIMEOUT=60 FM_REMOTE_JOB_TIMEOUT=$((READER_WAIT + 60)) \
    fm_remote_job_stage "$ACCOUNT_HOME" "$REMOTE_ROOT" "$reply_home" fm-remote-delta-read.sh \
    state/parent-replies.status 0 "$empty_sha" "$READER_WAIT" \
    < /dev/null >/dev/null || fail "lane $lane did not stage: $FM_REMOTE_JOB_ERROR"
  JOB_IDS+=("$FM_REMOTE_JOB_ID")
  lane=$((lane + 1))
done

lanes_running() {
  local id
  for id in "${JOB_IDS[@]}"; do
    [ "$(fm_remote_job_read_state "$FM_REMOTE_JOB_JOBS/$id" 2>/dev/null || true)" = running ] || return 1
    [ -f "$FM_REMOTE_JOB_JOBS/$id/.claim/armed" ] || return 1
  done
}
lane_deadline=$((SECONDS + 30))
until lanes_running || [ "$SECONDS" -ge "$lane_deadline" ]; do
  sleep 0.1
done
lanes_running || fail "the worker did not start $LANES delta-reader lanes: $(tail -20 "$TMP_ROOT/worker.err")"

# Lane starts, the dispatcher's fast passes and each reader's first capture
# are not the idle steady state.
sleep 5
for id in "${JOB_IDS[@]}"; do
  [ "$(fm_remote_job_read_state "$FM_REMOTE_JOB_JOBS/$id")" = running ] \
    || fail "a delta-reader lane ended before the idle window: $(cat "$FM_REMOTE_JOB_JOBS/$id/stderr" 2>/dev/null)"
done

: > "$EVENTS"
sleep "$MEASURE_SECONDS"
cp "$EVENTS" "$TMP_ROOT/idle-events"
started=$(grep -c '^program ' "$TMP_ROOT/idle-events" || true)
breakdown=$(sed -n 's/^program //p' "$TMP_ROOT/idle-events" | sort | uniq -c | sort -rn)
printf 'idle %s-lane worker, %ss: %s program starts\n%s\n' "$LANES" "$MEASURE_SECONDS" "$started" "$breakdown"
case "$started" in ''|0|*[!0-9]*) fail "the idle count was not a positive number: '$started'" ;; esac
# Each quiet reader stats its log on every sample, so the window must show
# those stats from all three lanes: proof the readers ran inside the count.
reader_stats=$(grep -cx 'program stat' "$TMP_ROOT/idle-events" || true)
[ "$reader_stats" -ge "$((LANES * MEASURE_SECONDS))" ] \
  || fail "the idle window saw $reader_stats stats, too few for $LANES sampling delta readers"$'\n'"$breakdown"
! grep -q '^program ?' "$TMP_ROOT/idle-events" \
  || fail "the counter met a program word it could not resolve"$'\n'"$breakdown"
[ "$started" -lt "$IDLE_LIMIT" ] \
  || fail "an idle $LANES-lane worker started $started programs in ${MEASURE_SECONDS}s (limit $IDLE_LIMIT)"$'\n'"$breakdown"
pass "an idle $LANES-lane worker with real delta readers started $started programs in ${MEASURE_SECONDS}s"

# The same worker, lane and reader pick up a new parent reply.
first=${JOB_IDS[0]}
began=$SECONDS
printf 'working: a new parent reply\n' >> "$TMP_ROOT/reply-1/state/parent-replies.status"
pickup_deadline=$((SECONDS + 10))
until [ "$(fm_remote_job_read_state "$FM_REMOTE_JOB_JOBS/$first" 2>/dev/null || true)" = done ] \
  || [ "$SECONDS" -ge "$pickup_deadline" ]; do
  sleep 0.05
done
elapsed=$((SECONDS - began))
[ "$(fm_remote_job_read_state "$FM_REMOTE_JOB_JOBS/$first")" = done ] \
  || fail "the lane's reader did not return the new parent reply: $(cat "$FM_REMOTE_JOB_JOBS/$first/stderr" 2>/dev/null)"
[ "$elapsed" -le 5 ] || fail "a new parent-replies.status line took ${elapsed}s"
grep -q 'status=delta' "$FM_REMOTE_JOB_JOBS/$first/stdout" \
  || fail "the reader did not return the appended line: $(cat "$FM_REMOTE_JOB_JOBS/$first/stdout")"
grep -q 'working: a new parent reply' "$FM_REMOTE_JOB_JOBS/$first/stdout" \
  || fail "the reader payload lost the appended line"
pass "a new parent-replies.status line reached the lane's caller in ${elapsed}s"

stop_worker_tree
[ -z "$WORKER_STOP_DIAG" ] || fail "$WORKER_STOP_DIAG"
pass "the worker stopped on TERM within ${STOP_SECONDS}s"
