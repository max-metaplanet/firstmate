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
  # Older than the pinned clock, as a quiet task's record is: an input in or
  # after the recording stat's second is never reused.
  set_mtime "$QUIET_EPOCH" "$state/$id.meta"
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

captures() {  # <count-file>
  local n
  n=$(cat "$1" 2>/dev/null || true)
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  printf '%s' "$n"
}

# One watcher left running in the background on a pinned clock the test can
# move (FM_IDLE_VERDICT_NOW_FILE), counting its pane captures. Sets CLOCK_PID.
clock_watch() {  # <state> <fakebin> <out> <capture> <window> <clock-file> <capture-count-file>
  local state=$1 fakebin=$2 out=$3 capture=$4 window=$5 clock=$6 counted=$7
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture" \
    FM_FAKE_TMUX_CAPTURE_COUNT_FILE="$counted" \
    FM_HOME="$(dirname "$state")" FM_DATA_OVERRIDE="$(dirname "$state")/data" \
    FM_CONFIG_OVERRIDE="$(dirname "$state")/config" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok \
    FM_FAKE_CREW_STATE="${FM_FAKE_CREW_STATE:-$WORKING}" \
    FM_FAKE_CREW_STATE_LOG="$state/crew-state.calls" \
    FM_IDLE_VERDICT_NOW_FILE="$clock" FM_WATCH_HANDLING_SUCCESSOR=1 \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_PAUSE_RESURFACE_SECS=999999 FM_STALE_ESCALATE_SECS=240 \
    FM_TASK_INBOX_GRACE_SECS=999999 \
    FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
  CLOCK_PID=$!
}

clock_cycles() {  # <state> <pid> <count>
  local n=0
  while [ "$n" -lt "$3" ]; do
    wait_poll_cycle "$1" "$2" 300 || return 1
    n=$((n + 1))
  done
}

# (a) An unchanged quiet task is classified once, settles on the next round,
# and from then on is neither read nor captured.
test_unchanged_quiet_task_is_not_rechecked() {
  local dir state fakebin out capture window clock counted settled
  dir=$(make_case quiet-unchanged); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture="$dir/pane.txt"; clock="$dir/clock"; counted="$dir/captures"
  window="test:fm-quiet"
  printf 'idle pane' > "$capture"
  seed_quiet_task "$state" quiet "$window" >/dev/null
  : > "$state/crew-state.calls"
  mkdir -p "$dir/config"
  printf '%s\n' "$((QUIET_EPOCH + 90000))" > "$clock"
  export FM_FAKE_CREW_STATE="$WORKING"

  clock_watch "$state" "$fakebin" "$out" "$capture" "$window" "$clock" "$counted"
  clock_cycles "$state" "$CLOCK_PID" 3 \
    || { reap "$CLOCK_PID"; fail "the quiet watcher exited before three rounds: $(cat "$out")"; }
  settled=$(captures "$counted")
  clock_cycles "$state" "$CLOCK_PID" 2 \
    || { reap "$CLOCK_PID"; fail "the quiet watcher exited on a reused round: $(cat "$out")"; }
  reap "$CLOCK_PID"
  [ "$(crew_reads "$state/crew-state.calls" quiet)" -eq 1 ] \
    || fail "an unchanged quiet task was read $(crew_reads "$state/crew-state.calls" quiet) times"
  [ "$(captures "$counted")" -eq "$settled" ] \
    || fail "a settled quiet task was captured again ($settled, then $(captures "$counted"))"
  [ ! -s "$out" ] || fail "a quiet reused verdict printed a wake: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] || fail "a quiet reused verdict enqueued a wake"
  unset FM_FAKE_CREW_STATE
  pass "an unchanged quiet task is read once and reused once it settles"
}

