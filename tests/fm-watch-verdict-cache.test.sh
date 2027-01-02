#!/usr/bin/env bash
# tests/fm-watch-verdict-cache.test.sh - a quiet task keeps its verdict.
#
# The watcher re-reads a task only when an input it depends on changed, or when
# the remembered verdict reaches its maximum age. These cases drive one real
# watcher across two rounds and count the crew-state reads, which are the
# per-task program the cache exists to avoid.
set -u

# shellcheck source=tests/watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/watch-triage-helpers.sh"

QUIET_EPOCH=1700000000

seed_quiet_task() {  # <state> <id> <window>
  local state=$1 id=$2 window=$3 key statusf
  printf 'window=%s\nkind=ship\n' "$window" > "$state/$id.meta"
  statusf="$state/$id.status"
  printf 'working: still compiling\n' > "$statusf"
  set_mtime "$QUIET_EPOCH" "$statusf"
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-$(printf '%s' "$id" | tr '.' '_')_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  printf '%s' "$(hash_text 'idle pane')" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  printf '%s' "$key"
}

crew_reads() {  # <log> <id>
  grep -cFx "$2" "$1" 2>/dev/null || true
}

WORKING='state: working · source: run-step · ci running'
STOPPED='state: unknown · source: none · no current-state source available'

# One watcher, pinned at <now>, held across <cycles> completed polls. The
# capture file is the pane both rounds hash, so an unchanged task stays on the
# hash it was seeded with and the second poll is the one that can reuse.
watch_rounds() {  # <state> <fakebin> <out> <capture> <window> <now> <cycles>
  local state=$1 fakebin=$2 out=$3 capture=$4 window=$5 now=$6 cycles=$7 pid n=0
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture" \
    FM_HOME="$(dirname "$state")" FM_DATA_OVERRIDE="$(dirname "$state")/data" \
    FM_CONFIG_OVERRIDE="$(dirname "$state")/config" \
    FM_FAKE_TMUX_CURRENT_COMMAND="${FM_TEST_PANE_COMMAND-grok}" \
    FM_FAKE_TMUX_WINDOWS="${FM_TEST_TMUX_WINDOWS-}" \
    FM_FAKE_CREW_STATE="${FM_FAKE_CREW_STATE:-$WORKING}" \
    FM_FAKE_CREW_STATE_LOG="$state/crew-state.calls" \
    FM_IDLE_VERDICT_NOW="$now" FM_WATCH_HANDLING_SUCCESSOR=1 \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_PAUSE_RESURFACE_SECS=999999 FM_STALE_ESCALATE_SECS="${FM_TEST_STALE_ESCALATE:-999999}" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL="${FM_TEST_CHECK_INTERVAL:-999999}" FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
  pid=$!
  while [ "$n" -lt "$cycles" ]; do
    wait_poll_cycle "$state" "$pid" 300 || { reap "$pid"; return 1; }
    n=$((n + 1))
  done
  reap "$pid"
}

# (a) An unchanged quiet task is read on the poll that records its verdict and
# not on the next one.
test_unchanged_quiet_task_is_not_rechecked() {
  local dir state fakebin out capture window
  dir=$(make_case quiet-unchanged); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture="$dir/pane.txt"
  window="test:fm-quiet"
  printf 'idle pane' > "$capture"
  seed_quiet_task "$state" quiet "$window" >/dev/null
  : > "$state/crew-state.calls"
  mkdir -p "$dir/config"
  export FM_FAKE_CREW_STATE="$WORKING"

  watch_rounds "$state" "$fakebin" "$out" "$capture" "$window" \
    $((QUIET_EPOCH + 90000)) 2 \
    || fail "the quiet watcher exited before two rounds: $(cat "$out")"
  [ "$(crew_reads "$state/crew-state.calls" quiet)" -eq 1 ] \
    || fail "an unchanged quiet task was read $(crew_reads "$state/crew-state.calls" quiet) times across two rounds"
  [ ! -s "$out" ] || fail "a quiet reused verdict printed a wake: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] || fail "a quiet reused verdict enqueued a wake"
  unset FM_FAKE_CREW_STATE
  pass "an unchanged quiet task is read once and reused on the next round"
}

