#!/usr/bin/env bash
# tests/fm-watch-idle-round-starts.test.sh - an idle second-mate round stays cheap.
#
# About seventy quiet task records, most older than a day and a few newer, with
# working, blocked, and paused statuses mixed in. Two real watcher rounds, then
# the programs the second round started. A fork or a subshell is not a program.
set -u

# shellcheck source=tests/watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/watch-triage-helpers.sh"

WATCHER_BASH=${FM_IDLE_ROUND_BASH:-${BASH:-$(command -v bash)}}
if ! "$WATCHER_BASH" -c 'if [ "${BASH_VERSINFO[0]}" -lt 4 ] || { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -lt 2 ]; }; then exit 1; fi'; then
  printf 'skip: idle-round sampler needs dynamic descriptors and builtin epoch clock (Bash 4.2+)\n'
  exit 0
fi

QUIET_EPOCH=1700000000
NOW=$((QUIET_EPOCH + 90000))
TASKS=71
IDLE_ROUND_START_LIMIT=50

seed_fleet() {  # <state>
  local state=$1 i id window kind status age
  printf 'mate\n' > "$(dirname "$state")/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' \
    "$(dirname "$state")/parent" > "$(dirname "$state")/.fm-secondmate-parent"
  mkdir -p "$(dirname "$state")/parent/state"
  i=1
  while [ "$i" -le "$TASKS" ]; do
    id=$(printf 't%02d' "$i")
    window="test:fm-$id"
    kind=ship
    status='working: still compiling'
    case $((i % 10)) in
      1) status='blocked: waiting on review' ;;
      2) status='paused: waiting on the build queue' ;;
      3) kind=secondmate; status='working: supervising' ;;
    esac
    age=$QUIET_EPOCH
    [ "$i" -gt 4 ] || age=$((NOW - 3600))
    printf 'window=%s\nkind=%s\nharness=grok\nbackend=tmux\nspawn_gen=g%s\n' \
      "$window" "$kind" "$i" > "$state/$id.meta"
    printf '%s\n' "$status" > "$state/$id.status"
    set_mtime "$age" "$state/$id.status"
    prime_status_seen "$state" "$state/$id.status"
    i=$((i + 1))
  done
  touch "$state/.last-check" "$state/.last-heartbeat" "$state/.secondmate-liveness-tick" \
    "$state/home-summary.json"
  printf 'epoch=%s\ncursor=\n' "$(date +%s)" > "$state/.inactive-outcome-reconcile"
}

install_counter() {  # <dir>
  local dir=$1 tool real
  mkdir -p "$dir/shims"
  for tool in cat ps stat grep date sed jq sleep touch awk tr uname mkdir \
    basename dirname readlink ln mktemp rm rmdir wc cut tail mv head perl \
    python3 md5 md5sum shasum cksum sort od chmod cp find; do
    real=$(command -v "$tool") || continue
    cat > "$dir/shims/$tool" <<SH
#!/bin/sh
printf 'program $tool\n' >> "\$EVENTS"
exec '$real' "\$@"
SH
    chmod +x "$dir/shims/$tool"
  done
  cat > "$dir/shims/tmux" <<'SH'
#!/bin/sh
printf 'program tmux\n' >> "$EVENTS"
if [ "${1:-}" = list-windows ]; then
  printf '%s\n' "${FM_FAKE_TMUX_WINDOWS:-}"
  exit 0
fi
if [ "${1:-}" = capture-pane ]; then
  printf 'idle pane\n'
  exit 0
fi
if [ "${1:-}" = display-message ]; then
  case "$*" in
    *pane_current_command*) printf 'grok\n'; exit 0 ;;
  esac
fi
exit 1
SH
  chmod +x "$dir/shims/tmux"
  cat > "$dir/instrument" <<'SH'
[ "${BASH_VERSINFO[0]}" -ge 4 ] || return 0
if [ -z "${BUDGET_OWNER:-}" ] && [ "$0" = "$BUDGET_TARGET" ]; then
  BUDGET_OWNER=$BASHPID
  export BUDGET_OWNER