# (e) The watcher arms the wedge timer itself, remembers the window only once
# the timer is armed, and the escalation fires on the round the timer comes
# due, inside one watcher whose verdict is being reused.
test_a_timer_the_watcher_armed_fires_on_time() {
  local dir state fakebin out capture window clock counted key now settled since rc
  dir=$(make_case self-armed-timer); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture="$dir/pane.txt"; clock="$dir/clock"; counted="$dir/captures"
  window="test:fm-quiet"
  printf 'idle pane' > "$capture"
  key=$(seed_quiet_task "$state" quiet "$window")
  [ ! -e "$state/.stale-since-$key" ] || fail "the fixture seeded a wedge timer"
  : > "$state/crew-state.calls"
  mkdir -p "$dir/config"
  now=$((QUIET_EPOCH + 90000))
  printf '%s\n' "$now" > "$clock"
  export FM_FAKE_CREW_STATE="$WORKING"

  clock_watch "$state" "$fakebin" "$out" "$capture" "$window" "$clock" "$counted"
  clock_cycles "$state" "$CLOCK_PID" 3 \
    || { reap "$CLOCK_PID"; fail "the watcher exited before it armed the timer: $(cat "$out")"; }
  since=$(cat "$state/.stale-since-$key" 2>/dev/null || true)
  [ "$since" = "$now" ] || { reap "$CLOCK_PID"; fail "the watcher did not arm the timer at the pinned clock (got '$since')"; }
  settled=$(captures "$counted")
  clock_cycles "$state" "$CLOCK_PID" 2 \
    || { reap "$CLOCK_PID"; fail "the watcher exited before the timer was due: $(cat "$out")"; }
  [ "$(captures "$counted")" -eq "$settled" ] \
    || { reap "$CLOCK_PID"; fail "the armed window was not reused ($settled, then $(captures "$counted"))"; }

  printf '%s\n' "$((now + 239))" > "$clock"
  clock_cycles "$state" "$CLOCK_PID" 2 \
    || { reap "$CLOCK_PID"; fail "a wedge escalated before its due time: $(cat "$out")"; }
  ! grep -F 'possible wedge' "$out" >/dev/null \
    || { reap "$CLOCK_PID"; fail "a wedge escalated one second early: $(cat "$out")"; }

  printf '%s\n' "$((now + 240))" > "$clock"
  rc=0
  wait_for_exit "$CLOCK_PID" 100 || rc=$?
  [ "$rc" -ne 124 ] || fail "the watcher kept reusing the verdict past the wedge due time: $(cat "$out")"
  grep -F 'possible wedge' "$out" >/dev/null \
    || fail "the due wedge was not reported on time: $(cat "$out")"
  ack_stopped_cycle "$state" || fail "could not acknowledge the due-wedge report"
  unset FM_FAKE_CREW_STATE
  pass "a wedge timer the watcher armed itself escalates on the round it comes due"
}

# (g) A deferral re-arms the wedge timer on the same clock the verdict cache
# reads: recent run activity defers the escalation three times, each deferral
# restarts the timer at the pinned clock, and the escalation after the last
# one still lands on the round it comes due.
test_a_deferred_timer_still_escalates_on_time() {
  local dir state fakebin out capture window clock counted key now step since rc
  dir=$(make_case deferred-timer); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture="$dir/pane.txt"; clock="$dir/clock"; counted="$dir/captures"
  window="test:fm-quiet"
  printf 'idle pane' > "$capture"
  key=$(seed_quiet_task "$state" quiet "$window")
  : > "$state/crew-state.calls"
  mkdir -p "$dir/config"
  now=$((QUIET_EPOCH + 90000))
  printf '%s\n' "$now" > "$clock"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · ci running · run activity: recent · run: r1'

  clock_watch "$state" "$fakebin" "$out" "$capture" "$window" "$clock" "$counted"
  clock_cycles "$state" "$CLOCK_PID" 5 \
    || { reap "$CLOCK_PID"; fail "the watcher exited before the timer was due: $(cat "$out")"; }
  since=$(cat "$state/.stale-since-$key" 2>/dev/null || true)
  [ "$since" = "$now" ] || { reap "$CLOCK_PID"; fail "the timer was not armed at the pinned clock (got '$since')"; }

  for step in 1 2 3; do
    printf '%s\n' "$((now + step * 240))" > "$clock"
    clock_cycles "$state" "$CLOCK_PID" 2 \
      || { reap "$CLOCK_PID"; fail "deferral $step woke instead of deferring: $(cat "$out")"; }
    since=$(cat "$state/.stale-since-$key" 2>/dev/null || true)
    [ "$since" = "$((now + step * 240))" ] \
      || { reap "$CLOCK_PID"; fail "deferral $step re-armed the timer off the pinned clock (got '$since', want $((now + step * 240)))"; }
  done

  printf '%s\n' "$((now + 4 * 240 - 1))" > "$clock"
  clock_cycles "$state" "$CLOCK_PID" 2 \
    || { reap "$CLOCK_PID"; fail "the wedge escalated before the re-armed timer was due: $(cat "$out")"; }
  ! grep -F 'possible wedge' "$out" >/dev/null \
    || { reap "$CLOCK_PID"; fail "the wedge escalated one second early: $(cat "$out")"; }

  printf '%s\n' "$((now + 4 * 240))" > "$clock"
  rc=0
  wait_for_exit "$CLOCK_PID" 100 || rc=$?
  [ "$rc" -ne 124 ] || fail "the re-armed timer never escalated: $(cat "$out")"
  grep -F 'possible wedge' "$out" >/dev/null \
    || fail "the escalation after the last deferral was not reported: $(cat "$out")"
  ack_stopped_cycle "$state" || fail "could not acknowledge the escalation"
  unset FM_FAKE_CREW_STATE
  pass "a timer re-armed by run-activity deferrals still escalates on the round it comes due"
}