# (b) A rewritten status re-reads only the task it belongs to.
test_a_changed_status_rechecks_only_that_task() {
  local dir state fakebin out capture quiet_window noisy_window
  dir=$(make_case status-changed); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture="$dir/pane.txt"
  printf 'idle pane' > "$capture"
  quiet_window="test:fm-quiet"
  noisy_window="test:fm-noisy"
  seed_quiet_task "$state" quiet "$quiet_window" >/dev/null
  seed_quiet_task "$state" noisy "$noisy_window" >/dev/null
  : > "$state/crew-state.calls"
  mkdir -p "$dir/config"
  export FM_FAKE_CREW_STATE="$WORKING" FM_FAKE_TMUX_WINDOWS="$quiet_window"$'\n'"$noisy_window"

  watch_rounds "$state" "$fakebin" "$out" "$capture" "$quiet_window" \
    $((QUIET_EPOCH + 90000)) 1 \
    || fail "the first round exited before both tasks were read: $(cat "$out")"
  [ "$(crew_reads "$state/crew-state.calls" quiet)" -eq 1 ] \
    || fail "the quiet task was not read on the recording round"
  [ "$(crew_reads "$state/crew-state.calls" noisy)" -eq 1 ] \
    || fail "the noisy task was not read on the recording round"

  printf 'working: still compiling, now with a new line\n' > "$state/noisy.status"
  set_mtime "$QUIET_EPOCH" "$state/noisy.status"
  : > "$out"
  watch_rounds "$state" "$fakebin" "$out" "$capture" "$quiet_window" \
    $((QUIET_EPOCH + 90060)) 1 \
    || fail "the second round exited after the status rewrite: $(cat "$out")"
  [ "$(crew_reads "$state/crew-state.calls" quiet)" -eq 1 ] \
    || fail "the unchanged task was re-read after its sibling's status changed"
  [ "$(crew_reads "$state/crew-state.calls" noisy)" -eq 2 ] \
    || fail "the rewritten status was read $(crew_reads "$state/crew-state.calls" noisy) times"
  unset FM_FAKE_CREW_STATE FM_FAKE_TMUX_WINDOWS
  pass "a changed status re-checks only the task it belongs to"
}

# (c) A quiet task inside the maximum age keeps its verdict. The same task at
# the age is read again, and that read is what notices a dead endpoint and a
# wait whose declared time has passed. A merged PR is noticed by the check
# sweep, which keeps its own cadence and is not skipped by the cache.
test_age_bound_notices_a_dead_endpoint_and_an_elapsed_wait() {
  local dir state fakebin out capture window key past hash
  dir=$(make_case age-bound); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture="$dir/pane.txt"
  window="test:fm-quiet"
  printf 'idle pane' > "$capture"
  key=$(seed_quiet_task "$state" quiet "$window")
  printf '%s' "$(hash_text 'idle pane')" > "$state/.stale-$key"
  printf '%s\n' "$((QUIET_EPOCH + 90000 - 100))" > "$state/.stale-since-$key"
  : > "$state/crew-state.calls"
  mkdir -p "$dir/config"
  export FM_FAKE_CREW_STATE="$WORKING" FM_TEST_STALE_ESCALATE=240

  watch_rounds "$state" "$fakebin" "$out" "$capture" "$window" \
    $((QUIET_EPOCH + 90000)) 1 \
    || fail "the recording round exited: $(cat "$out")"
  [ "$(crew_reads "$state/crew-state.calls" quiet)" -eq 0 ] \
    || fail "the recording round read crew state before the pane was stably stale"

  : > "$out"
  watch_rounds "$state" "$fakebin" "$out" "$capture" "$window" \
    $((QUIET_EPOCH + 90000 - 100 + 239)) 1 \
    || fail "a quiet task inside its bounds exited: $(cat "$out")"
  [ "$(crew_reads "$state/crew-state.calls" quiet)" -eq 0 ] \
    || fail "a task inside its bounds was re-read"
  [ ! -s "$out" ] || fail "a task inside its bounds printed a wake: $(cat "$out")"

  : > "$out"
  watch_rounds "$state" "$fakebin" "$out" "$capture" "$window" \
    $((QUIET_EPOCH + 90000 - 100 + 240)) 1 \
    && fail "a wedge that came due inside the maximum age stayed quiet: $(cat "$out")"
  grep -F 'possible wedge' "$out" >/dev/null \
    || fail "the due wedge was not noticed: $(cat "$out")"
  ack_stopped_cycle "$state" || fail "could not acknowledge the due-wedge report"

  gone_endpoint_env missing
  export FM_TEST_PANE_COMMAND FM_TEST_TMUX_WINDOWS
  printf '%s\n' "$((QUIET_EPOCH + 90000))" > "$state/.stale-since-$key"
  : > "$state/crew-state.calls"
  : > "$out"
  watch_rounds "$state" "$fakebin" "$out" "$capture" "$window" \
    $((QUIET_EPOCH + 90000)) 1 \
    || fail "the dead endpoint was not recorded: $(cat "$out")"
  : > "$out"
  watch_rounds "$state" "$fakebin" "$out" "$capture" "$window" \
    $((QUIET_EPOCH + 90000 + 240)) 1 \
    && fail "a dead endpoint at the maximum age was not reported: $(cat "$out")"
  grep -F 'agent missing' "$out" >/dev/null \
    || fail "the re-read at the maximum age did not report the dead endpoint: $(cat "$out")"
  ack_stopped_cycle "$state" || fail "could not acknowledge the dead-endpoint report"
  unset FM_TEST_PANE_COMMAND FM_TEST_TMUX_WINDOWS

  rm -f "$state/.stale-since-$key" "$state/.paused-$key"
  printf '%s' "$(hash_text 'idle pane')" > "$state/.stale-$key"
  printf '1\n' > "$state/.count-$key"
  past=$(iso_utc_at $((QUIET_EPOCH + 90000 + 30)))
  printf 'paused: waiting on the build queue until %s\n' "$past" > "$state/quiet.status"
  set_mtime "$QUIET_EPOCH" "$state/quiet.status"
  printf '%s' "$(seen_sig "$state/quiet.status")" > "$state/.seen-quiet_status"
  : > "$state/crew-state.calls"
  : > "$out"
  export FM_FAKE_CREW_STATE="$STOPPED"
  watch_rounds "$state" "$fakebin" "$out" "$capture" "$window" \
    $((QUIET_EPOCH + 90000)) 2 \
    || fail "a declared wait inside its time exited: $(cat "$out")"
  [ ! -s "$out" ] || fail "a declared wait inside its time printed a wake: $(cat "$out")"
  : > "$out"
  watch_rounds "$state" "$fakebin" "$out" "$capture" "$window" \
    $((QUIET_EPOCH + 90000 + 60)) 2 \
    && fail "an elapsed declared wait stayed inside the maximum age: $(cat "$out")"
  grep -F 'declared clearing time has passed' "$out" >/dev/null \
    || fail "the elapsed declared wait was not noticed: $(cat "$out")"
  ack_stopped_cycle "$state" || fail "could not acknowledge the elapsed-wait report"

  printf '#!/bin/sh\nprintf merged\n' > "$state/quiet.check.sh"
  chmod 700 "$state/quiet.check.sh"
  hash=$(shasum -a 256 "$state/quiet.check.sh" | awk '{ print $1 }')
  printf 'fm-custom-check-v1\n%s\n' "$hash" > "$state/quiet.check-trust"
  chmod 600 "$state/quiet.check-trust"
  : > "$out"
  export FM_TEST_CHECK_INTERVAL=0
  watch_rounds "$state" "$fakebin" "$out" "$capture" "$window" \
    $((QUIET_EPOCH + 90000)) 1 \
    && fail "a merged PR was skipped with the cached verdict: $(cat "$out")"
  grep -F 'merged' "$out" >/dev/null \
    || fail "the check sweep did not notice the merged PR: $(cat "$out")"
  unset FM_FAKE_CREW_STATE FM_TEST_STALE_ESCALATE FM_TEST_CHECK_INTERVAL
  pass "a dead endpoint and an elapsed wait are noticed at the maximum age, and a merged PR by the check sweep"
}

