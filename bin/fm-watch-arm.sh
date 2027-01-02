#!/usr/bin/env bash
# Safe, home-scoped (re-)arm of the firstmate watcher, with honest verification.
#
# The watcher (bin/fm-watch.sh) blocks until it has an actionable wake to
# surface, then prints one reason line and exits. While state/.afk exists the
# daemon owns triage and the watcher exits on every wake for the daemon to
# classify. Reliability depends on arming through a mechanism that SURVIVES the
# call and NOTIFIES on exit, so firstmate must run this script as the harness's
# own tracked background task (e.g. run_in_background), or - for a Claude
# primary - inside the Stop asyncRewake hook's foreground process tree
# (bin/fm-claude-stop-autoarm.sh), where the harness owns the process group and
# the hook's exit-2 rewake is the notification. Run it as its own standalone
# background task, never bundled onto the tail of another command.
# NEVER fire it and forget with a shell `&` inside another call: that backgrounded
# child is reaped when the call returns, leaving NO watcher running and a false
# "already running" off the dying process. That exact mistake silently took
# supervision down for ~30 minutes.
# On a harness with a PreToolUse-equivalent hook, bin/fm-arm-pretool-check.sh
# applies the command-position policy before the command runs; see
# docs/arm-pretool-check.md for the blessed tree and deny reason codes. It is a
# pre-execution seatbelt, not a substitute for the verification here.
#
# This script forks the watcher as a tracked child, then VERIFIES the outcome
# before it settles in. It confirms a watcher process is genuinely alive AND the
# liveness beacon (state/.last-watcher-beat) is fresh within FM_GUARD_GRACE (the
# single source of truth, shared with fm-watch.sh and fm-guard.sh), and prints
# exactly one unambiguous status line:
#   watcher: started pid=<N> (beacon fresh)              - it launched one and confirmed it
#   watcher: attached pid=<N> (beacon <age>s)            - a live+fresh successor holds the lock;
#                                                          this arm attaches and follows it
#   watcher: FAILED - no live watcher with a fresh beacon  - could not confirm one
#   watcher: FAILED - cycle ended without an actionable reason
#                                                        - a clean cycle ended with no wake and no
#                                                          verified healthy successor
#   watcher: FAILED - attached watcher pid=<N> stalled (beacon <age>s at or past hard bound <bound>s)
#                                                        - the followed holder is alive but its beacon
#                                                          reached the stall bound
# It NEVER reports started/attached/healthy off a stale beacon or a dead/reused pid: a
# stale-beacon or dead-pid holder either self-heals (the fresh child steals the
# dead lock per the singleton self-eviction/steal path and is confirmed) or this
# returns the FAILED line. On started it waits the child and propagates the wake
# reason; on attached it stays live across identity-matched successors. Once
# attached, a stale beacon alone does not end the followed cycle: while that
# holder is alive and the lock still names it under the same identity, the arm
# keeps following it, as a started arm waits out a slow child, until the lock
# changes or the beacon reaches fm_watcher_stall_bound (bin/fm-wake-lib.sh), the
# age at which the watcher's own re-arm evicts it; there it fails with the
# stalled-holder line so its owner's retry replaces the holder. A cycle
# that ends with no reason line and no healthy successor is resolved against the
# watcher's identity-bound delivery record: a matching record reports that wake
# and exits 0, and only a cycle that delivered nothing is the typed nonzero
# failure. Neither is ever a clean empty completion. On FAILED it exits non-zero
# so the failure is loud. A live cycle already present means re-arm attaches - do
# not start a second watcher.
#
# Every observed watcher cycle appends one tab-separated lifecycle record to
# state/.watch-cycle-exits.log. The arm layer owns that bounded ledger; it records
# arm/watcher identities, timestamps, exit/signal classification, beacon age,
# lock identity before and after close, and successor disposition. The separate
# state/.watch-triage.log remains exclusively the watcher's absorbed-wake debug
# log and is never written here.
#
# --restart: stop ONLY this FM_HOME's watcher (the pid recorded in THIS home's
# state/.watch.lock) and own a fresh cycle, or attach if a verified live peer
# wins the singleton while the duplicate child stands down. It
# resolves and signals exactly that pid, so it can never touch another home's
# watcher. NEVER `pkill -f
# bin/fm-watch.sh`: that pattern matches every firstmate home's watcher
# (secondmate homes run the same script) and would kill siblings.
#
# --take-over <arm-pid>: own the cycle that arm <arm-pid> owns, for an owner
# that left a successor cycle running through main's turn and now parks again
# (bin/fm-supervision-host.sh). Only when this home's healthy watcher is that
# arm's own child, it stops that watcher by its locked identity: a cycle that
# delivered a reason before the stop landed reports it exactly as an attached
# arm would, and otherwise this arm owns a fresh cycle as a plain arm does.
# Recovery restoration follows docs/watcher-continuity.md "Generation reuse";
# an unconfirmed stop leaves downtime for the fresh cycle's recovery check.
# The host's take-over (FM_WATCH_KEEP_ANNOUNCED) of a stopped cycle whose marker
# is already pending downtime sets FM_WATCH_APPENDED_EPISODE on the fresh cycle
# so it delivers that queued wake instead of check: rearm-resurface.
# Any other watcher, or one that outlives the stop,
# is attached to exactly as a plain arm attaches.
#
# --stop: the same home-scoped stop without re-arming, for an owner that ends
# its own supervision cycle on purpose (the supervision host's park boundary,
# bin/fm-supervision-host.sh). The stopped watcher publishes downtime exactly
# as any watcher close does. Stop uses the lock's recorded code path, home and
# process identity so a parent can stop a mate running its own copy of bin/;
# the recorded path is never executed. It prints "watcher: stopped pid=<N>" or
# "watcher: none running" and exits 0, or exits 1 when the watcher outlived
# the stop.
# When state/.detached-home-watcher.pid is present, --stop first runs
# bin/fm-claude-stop-autoarm.sh --stop-detached so that park cannot restart
# the watcher, then stops the watcher the same way. That script's header owns
# the pid file.
#
# A copy of this script living under a disposable no-mistakes validation
# checkout (a path containing /.no-mistakes/worktrees/) refuses every mode
# outside a marked lab with
# "watcher: FAILED - refusing to arm from a disposable validation checkout" and
# exits 1 before touching any state: a watcher armed from there outlives the
# validation step, holds the real home's lock, and keeps writing that home's
# state from a checkout that is about to be deleted. A marked stock-layout lab
# home is disposable and permitted; ordinary tests use the sandbox bypass
# exported by tests/lib.sh.
#
# A copy living under a treehouse pool slot (a path containing /.treehouse/)
# refuses for the same reason with
# "watcher: FAILED - refusing to arm from a disposable treehouse worktree",
# except for the one live shape that belongs there: a firstmate home that lives
# in a pool slot (bin/fm-home-seed.sh's durable lease). That copy may arm when
# it hosts the operational home layout (data, state, config, projects) AND the
# state root this arm writes resolves inside that same copy, so the watcher
# belongs to the home it runs from and dies with it. A task worktree copy - no
# home layout, or a foreign home's state root - is disposable: a watcher armed
# from a stale pool slot outlives the copy, keeps a home's lock, and forks from
# a path that is about to be deleted (the fork-storm incident). A marked lab
# home keeps the same allowance as above.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-gate-refuse-lib.sh
. "$SCRIPT_DIR/fm-gate-refuse-lib.sh"
if [ "${FM_GATE_REFUSE_BYPASS:-}" != 1 ]; then
  # The home and state root this arm would write, resolved once for both
  # disposable-copy guards below.
  arm_lab_root=$(cd -P -- "${FM_HOME:-/nonexistent}" 2>/dev/null && pwd -P || true)
  arm_state_dir=${FM_STATE_OVERRIDE:-${STATE:-${FM_HOME:-}/state}}
  if [ -d "$arm_state_dir" ]; then
    arm_state=$(cd -P -- "$arm_state_dir" 2>/dev/null && pwd -P || true)
  elif [ ! -e "$arm_state_dir" ] && [ ! -L "$arm_state_dir" ]; then
    arm_state=$(cd -P -- "$(dirname -- "$arm_state_dir")" 2>/dev/null && pwd -P)/$(basename -- "$arm_state_dir")
  else
    arm_state=
  fi
  case "$arm_state" in "$arm_lab_root"/*) arm_state_in_lab=1 ;; *) arm_state_in_lab=0 ;; esac
  case "$SCRIPT_DIR/:$(cd "$SCRIPT_DIR" && pwd -P)/" in
    */.no-mistakes/worktrees/*)
      if ! fm_gate_lab_permitted || [ "$arm_state_in_lab" -ne 1 ]; then
        echo "watcher: FAILED - refusing to arm from a disposable validation checkout: $SCRIPT_DIR"
        exit 1
      fi ;;
    */.treehouse/*)
      arm_copy_root=$(dirname "$SCRIPT_DIR")
      arm_state_in_copy=0
      for arm_root in "$arm_copy_root" "$(cd -P -- "$arm_copy_root" 2>/dev/null && pwd -P)"; do
        [ -n "$arm_root" ] || continue
        for arm_state_form in "$arm_state" "$arm_state_dir"; do
          case "$arm_state_form" in "$arm_root"/*) arm_state_in_copy=1 ;; esac
        done
      done
      if ! { [ "$arm_state_in_copy" -eq 1 ] \
             && [ -d "$arm_copy_root/data" ] && [ -d "$arm_copy_root/state" ] \
             && [ -d "$arm_copy_root/config" ] && [ -d "$arm_copy_root/projects" ]; } \
         && ! { fm_gate_lab_permitted && [ "$arm_state_in_lab" -eq 1 ]; }; then
        echo "watcher: FAILED - refusing to arm from a disposable treehouse worktree: $SCRIPT_DIR"
        exit 1
      fi ;;
  esac
fi
# shellcheck source=bin/fm-secondmate-park-lib.sh
. "$SCRIPT_DIR/fm-secondmate-park-lib.sh"
if [ "${1:-}" != --stop ] && fm_secondmate_home_parked "${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}}"; then
  echo "watcher: secondmate parked"
  exit 0
fi
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"

FM_WATCHER_IDENTITY_CACHE=1
WATCH="$SCRIPT_DIR/fm-watch.sh"
WATCH_LOCK="$STATE/.watch.lock"
BEAT="$STATE/.last-watcher-beat"
# "Fresh" reuses the guard's threshold so there is one definition of liveness.
GRACE=${FM_GUARD_GRACE:-300}
# Base window for a freshly forked watcher to acquire the lock and beat, sized
# for an unloaded machine. Git Bash/MSYS pays a much higher fork cost while the
# watcher completes its required pre-lock migration, so its bounded default
# covers that cold start. The arm never waits exactly this long: the pre-lock
# wait scales with the host's run queue and a watcher that already holds the lock
# is followed to CONFIRM_CEILING (confirm_extend_deadline), because killing a
# live starting watcher costs supervision and buys nothing.
case "${OSTYPE:-}" in
  msys*|mingw*|cygwin*) ARM_CONFIRM_DEFAULT=30 ;;
  *) ARM_CONFIRM_DEFAULT=10 ;;
esac
CONFIRM_TIMEOUT=${FM_ARM_CONFIRM_TIMEOUT:-$ARM_CONFIRM_DEFAULT}
case "$CONFIRM_TIMEOUT" in ''|*[!0-9]*|0) CONFIRM_TIMEOUT=$ARM_CONFIRM_DEFAULT ;; esac
CONFIRM_CEILING=$(fm_arm_confirm_ceiling "$CONFIRM_TIMEOUT")
# Poll interval while attached to an existing healthy watcher.
ATTACH_POLL=${FM_ARM_ATTACH_POLL:-0.5}
# The beacon age at which the watcher's own re-arm evicts a live holder; an
# attached arm follows a slow holder up to it (attach_and_wait).
STALL_BOUND=$(fm_watcher_stall_bound)
CYCLE_LOG="$STATE/.watch-cycle-exits.log"
CYCLE_LOG_LOCK="$STATE/.watch-cycle-exits.lock"
CYCLE_LOG_MAX_BYTES=${FM_WATCH_CYCLE_LOG_MAX_BYTES:-262144}
CYCLE_LOG_KEEP_LINES=${FM_WATCH_CYCLE_LOG_KEEP_LINES:-1000}
ARM_PID=${BASHPID:-$$}
case "$CYCLE_LOG_MAX_BYTES" in ''|*[!0-9]*|0) CYCLE_LOG_MAX_BYTES=262144 ;; esac
case "$CYCLE_LOG_KEEP_LINES" in ''|*[!0-9]*|0) CYCLE_LOG_KEEP_LINES=1000 ;; esac

# Lifecycle writes are bounded and best-effort so an observability failure
# cannot stall an otherwise healthy watcher cycle. Take-over also uses the
# owner's row as stop evidence; missing evidence takes the safe recovery path
# (docs/watcher-continuity.md "Generation reuse").
# Both write through an output variable: one closed cycle used to cost about
# thirty forks in field cleaning and lock reads alone, and every one of them is
# answered by a parameter expansion or a builtin read.
cycle_clean_field_to() {  # <output-variable> <value>
  local cycle_field=${2//[$'\t\r\n']/ }
  printf -v "$1" '%s' "${cycle_field:0:512}"
}

lock_snapshot_to() {  # <output-variable>
  local snap_pid snap_identity
  fm_read_file_to snap_pid "$WATCH_LOCK/pid" || snap_pid=
  fm_read_file_to snap_identity "$WATCH_LOCK/pid-identity" || snap_identity=
  cycle_clean_field_to snap_pid "${snap_pid:-none}"
  cycle_clean_field_to snap_identity "${snap_identity:-none}"
  printf -v "$1" 'pid:%s|identity:%s' "$snap_pid" "$snap_identity"
}

WATCH_DELIVERY_LOG="$STATE/.watch-deliveries.log"
WATCH_DELIVERY_LOCK="$STATE/.watch-deliveries.lock"

cycle_active=0
cycle_watcher_pid=none
cycle_watcher_identity=none
cycle_origin=unknown
cycle_started_at=0
cycle_lock_before='pid:none|identity:none'

cycle_begin() {
  cycle_watcher_pid=$1
  cycle_origin=$2
  cycle_watcher_identity=$3
  fm_epoch_seconds_to cycle_started_at
  lock_snapshot_to cycle_lock_before
  cycle_active=1
}

cycle_refresh_lock_before() {
  [ "$cycle_active" -eq 1 ] || return 0
  if [ "$HEALTHY_PID" = "$cycle_watcher_pid" ] && [ -n "$HEALTHY_IDENTITY" ]; then
    cycle_watcher_identity=$HEALTHY_IDENTITY
  fi
  lock_snapshot_to cycle_lock_before
}

cycle_signal_name() {
  local rc=$1 signal_number
  case "$rc" in
    ''|*[!0-9]*) printf 'unknown'; return ;;
  esac
  [ "$rc" -gt 128 ] || { printf 'none'; return; }
  signal_number=$((rc - 128))
  kill -l "$signal_number" 2>/dev/null || printf '%s' "$signal_number"
}

cycle_log_append() {
  local exit_code=$1 signal=$2 reason=$3 successor=$4 ended_at beacon_age lock_after size tmp raw i
  local clean_watcher_pid clean_origin clean_exit clean_signal clean_reason
  local clean_lock_before clean_lock_after clean_successor
  [ "$cycle_active" -eq 1 ] || return 0
  fm_epoch_seconds_to ended_at
  beacon_age=$(fm_path_age "$BEAT")
  lock_snapshot_to lock_after
  cycle_clean_field_to clean_watcher_pid "$cycle_watcher_pid"
  cycle_clean_field_to clean_origin "$cycle_origin"
  cycle_clean_field_to clean_exit "$exit_code"
  cycle_clean_field_to clean_signal "$signal"
  cycle_clean_field_to clean_reason "$reason"
  cycle_clean_field_to clean_lock_before "$cycle_lock_before"
  cycle_clean_field_to clean_lock_after "$lock_after"
  cycle_clean_field_to clean_successor "$successor"

  i=0
  while ! fm_lock_try_acquire "$CYCLE_LOG_LOCK"; do
    [ "$i" -lt 20 ] || return 0
    sleep 0.02
    i=$((i + 1))
  done
  printf 'arm_pid=%s\twatcher_pid=%s\torigin=%s\tstarted_at=%s\tended_at=%s\texit_code=%s\tsignal=%s\treason=%s\tbeacon_age=%s\tlock_before=%s\tlock_after=%s\tsuccessor=%s\n' \
    "$ARM_PID" \
    "$clean_watcher_pid" \
    "$clean_origin" \
    "$cycle_started_at" \
    "$ended_at" \
    "$clean_exit" \
    "$clean_signal" \
    "$clean_reason" \
    "$beacon_age" \
    "$clean_lock_before" \
    "$clean_lock_after" \
    "$clean_successor" >> "$CYCLE_LOG" 2>/dev/null || true

  size=$(wc -c < "$CYCLE_LOG" 2>/dev/null)
  size=${size//[[:space:]]/}
  case "$size" in
    ''|*[!0-9]*) ;;
    *)
      if [ "$size" -ge "$CYCLE_LOG_MAX_BYTES" ]; then
        tmp="$CYCLE_LOG.tmp.$ARM_PID"
        raw="$tmp.raw"
        tail -n "$CYCLE_LOG_KEEP_LINES" "$CYCLE_LOG" 2>/dev/null \
          | tail -c "$CYCLE_LOG_MAX_BYTES" > "$raw" 2>/dev/null \
          && awk 'NR > 1 || /^arm_pid=/' "$raw" > "$tmp" 2>/dev/null \
          && mv -f "$tmp" "$CYCLE_LOG" 2>/dev/null
        rm -f "$tmp" "$raw" 2>/dev/null || true
      fi
      ;;
  esac
  fm_lock_release "$CYCLE_LOG_LOCK"
  cycle_active=0
}

# A persistent adapter passes the arm pid that just closed. Once this new arm
# verifies its watcher, update that predecessor's final record in place so the
# one-record-per-cycle ledger captures the actual successor outcome without an
# extra synthetic lifecycle row. A taking-over arm names itself instead, so its
# record of the cycle it took over names the cycle it started.
cycle_mark_predecessor_successor() {
  local successor=$1 predecessor=${2:-${FM_WATCH_PREDECESSOR_ARM_PID:-}} i tmp clean_successor
  case "$predecessor" in
    ''|*[!0-9]*) return 0 ;;
  esac
  [ -f "$CYCLE_LOG" ] || return 0
  i=0
  while ! fm_lock_try_acquire "$CYCLE_LOG_LOCK"; do
    [ "$i" -lt 20 ] || return 0
    sleep 0.02
    i=$((i + 1))
  done
  tmp="$CYCLE_LOG.link.$ARM_PID"
  cycle_clean_field_to clean_successor "$successor"
  awk -v target="arm_pid=$predecessor" -v replacement="successor=$clean_successor" '
    {
      lines[NR] = $0
      count = split($0, fields, "\t")
      if (fields[1] == target) {
        for (i = 1; i <= count; i += 1) {
          if (fields[i] == "successor=none") last = NR
        }
      }
    }
    END {
      for (i = 1; i <= NR; i += 1) {
        if (i == last) sub(/\tsuccessor=none$/, "\t" replacement, lines[i])
        print lines[i]
      }
    }
  ' "$CYCLE_LOG" > "$tmp" 2>/dev/null && mv -f "$tmp" "$CYCLE_LOG" 2>/dev/null
  rm -f "$tmp" 2>/dev/null || true
  fm_lock_release "$CYCLE_LOG_LOCK"
}

clear_stale_recorded_watcher_lock() {
  local lock_home lock_path lock_identity
  lock_home=$(cat "$WATCH_LOCK/fm-home" 2>/dev/null || true)
  lock_path=$(cat "$WATCH_LOCK/watcher-path" 2>/dev/null || true)
  lock_identity=$(cat "$WATCH_LOCK/pid-identity" 2>/dev/null || true)
  [ "$lock_home" = "$FM_HOME" ] || return 0
  [ "$lock_path" = "$WATCH" ] || return 0
  [ -n "$lock_identity" ] || return 0
  fm_recovery_transition "$STATE/.watcher-down" clear-stale-lock "$WATCH_LOCK" downtime
}

# A watcher is "healthy" iff the lock names a live process that is genuinely THIS
# home's watcher (the identity match guards against a recycled/reused pid) AND the
# liveness beacon is fresh within GRACE. Sets HEALTHY_PID on success. This is the
# single honesty gate: a dead pid, a reused pid, or a stale beacon all fail it, so
# this script can never report a watcher that is not really there.
HEALTHY_PID=
HEALTHY_IDENTITY=
healthy_watcher() {
  HEALTHY_PID=
  HEALTHY_IDENTITY=
  fm_watcher_healthy "$STATE" "$WATCH" "$GRACE" "$FM_HOME" || return 1
  HEALTHY_PID=$FM_WATCHER_HEALTHY_PID
  HEALTHY_IDENTITY=$FM_WATCHER_HEALTHY_IDENTITY
}

report_attached() {
  local age
  printf '%s\n' "$HEALTHY_PID" > "$STATE/.watch-attached" 2>/dev/null || true
  fm_watcher_beacon_age_to age "$BEAT"
  echo "watcher: attached pid=$HEALTHY_PID (beacon ${age}s)"
}

# Give a successor the same bounded confirmation window used for a fresh child.
# Adapter-owned continuations normally win immediately, but the bound avoids a
# false failure when process-close delivery and lock publication cross briefly.
wait_for_healthy_successor() {
  local deadline budget
  budget=$(fm_arm_confirm_budget "$CONFIRM_TIMEOUT")
  # date(1) exposes whole seconds. Add one rounding second so a timeout of one
  # second cannot collapse to a few milliseconds when called near a boundary.
  deadline=$(( $(date +%s) + budget + 1 ))
  while :; do
    healthy_watcher && return 0
    [ "$(date +%s)" -ge "$deadline" ] && return 1
    sleep 0.2
  done
}

fail_unexplained_cycle() {
  echo "watcher: FAILED - cycle ended without an actionable reason"
  return 1
}

# Read the reason the current cycle's watcher recorded in the bounded
# terminal-delivery ledger it publishes before releasing its lock. Sets
# DELIVERED_REASON; fails when no record matches the cycle's pid and identity.
DELIVERED_REASON=
cycle_delivered_reason() {
  local i clean_identity record_pid record_identity record_reason
  DELIVERED_REASON=
  clean_identity=$(printf '%s' "$cycle_watcher_identity" | tr '\t\r\n' '   ')
  i=0
  while ! fm_lock_try_acquire "$WATCH_DELIVERY_LOCK"; do
    [ "$i" -lt 20 ] || return 1
    sleep 0.02
    i=$((i + 1))
  done
  if [ -f "$WATCH_DELIVERY_LOG" ]; then
    while IFS=$'\t' read -r record_pid record_identity record_reason; do
      if [ "$record_pid" = "$cycle_watcher_pid" ] && [ "$record_identity" = "$clean_identity" ]; then
        DELIVERED_REASON=$record_reason
      fi
    done < "$WATCH_DELIVERY_LOG"
  fi
  fm_lock_release "$WATCH_DELIVERY_LOCK"
  [ -n "$DELIVERED_REASON" ]
}

# Close a cycle whose reason line this arm could not read against that ledger.
close_unobserved_cycle() {
  if cycle_delivered_reason; then
    printf '%s\n' "$DELIVERED_REASON"
    return 0
  fi
  fail_unexplained_cycle
  return 1
}

# True while <pid> is alive and this home's watcher lock still names it under
# the identity this arm's current cycle attached to, whatever its beacon age.
attached_holder_live() {
  local pid=$1 lock_pid
  fm_read_file_to lock_pid "$WATCH_LOCK/pid" || lock_pid=
  [ "$lock_pid" = "$pid" ] || return 1
  fm_pid_alive "$pid" || return 1
  fm_watcher_lock_matches_pid "$STATE" "$WATCH" "$pid" "$FM_HOME" || return 1
  [ "$FM_WATCHER_MATCHED_IDENTITY" = "$cycle_watcher_identity" ]
}

# Stay alive across identity-matched healthy holders. If one cycle ends, attach
# to a verified successor. With no successor, report the wake that cycle durably
# delivered, or fail loudly - never a clean empty completion that an adapter could
# mistake for a no-op.
# A stale beacon alone does not end the followed cycle: while the holder is alive
# and the lock still names it under the same identity, it is a slow cycle, which
# a started arm tolerates by waiting on its child, so this arm keeps following it.
# Only at the stall bound, where the watcher's own re-arm evicts a live holder,
# does it fail with the typed stalled-holder line so its owner's retry replaces it.
attach_and_wait() {
  local attached_pid=$1 age
  while :; do
    if healthy_watcher; then
      if [ "$HEALTHY_PID" != "$attached_pid" ] || [ "$HEALTHY_IDENTITY" != "$cycle_watcher_identity" ]; then
        cycle_log_append unknown unknown lock-replaced "attached:$HEALTHY_PID"
        attached_pid=$HEALTHY_PID
        cycle_begin "$attached_pid" attached "$HEALTHY_IDENTITY"
        report_attached
      fi
      fm_poll_wait "$ATTACH_POLL"
      continue
    fi
    if attached_holder_live "$attached_pid"; then
      fm_watcher_beacon_age_to age "$BEAT"
      if [ "$age" -lt "$STALL_BOUND" ]; then
        fm_poll_wait "$ATTACH_POLL"
        continue
      fi
      cycle_log_append unknown unknown attached-holder-stalled none
      echo "watcher: FAILED - attached watcher pid=$attached_pid stalled (beacon ${age}s at or past hard bound ${STALL_BOUND}s)"
      return 1
    fi
    if wait_for_healthy_successor; then
      cycle_log_append unknown unknown attached-cycle-ended "attached:$HEALTHY_PID"
      attached_pid=$HEALTHY_PID
      cycle_begin "$attached_pid" attached "$HEALTHY_IDENTITY"
      report_attached
      continue
    fi
    if close_unobserved_cycle; then
      cycle_log_append unknown unknown attached-delivered-wake none
      return 0
    fi
    cycle_log_append unknown unknown attached-cycle-ended none
    return 1
  done
}

# shellcheck disable=SC2329 # Invoked indirectly by the signal traps below.
handle_attached_signal() {
  local signal=$1 rc=$2
  trap - HUP TERM INT
  cycle_log_append "$rc" "$signal" arm-interrupted none
  exit "$rc"
}

trap 'fm_poll_wait_signal handle_attached_signal HUP 129' HUP
trap 'fm_poll_wait_signal handle_attached_signal TERM 143' TERM
trap 'fm_poll_wait_signal handle_attached_signal INT 130' INT

watch_output_has_wake() {
  local out=$1
  grep -Eq '^(signal:|stale:|check:|heartbeat($|:))' "$out" 2>/dev/null
}

watch_output_reason_type() {
  local out=$1 line
  line=$(grep -E '^(signal:|stale:|check:|heartbeat($|:))' "$out" 2>/dev/null | head -1 || true)
  case "$line" in
    signal:*) printf 'actionable-signal' ;;
    stale:*) printf 'actionable-stale' ;;
    check:*) printf 'actionable-check' ;;
    heartbeat*) printf 'actionable-heartbeat' ;;
    *) printf 'none' ;;
  esac
}

print_watch_output() {
  local out=$1
  [ -s "$out" ] && cat "$out"
}

handling_successor_generation() {
  [ -n "${FM_WATCH_PREDECESSOR_ARM_PID:-}" ] || return 0
  fm_recovery_marker_snapshot "$STATE/.watcher-down" || return 1
  case "$FM_RECOVERY_MARKER_TOKEN" in
    pending:downtime:*|pending:handling:*|announced:downtime:*|announced:handling:*) printf '%s' "${FM_RECOVERY_MARKER_TOKEN##*:}" ;;
    acked:*|'') ;;
    *) return 1 ;;
  esac
}

mode=arm
handling_generation=
handling_watcher_pid=
take_over_arm_pid=
case "${1:-}" in
  ''|arm|--arm) mode=arm ;;
  --restart) mode=restart ;;
  --stop) mode=stop ;;
  --take-over)
    mode=take-over
    take_over_arm_pid=${2:-}
    case "$take_over_arm_pid" in ''|*[!0-9]*) echo "watcher: invalid take-over arm pid" >&2; exit 2 ;; esac
    [ "$#" -eq 2 ] || { echo "watcher: unexpected take-over arguments" >&2; exit 2; }
    ;;
  --handling-delivered)
    mode=handling-delivered
    handling_generation=${2:-}
    [ "${3:-}" = --watcher-pid ] || { echo "watcher: invalid handling delivery confirmation" >&2; exit 2; }
    handling_watcher_pid=${4:-}
    case "$handling_generation" in ''|*[!A-Za-z0-9._-]*) echo "watcher: invalid recovery generation" >&2; exit 2 ;; esac
    case "$handling_watcher_pid" in ''|*[!0-9]*) echo "watcher: invalid successor watcher pid" >&2; exit 2 ;; esac
    [ "$#" -eq 4 ] || { echo "watcher: unexpected handling delivery arguments" >&2; exit 2; }
    ;;
  *) echo "usage: $(basename "$0") [--restart | --stop | --take-over ARM_PID | --handling-delivered GENERATION --watcher-pid PID]" >&2; exit 2 ;;
esac

if [ "$mode" = handling-delivered ]; then
  # The arm has already snapshotted the generation into the argument. Production
  # spends the next stretch starting this process; a due check can append in
  # that stretch and mint a new downtime generation. FM_TEST_HANDLING_CONFIRM_DELAY
  # (seconds) holds that stretch open, and only when FM_TEST_SEAM=1. The stamp
  # is the fixture check's cue that the snapshot is already fixed.
  if [ "${FM_TEST_SEAM:-}" = 1 ]; then
    case "${FM_TEST_HANDLING_CONFIRM_DELAY:-}" in
      ''|*[!0-9.]*|*.*.*|.*|*.) ;;
      *)
        printf 'wait\n' > "$STATE/.fm-test-handling-confirm-wait" 2>/dev/null || true
        sleep "$FM_TEST_HANDLING_CONFIRM_DELAY"
        ;;
    esac
  fi
  fm_pid_alive "$handling_watcher_pid" \
    && fm_watcher_lock_matches_pid "$STATE" "$WATCH" "$handling_watcher_pid" "$FM_HOME" \
    && fm_recovery_marker_begin_handling "$STATE/.watcher-down" "$handling_generation"
  exit $?
fi

# Home-scoped stop: only the watcher pid recorded in THIS home's lock. Waits
# for it to actually exit, so a fresh watcher either takes a released lock or
# reclaims a now-dead-pid stale lock instead of seeing the dying one as a live
# holder and no-opping. Sets STOPPED_PID to the pid it stopped.
STOPPED_PID=
stop_home_watcher() {
  local lock_pid watch_path=$WATCH i
  fm_read_file_to lock_pid "$WATCH_LOCK/pid" || lock_pid=
  fm_pid_alive "$lock_pid" || return 0
  if [ "$mode" = stop ]; then
    # Explicit lifecycle stop belongs to the home, even when its watcher was
    # launched from another checkout. Keep the recorded home and full process
    # identity checks; use the path only as identity data, never as a command.
    watch_path=$(cat "$WATCH_LOCK/watcher-path" 2>/dev/null || true)
    [ -n "$watch_path" ] || { echo 'watcher: FAILED - live watcher has no recorded code path' >&2; return 1; }
  fi
  if fm_watcher_lock_matches_pid "$STATE" "$watch_path" "$lock_pid" "$FM_HOME"; then
    kill -TERM "$lock_pid" 2>/dev/null || true
    i=0
    while [ "$i" -lt 50 ] && fm_pid_alive "$lock_pid"; do
      sleep 0.1
      i=$((i + 1))
    done
    STOPPED_PID=$lock_pid
  elif ! clear_stale_recorded_watcher_lock; then
    echo "watcher: FAILED - stale watcher recovery state could not be persisted" >&2
    return 1
  fi
}

if [ "$mode" = restart ]; then
  stop_home_watcher || exit 1
fi

if [ "$mode" = stop ]; then
  if [ -e "$STATE/.detached-home-watcher.pid" ] || [ -L "$STATE/.detached-home-watcher.pid" ]; then
    "$SCRIPT_DIR/fm-claude-stop-autoarm.sh" --stop-detached || exit 1
  fi
  stop_home_watcher || exit 1
  if [ -n "$STOPPED_PID" ] && fm_pid_alive "$STOPPED_PID"; then
    echo "watcher: FAILED - pid=$STOPPED_PID did not stop"
    exit 1
  elif [ -n "$STOPPED_PID" ]; then
    echo "watcher: stopped pid=$STOPPED_PID"
  else
    echo "watcher: none running"
  fi
  exit 0
fi

# Stop the watcher the named arm owns, by its locked identity, and wait for it
# to exit (header, --take-over). Returns 3 after printing the reason that cycle
# delivered before the stop landed, 0 once it stopped without delivering, and
# 1 when it was not stopped (its handover state was unreadable, or it outlived
# the stop), which leaves it to the plain attach below.
take_over_cycle() {  # <watcher-pid> <identity>
  local pid=$1 i owner_signal
  cycle_begin "$pid" attached "$2"
  fm_recovery_marker_handover_snapshot "$STATE/.watcher-down" || return 1
  if attached_holder_live "$pid"; then
    kill -TERM "$pid" 2>/dev/null || true
  fi
  i=0
  while [ "$i" -lt 50 ] && fm_pid_alive "$pid"; do
    sleep 0.1
    i=$((i + 1))
  done
  if fm_pid_alive "$pid"; then
    return 1
  fi
  if cycle_delivered_reason; then
    cycle_log_append unknown unknown taken-over-delivered-wake none
    printf '%s\n' "$DELIVERED_REASON"
    return 3
  fi
  # Only the owner can wait on this watcher and distinguish our TERM from a
  # self-exit that raced the stop. Give its post-wait ledger append a short bound.
  i=0
  owner_signal=
  while [ "$i" -lt 50 ]; do
    owner_signal=$(awk -F '\t' -v arm="$take_over_arm_pid" -v watcher="$pid" '
      $1 == "arm_pid=" arm && $2 == "watcher_pid=" watcher { signal = $7 }
      END { sub(/^signal=/, "", signal); print signal }
    ' "$CYCLE_LOG" 2>/dev/null || true)
    [ -z "$owner_signal" ] || break
    sleep 0.02
    i=$((i + 1))
  done
  if [ "$owner_signal" = TERM ]; then
    fm_recovery_marker_handover_restore "$STATE/.watcher-down" \
      "$FM_RECOVERY_HANDOVER_TOKEN" "$FM_RECOVERY_HANDOVER_SEQ" || true
    cycle_log_append unknown unknown taken-over none
  else
    cycle_log_append unknown unknown taken-over-unconfirmed-stop none
  fi
  return 0
}

TAKEN_OVER=0
if [ "$mode" = take-over ]; then
  mode=arm
  if healthy_watcher \
    && [ "$(ps -o ppid= -p "$HEALTHY_PID" 2>/dev/null | tr -d ' ')" = "$take_over_arm_pid" ]; then
    take_over_cycle "$HEALTHY_PID" "$HEALTHY_IDENTITY"
    case $? in
      0) TAKEN_OVER=1 ;;
      3) exit 0 ;;
    esac
  fi
fi

# If a genuinely live+fresh watcher already holds the lock, do not start a second
# one - attach to that cycle and wait until it ends so the harness notify fires
# then, not as an immediate empty wake. (--restart skips this: it just stopped
# this home's watcher and wants a fresh one.)
if [ "$mode" = arm ] && healthy_watcher; then
  cycle_mark_predecessor_successor "attached:$HEALTHY_PID"
  cycle_begin "$HEALTHY_PID" attached "$HEALTHY_IDENTITY"
  report_attached
  attach_and_wait "$HEALTHY_PID"
  exit $?
fi

# Start a watcher as a tracked child and confirm it before settling in. The child
# stays our child for its whole life: we wait on it, so killing this arm (the
# harness-tracked task) tears the watcher down too, and the watcher's eventual
# wake exit propagates out so the harness re-notifies firstmate.
child=
child_out=
cleanup_child() {
  if [ -n "$child" ] && fm_pid_alive "$child"; then
    kill -TERM "$child" 2>/dev/null || true
  fi
  if [ -n "$child_out" ]; then
    rm -f "$child_out" 2>/dev/null || true
  fi
}

# shellcheck disable=SC2329 # Invoked indirectly by the signal traps below.
handle_arm_signal() {
  local signal=$1 rc=$2
  trap - HUP TERM INT
  if [ -n "$child" ] && fm_pid_alive "$child"; then
    # The watcher installs its own cleanup traps only after acquiring and
    # publishing the home-bound lock identity. Do not TERM it in the middle of
    # stale-lock acquisition: that can abandon the steal mutex. Let startup
    # reach that cleanup-ready point (or exit naturally) before forwarding TERM,
    # but never past the startup confirmation deadline.
    while fm_pid_alive "$child"; do
      if fm_watcher_lock_matches_pid "$STATE" "$WATCH" "$child" "$FM_HOME" \
        || [ "$(date +%s)" -ge "$deadline" ]; then
        kill -TERM "$child" 2>/dev/null || true
        break
      fi
      sleep 0.02
    done
    wait "$child" 2>/dev/null || true
  fi
  cycle_log_append "$rc" "$signal" arm-interrupted none
  cleanup_child
  exit "$rc"
}

trap 'fm_poll_wait_signal handle_arm_signal HUP 129' HUP
trap 'fm_poll_wait_signal handle_arm_signal TERM 143' TERM
trap 'fm_poll_wait_signal handle_arm_signal INT 130' INT

child_out=$(mktemp "$STATE/.watch-arm-output.XXXXXX") || {
  echo "watcher: FAILED - no live watcher with a fresh beacon"
  exit 1
}
# A freshly forked watcher publishes its first liveness beacon only after it has
# taken the singleton lock and finished startup, and BOTH phases stretch with the
# host's load: at load average ~110 every fixed 10s window expired first, so the
# arm TERMed healthy watchers and the home lost supervision. The wait therefore
# follows what the child is observably doing:
#
#   - Before it holds the lock there is no progress to read, so the wait is the
#     load-scaled pre-lock budget (fm_arm_confirm_budget), recomputed as the run
#     queue grows rather than fixed at fork time.
#   - Once the lock names this live child it IS this home's watcher, so wait for
#     its beacon all the way to the ceiling. Killing it there would discard a
#     watcher that is already holding the singleton.
#
# CONFIRM_CEILING bounds both, and a child that is gone is resolved by the loop's
# own liveness branch, so a dead or wedged watcher is still an arm failure with
# the existing failure line and the turn-end guard behind it.
confirm_started_at=$(date +%s)
confirm_pre_lock_deadline() {
  local budget
  budget=$(fm_arm_confirm_budget "$CONFIRM_TIMEOUT")
  # date(1) exposes whole seconds. Keep the configured confirmation budget from
  # collapsing when startup begins just before the next second boundary.
  printf '%s\n' "$(( confirm_started_at + budget + 1 ))"
}
# Raise the live child's confirmation deadline when there is still something to
# wait on. Returns 1 when the wait is spent, so the caller reports the failure.
confirm_extend_deadline() {
  local limit candidate
  limit=$(( confirm_started_at + CONFIRM_CEILING + 1 ))
  if fm_watcher_lock_matches_pid "$STATE" "$WATCH" "$child" "$FM_HOME"; then
    candidate=$limit
  else
    candidate=$(confirm_pre_lock_deadline)
    [ "$candidate" -le "$limit" ] || candidate=$limit
  fi
  [ "$candidate" -gt "$deadline" ] || return 1
  deadline=$candidate
}
deadline=$(confirm_pre_lock_deadline)
# Set only for the supervision host's take-over (FM_WATCH_KEEP_ANNOUNCED) that
# stopped a live cycle whose marker was already pending downtime: a durable
# append during the pass-through gap. A plain --take-over keeps its own
# check: rearm-resurface contract. The fresh
# cycle delivers that queued wake instead of check: rearm-resurface
# (docs/watcher-continuity.md "Generation reuse").
FM_WATCH_APPENDED_EPISODE=0
if [ "$TAKEN_OVER" = 1 ] && [ "${FM_WATCH_KEEP_ANNOUNCED:-0}" = 1 ]; then
  case "$FM_RECOVERY_HANDOVER_TOKEN" in
    pending:downtime:*) FM_WATCH_APPENDED_EPISODE=1 ;;
  esac
fi
export FM_WATCH_APPENDED_EPISODE
if [ -n "${FM_WATCH_PREDECESSOR_ARM_PID:-}" ]; then
  FM_WATCH_HANDLING_SUCCESSOR=1 "$WATCH" >"$child_out" &
else
  "$WATCH" >"$child_out" &
fi
child=$!
cycle_begin "$child" started "$(fm_pid_identity "$child" 2>/dev/null || true)"
child_done=0

owned_child_finished() {
  local rc=$1 signal reason_type status
  signal=$(cycle_signal_name "$rc")
  if [ "$rc" -eq 0 ] && watch_output_has_wake "$child_out"; then
    reason_type=$(watch_output_reason_type "$child_out")
    cycle_log_append "$rc" "$signal" "$reason_type" none
    print_watch_output "$child_out"
    rm -f "$child_out" 2>/dev/null || true
    child=
    child_out=
    return 0
  fi

  if [ "$rc" -eq 0 ]; then
    if wait_for_healthy_successor; then
      cycle_log_append "$rc" "$signal" unexpected-clean-exit "attached:$HEALTHY_PID"
      print_watch_output "$child_out"
      rm -f "$child_out" 2>/dev/null || true
      child=
      child_out=
      cycle_mark_predecessor_successor "attached:$HEALTHY_PID"
      report_attached
      cycle_begin "$HEALTHY_PID" attached "$HEALTHY_IDENTITY"
      attach_and_wait "$HEALTHY_PID"
      return $?
    fi
    print_watch_output "$child_out"
    rm -f "$child_out" 2>/dev/null || true
    child=
    child_out=
    if close_unobserved_cycle; then
      cycle_log_append "$rc" "$signal" clean-exit-delivered-wake none
      return 0
    fi
    cycle_log_append "$rc" "$signal" unexpected-clean-exit none
    return 1
  fi

  reason_type="nonzero-exit"
  [ "$signal" = none ] || reason_type="signal-exit"
  cycle_log_append "$rc" "$signal" "$reason_type" none
  print_watch_output "$child_out"
  if ! grep -q '^watcher: FAILED' "$child_out" 2>/dev/null; then
    echo "watcher: FAILED - watcher cycle exited $rc without an actionable reason"
  fi
  rm -f "$child_out" 2>/dev/null || true
  child=
  child_out=
  status=$rc
  [ "$status" -gt 0 ] || status=1
  return "$status"
}

# Verify the outcome: poll until this child is the confirmed healthy watcher, or
# until some other watcher legitimately holds the singleton (a startup race), or
# until the child gives up. Only then print the honest line.
while :; do
  if healthy_watcher; then
    if [ "$HEALTHY_PID" = "$child" ]; then
      if grep -q '^watcher: replaced stalled pid ' "$child_out" 2>/dev/null; then
        # The child evicted a live holder whose beacon stalled past the hard
        # bound (bin/fm-watch.sh evict_stalled_holder). Ledger that as its own
        # row - lock_before still names the evicted holder - then reopen this
        # cycle so its ordinary close row follows as usual.
        cycle_log_append 0 none stalled-holder-replaced "started:$child"
        cycle_begin "$child" started "$HEALTHY_IDENTITY"
      fi
      cycle_refresh_lock_before
      if ! handling_generation=$(handling_successor_generation); then
        cleanup_child
        wait "$child" 2>/dev/null || true
        cycle_log_append 1 none handling-handoff-failed none
        echo "watcher: FAILED - established successor could not inspect handling state"
        exit 1
      fi
      cycle_mark_predecessor_successor "started:$child"
      [ "$TAKEN_OVER" -eq 0 ] || cycle_mark_predecessor_successor "started:$child" "$ARM_PID"
      if [ -n "$handling_generation" ]; then
        echo "watcher: started pid=$child (beacon fresh) recovery-generation=$handling_generation"
      else
        echo "watcher: started pid=$child (beacon fresh)"
      fi
      wait "$child"
      rc=$?
      owned_child_finished "$rc"
      exit $?
    fi
    # Another watcher won the singleton; our child stood down.
    wait "$child"
    rc=$?
    owned_child_finished "$rc"
    exit $?
  fi
  if [ "$child_done" -eq 0 ] && ! fm_pid_alive "$child"; then
    wait "$child"
    rc=$?
    child_done=1
    owned_child_finished "$rc"
    exit $?
  fi
  if [ "$(date +%s)" -ge "$deadline" ]; then
    # Never TERM a watcher that is alive and still starting: extend while the
    # load-scaled budget or the lock-holding ceiling leaves time to wait.
    if ! fm_pid_alive "$child" || ! confirm_extend_deadline; then
      break
    fi
  fi
  sleep 0.2
done

trap - HUP TERM INT
print_watch_output "$child_out"
cleanup_child
wait "$child" 2>/dev/null
rc=$?
cycle_log_append "$rc" "$(cycle_signal_name "$rc")" confirmation-timeout none
echo "watcher: FAILED - no live watcher with a fresh beacon"
exit 1