# (f) A task with an unhandled steering record is never reused: its window is
# captured on every round until the worker acknowledges the record.
test_a_pending_steer_is_never_reused() {
  local dir state fakebin out capture window clock counted before after
  dir=$(make_case pending-steer); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture="$dir/pane.txt"; clock="$dir/clock"; counted="$dir/captures"
  window="test:fm-quiet"
  printf 'idle pane' > "$capture"
  seed_quiet_task "$state" quiet "$window" >/dev/null
  mkdir -p "$state/quiet.inbox/handled" "$dir/config"
  printf 'from=firstmate\n--\nplease rebase\n' > "$state/quiet.inbox/1.msg"
  : > "$state/crew-state.calls"
  printf '%s\n' "$((QUIET_EPOCH + 90000))" > "$clock"
  export FM_FAKE_CREW_STATE="$WORKING"

  clock_watch "$state" "$fakebin" "$out" "$capture" "$window" "$clock" "$counted"
  clock_cycles "$state" "$CLOCK_PID" 3 \
    || { reap "$CLOCK_PID"; fail "the watcher exited with a pending steer: $(cat "$out")"; }
  before=$(captures "$counted")
  clock_cycles "$state" "$CLOCK_PID" 2 \
    || { reap "$CLOCK_PID"; fail "the watcher exited with a pending steer: $(cat "$out")"; }
  after=$(captures "$counted")
  [ "$after" -gt "$before" ] \
    || { reap "$CLOCK_PID"; fail "a window with an unhandled steer was reused ($before, then $after)"; }

  mv "$state/quiet.inbox/1.msg" "$state/quiet.inbox/handled/1.msg"
  clock_cycles "$state" "$CLOCK_PID" 3 \
    || { reap "$CLOCK_PID"; fail "the watcher exited after the steer was handled: $(cat "$out")"; }
  before=$(captures "$counted")
  clock_cycles "$state" "$CLOCK_PID" 2 \
    || { reap "$CLOCK_PID"; fail "the watcher exited after the steer was handled: $(cat "$out")"; }
  reap "$CLOCK_PID"
  [ "$(captures "$counted")" -eq "$before" ] \
    || fail "a handled steer still kept the window from settling ($before, then $(captures "$counted"))"
  unset FM_FAKE_CREW_STATE
  pass "a task with an unhandled steer is read every round, and settles once it is handled"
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
# its window is never reused: the pane is captured on every round. The ladder
# still reads the crew state once per stale hash, as it did before the cache.
test_a_status_newer_than_a_day_is_never_reused() {
  local dir state fakebin out capture window clock counted settled
  dir=$(make_case fresh-status); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture="$dir/pane.txt"; clock="$dir/clock"; counted="$dir/captures"
  window="test:fm-fresh"
  printf 'idle pane' > "$capture"
  seed_quiet_task "$state" fresh "$window" >/dev/null
  set_mtime $((QUIET_EPOCH + 90000 - 3600)) "$state/fresh.status"
  printf '%s' "$(seen_sig "$state/fresh.status")" > "$state/.seen-fresh_status"
  : > "$state/crew-state.calls"
  mkdir -p "$dir/config"
  printf '%s\n' "$((QUIET_EPOCH + 90000))" > "$clock"
  export FM_FAKE_CREW_STATE="$WORKING"

  clock_watch "$state" "$fakebin" "$out" "$capture" "$window" "$clock" "$counted"
  clock_cycles "$state" "$CLOCK_PID" 3 \
    || { reap "$CLOCK_PID"; fail "the fresh watcher exited before three rounds: $(cat "$out")"; }
  settled=$(captures "$counted")
  clock_cycles "$state" "$CLOCK_PID" 2 \
    || { reap "$CLOCK_PID"; fail "the fresh watcher exited on a later round: $(cat "$out")"; }
  reap "$CLOCK_PID"
  [ "$(captures "$counted")" -ge $((settled + 2)) ] \
    || fail "a window with a status newer than a day was reused ($settled, then $(captures "$counted"))"
  unset FM_FAKE_CREW_STATE
  pass "a status newer than a day keeps its window from being reused"
}

# A record rewritten in place at the same size, inside the second the recording
# stat was taken, keeps its whole-second key. Its window is read again until a
# stat taken in a later second records the verdict.
test_an_input_in_the_recording_second_is_read_again() {
  local dir state fakebin out capture window clock counted recorded before
  dir=$(make_case same-second); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture="$dir/pane.txt"; clock="$dir/clock"; counted="$dir/captures"
  window="test:fm-quiet"
  recorded=$((QUIET_EPOCH + 90000))
  printf 'idle pane' > "$capture"
  seed_quiet_task "$state" quiet "$window" >/dev/null
  set_mtime "$recorded" "$state/quiet.meta"
  : > "$state/crew-state.calls"
  mkdir -p "$dir/config"
  printf '%s\n' "$recorded" > "$clock"
  export FM_FAKE_CREW_STATE="$WORKING"

  clock_watch "$state" "$fakebin" "$out" "$capture" "$window" "$clock" "$counted"
  clock_cycles "$state" "$CLOCK_PID" 3 \
    || { reap "$CLOCK_PID"; fail "the same-second watcher exited before three rounds: $(cat "$out")"; }
  before=$(captures "$counted")
  printf 'window=%s\nkind=ship\n' "$window" > "$state/quiet.meta"
  set_mtime "$recorded" "$state/quiet.meta"
  clock_cycles "$state" "$CLOCK_PID" 2 \
    || { reap "$CLOCK_PID"; fail "the same-second watcher exited after the rewrite: $(cat "$out")"; }
  [ "$(captures "$counted")" -ge $((before + 2)) ] \
    || { reap "$CLOCK_PID"; fail "a record rewritten in the recording second was reused ($before, then $(captures "$counted"))"; }

  printf '%s\n' "$((recorded + 1))" > "$clock"
  clock_cycles "$state" "$CLOCK_PID" 3 \
    || { reap "$CLOCK_PID"; fail "the same-second watcher exited after the clock moved: $(cat "$out")"; }
  before=$(captures "$counted")
  clock_cycles "$state" "$CLOCK_PID" 2 \
    || { reap "$CLOCK_PID"; fail "the same-second watcher exited on a reused round: $(cat "$out")"; }
  reap "$CLOCK_PID"
  [ "$(captures "$counted")" -eq "$before" ] \
    || fail "a verdict recorded a second after the rewrite was not reused ($before, then $(captures "$counted"))"
  unset FM_FAKE_CREW_STATE
  pass "an input written in the recording stat's second is read again, then reused once a later stat records it"
}

if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
  exit 0
fi

test_unchanged_quiet_task_is_not_rechecked
test_a_changed_status_rechecks_only_that_task
test_age_bound_notices_a_dead_endpoint_and_an_elapsed_wait
test_a_status_newer_than_a_day_is_never_reused
test_a_timer_the_watcher_armed_fires_on_time
test_a_pending_steer_is_never_reused
test_a_deferred_timer_still_escalates_on_time
test_an_input_in_the_recording_second_is_read_again