# A status line newer than a day is news the files cannot show has settled, so
# it is read on every round even when nothing else moved.
test_a_status_newer_than_a_day_is_read_every_round() {
  local dir state fakebin out capture window
  dir=$(make_case fresh-status); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture="$dir/pane.txt"
  window="test:fm-fresh"
  printf 'idle pane' > "$capture"
  seed_quiet_task "$state" fresh "$window" >/dev/null
  key=$(printf '%s' "$window" | tr ':/.' '___')
  rm -f "$state/.hash-$key" "$state/.count-$key" "$state/.stale-$key" "$state/.stale-since-$key"
  set_mtime $((QUIET_EPOCH + 90000 - 3600)) "$state/fresh.status"
  printf '%s' "$(seen_sig "$state/fresh.status")" > "$state/.seen-fresh_status"
  : > "$state/crew-state.calls"
  mkdir -p "$dir/config"
  export FM_FAKE_CREW_STATE="$WORKING"

  watch_rounds "$state" "$fakebin" "$out" "$capture" "$window" \
    $((QUIET_EPOCH + 90000)) 3 \
    || fail "the fresh watcher exited before the stable rounds: $(cat "$out")"
  [ "$(crew_reads "$state/crew-state.calls" fresh)" -ge 2 ] \
    || fail "a status newer than a day was read $(crew_reads "$state/crew-state.calls" fresh) times, not on every stable round"
  unset FM_FAKE_CREW_STATE
  pass "a status newer than a day is read on every round"
}

if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
  exit 0
fi

test_unchanged_quiet_task_is_not_rechecked
test_a_changed_status_rechecks_only_that_task
test_age_bound_notices_a_dead_endpoint_and_an_elapsed_wait
test_a_status_newer_than_a_day_is_read_every_round