fi
budget_debug() {
  local command=$1 caller=$2 word
  [ "$BASHPID" = "${BUDGET_OWNER:-}" ] || return 0
  case "$command" in
    /usr/bin/stat\ *|/bin/rm\ *|/usr/bin/stat|/bin/rm)
      printf 'program %s\n' "${command%% *}" >> "$EVENTS"
      ;;
    *)
      for word in $command; do
        case "$word" in
          /usr/bin/stat|/bin/rm|/bin/ps|/usr/bin/ps|/bin/sleep|/usr/bin/touch)
            printf 'program %s\n' "$word" >> "$EVENTS"
            ;;
        esac
      done
      ;;
  esac
  case "$caller:$command" in
    main:event_wait_or_sleep)
      budget_cycle=$((${budget_cycle:-0} + 1))
      printf 'cycle %s\n' "$budget_cycle" >> "$EVENTS"
      if [ "$budget_cycle" -eq 3 ]; then
        trap - DEBUG
        exit 0
      fi
      ;;
  esac
}
set -T
trap 'budget_debug "$BASH_COMMAND" "${FUNCNAME[0]:-main}"' DEBUG
SH
}

test_an_idle_secondmate_round_starts_under_fifty_programs() {
  local dir state counter events started cycles watcher
  dir=$(make_case idle-round)
  state="$dir/state"
  counter="$dir/counter"
  events="$dir/events"
  mkdir -p "$dir/config" "$dir/data"
  seed_fleet "$state"
  install_counter "$counter"
  : > "$events"
  export EVENTS="$events"
  watcher=$WATCHER_BASH
  PATH="$counter/shims:$dir/fakebin:${FM_IDLE_ROUND_PATH:-$PATH}" \
    FM_HOME="$(dirname "$state")" FM_ROOT_OVERRIDE="$(dirname "$state")" \
    FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$dir/config" FM_DATA_OVERRIDE="$dir/data" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_SECONDMATE_LIVENESS_SECS=99999999 FM_PAUSE_RESURFACE_SECS=999999 \
    FM_STALE_ESCALATE_SECS=999999 FM_IDLE_VERDICT_NOW="$NOW" \
    FM_WATCH_HANDLING_SUCCESSOR=1 \
    FM_FAKE_CREW_STATE='state: working · source: run-step · ci running' \
    FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" \
    BASH_ENV="$counter/instrument" BUDGET_TARGET="$WATCH" \
    "$watcher" "$WATCH" > "$dir/watch.out" 2>&1
  cycles=$(awk '$1 == "cycle" { n++ } END { printf "%d", n+0 }' "$events")
  [ "$cycles" -ge 2 ] \
    || fail "the idle watcher never finished round 2 ($cycles cycle markers, $(wc -c < "$events" | tr -d ' ') event bytes): $(tail -20 "$dir/watch.out")"
  [ -s "$events" ] || fail "the idle watcher wrote no events"
  started=$(awk '
    $1 == "cycle" { cycle=$2; next }
    cycle == 2 && $1 == "program" { n++ }
    END { printf "%d", n+0 }
  ' "$events")
  case "$started" in ''|*[!0-9]*) fail "the idle round count was not a number: $started" ;; esac
  [ "$started" -gt 0 ] \
    || fail "the idle round recorded no program starts; the sampler did not see the round"
  [ "$started" -lt "$IDLE_ROUND_START_LIMIT" ] \
    || fail "the idle round started $started programs, not under $IDLE_ROUND_START_LIMIT: $(awk '$1=="cycle"{c=$2} c==2 && $1=="program"{print $2}' "$events" | sort | uniq -c)"
  unset EVENTS
  pass "an idle second-mate round started $started programs"
}

if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
  exit 0
fi

test_an_idle_secondmate_round_starts_under_fifty_programs
