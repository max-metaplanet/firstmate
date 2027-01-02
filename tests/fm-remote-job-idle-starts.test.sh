#!/usr/bin/env bash
# tests/fm-remote-job-idle-starts.test.sh
# An idle worker with three quiet lanes starts few programs, and a line appended
# to state/parent-replies.status is visible to the delta reader within 5 seconds.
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
EXEC_LOG="$TMP_ROOT/execs"
REPLY_HOME="$TMP_ROOT/reply-home"
WORKER_BASH=${FM_IDLE_WORKER_BASH:-$BASH}
WORKER_PID=
READER_PID=
IDLE_LIMIT=50
MEASURE_SECONDS=${FM_IDLE_MEASURE_SECONDS:-30}

cleanup() {
  [ -z "$READER_PID" ] || kill -TERM "$READER_PID" 2>/dev/null || true
  [ -z "$WORKER_PID" ] || kill -TERM -- "-$WORKER_PID" 2>/dev/null || kill -TERM "$WORKER_PID" 2>/dev/null || true
  [ -z "$READER_PID" ] || wait "$READER_PID" 2>/dev/null || true
  [ -z "$WORKER_PID" ] || wait "$WORKER_PID" 2>/dev/null || true
}
trap cleanup EXIT

mkdir -p "$REMOTE_ROOT/bin" "$ACCOUNT_HOME" "$REPLY_HOME/state" "$SHIM"
cp "$ROOT/bin/fm-remote-job-lib.sh" "$ROOT/bin/fm-remote-job-worker.sh" \
  "$ROOT/bin/fm-remote-delta-read.sh" "$REMOTE_ROOT/bin/"
printf 'fixture\n' > "$REMOTE_ROOT/AGENTS.md"
cat > "$REMOTE_ROOT/bin/fm-idle-lane.sh" <<'SH'
#!/bin/sh
read -r _ < "$FM_HOME/hold" || true
SH
chmod +x "$REMOTE_ROOT/bin/fm-idle-lane.sh"
: > "$REPLY_HOME/state/parent-replies.status"
git -C "$REMOTE_ROOT" init -q -b main
git -C "$REMOTE_ROOT" config user.email test@example.com
git -C "$REMOTE_ROOT" config user.name Test
git -C "$REMOTE_ROOT" add AGENTS.md bin
git -C "$REMOTE_ROOT" commit -qm 'idle fixture'

for tool in sleep chmod mktemp mv rm date stat uname dirname basename wc tr \
  tail head sort cat mkdir rmdir touch perl shasum sha256sum od awk find \
  git ln readlink; do
  real=$(PATH=/usr/bin:/bin:/usr/sbin:/sbin command -v "$tool" 2>/dev/null || true)
  [ -n "$real" ] || continue
  cat > "$SHIM/$tool" <<SH
#!/bin/sh
printf '%s\n' $tool >> "\$FM_TEST_EXEC_LOG"
exec $real "\$@"
SH
  chmod +x "$SHIM/$tool"
done
for tool in /bin/ps /usr/bin/ps; do
  [ -x "$tool" ] || continue
  name=${tool##*/}
  cat > "$SHIM/$name" <<SH
#!/bin/sh
printf '%s\n' $tool >> "\$FM_TEST_EXEC_LOG"
exec $tool "\$@"
SH
  chmod +x "$SHIM/$name"
done

# Absolute-path programs bypass PATH. Record the ones the idle path uses.
HOME="$ACCOUNT_HOME" PATH="$SHIM:/usr/bin:/bin:/usr/sbin:/sbin" \
  FM_TEST_EXEC_LOG="$EXEC_LOG" FM_ROOT_OVERRIDE="$REMOTE_ROOT" \
  FM_REMOTE_JOB_STATE_ROOT="$STATE_ROOT" FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux \
  FM_REMOTE_JOB_STAGE_REAP_SECONDS=3600 FM_REMOTE_JOB_REAP_SECONDS=3600 \
  "$WORKER_BASH" "$REMOTE_ROOT/bin/fm-remote-job-worker.sh" --serve \
  > "$TMP_ROOT/worker.out" 2> "$TMP_ROOT/worker.err" &
WORKER_PID=$!

deadline=$((SECONDS + 20))
until [ -f "$STATE_ROOT/worker.ready" ] || [ "$SECONDS" -ge "$deadline" ]; do
  sleep 0.05
done
[ -f "$STATE_ROOT/worker.ready" ] || fail "the idle worker did not become ready: $(tail -20 "$TMP_ROOT/worker.err")"

# shellcheck source=bin/fm-remote-job-lib.sh
. "$ROOT/bin/fm-remote-job-lib.sh"
lane=1
while [ "$lane" -le 3 ]; do
  lane_home="$TMP_ROOT/lane-$lane"
  mkdir -p "$lane_home"
  mkfifo "$lane_home/hold"
  FM_REMOTE_JOB_STATE_ROOT="$STATE_ROOT" FM_REMOTE_JOB_QUEUE_TIMEOUT=120 FM_REMOTE_JOB_TIMEOUT=120 \
    fm_remote_job_stage "$ACCOUNT_HOME" "$REMOTE_ROOT" "$lane_home" fm-idle-lane.sh \
    < /dev/null >/dev/null || fail "lane $lane did not stage: $FM_REMOTE_JOB_ERROR"
  lane=$((lane + 1))
done
lane_deadline=$((SECONDS + 20))
until [ "$(find "$STATE_ROOT/jobs" -name supervisor -type f 2>/dev/null | wc -l | tr -d ' ')" -eq 3 ] \
  || [ "$SECONDS" -ge "$lane_deadline" ]; do
  sleep 0.1
done
[ "$(find "$STATE_ROOT/jobs" -name supervisor -type f 2>/dev/null | wc -l | tr -d ' ')" -eq 3 ] \
  || fail "the idle worker did not start three lanes: $(find "$STATE_ROOT/jobs" -type f | head)"

# Startup and the four fast passes are not the idle steady state.
settle_deadline=$((SECONDS + 20))
while [ "$SECONDS" -lt "$settle_deadline" ]; do
  : > "$EXEC_LOG"
  sleep 2
  sleeps=$(grep -cx sleep "$EXEC_LOG" || true)
  [ "$sleeps" -eq 0 ] && break
done
: > "$EXEC_LOG"
sleep "$MEASURE_SECONDS"
[ -s "$EXEC_LOG" ] || fail "the idle window recorded no program starts"
started=$(wc -l < "$EXEC_LOG" | tr -d ' ')
case "$started" in ''|0|*[!0-9]*) fail "the idle count was not a positive number: '$started'" ;; esac
[ "$started" -lt "$IDLE_LIMIT" ] \
  || fail "an idle 3-lane worker started $started programs in ${MEASURE_SECONDS}s: $(sort "$EXEC_LOG" | uniq -c)"
pass "an idle worker started $started programs in ${MEASURE_SECONDS}s"

empty_sha=$(: | shasum -a 256 | awk '{print $1}')
FM_HOME="$REPLY_HOME" "$ROOT/bin/fm-remote-delta-read.sh" \
  state/parent-replies.status 0 "$empty_sha" 8 \
  > "$TMP_ROOT/reply.out" 2> "$TMP_ROOT/reply.err" &
READER_PID=$!
sleep 0.3
began=$SECONDS
printf 'working: a new parent reply\n' >> "$REPLY_HOME/state/parent-replies.status"
wait "$READER_PID" || fail "the parent-reply reader failed: $(cat "$TMP_ROOT/reply.err")"
READER_PID=
elapsed=$((SECONDS - began))
[ "$elapsed" -le 5 ] || fail "a new parent-replies.status line took ${elapsed}s"
grep -q 'status=delta' "$TMP_ROOT/reply.out" \
  || fail "the reader did not return the appended line: $(cat "$TMP_ROOT/reply.out")"
grep -q 'working: a new parent reply' "$TMP_ROOT/reply.out" \
  || fail "the reader payload lost the appended line"
pass "a new parent-replies.status line was visible in ${elapsed}s"

kill -TERM "$WORKER_PID" 2>/dev/null || true
wait "$WORKER_PID" 2>/dev/null || true
WORKER_PID=
