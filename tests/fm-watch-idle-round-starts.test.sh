#!/usr/bin/env bash
# tests/fm-watch-idle-round-starts.test.sh - an idle second-mate round stays cheap.
#
# About seventy quiet task records, most older than a day and a few newer, with
# working, blocked, and paused statuses mixed in. One real watcher runs until
# its ladder has settled: round 1 records each pane hash, round 2 counts it,
# round 3 classifies the stable panes, round 4 settles them (a wedge timer armed
# and checked once), so round 5 is the steady idle round, and its program starts
# are counted. A fork or a subshell is not a program; a program started from a
# subshell is.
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
# Round 5 is the first round after the ladder settles; the watcher stops when
# round 6 begins, so round 5 is counted whole, its closing wait included.
MEASURE_ROUND=5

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
    set_mtime "$QUIET_EPOCH" "$state/$id.meta"
    printf '%s\n' "$status" > "$state/$id.status"
    set_mtime "$age" "$state/$id.status"
    prime_status_seen "$state" "$state/$id.status"
    i=$((i + 1))
  done
  touch "$state/.last-check" "$state/.last-heartbeat" "$state/.secondmate-liveness-tick" \
    "$state/home-summary.json"
  printf 'epoch=%s\ncursor=\n' "$(date +%s)" > "$state/.inactive-outcome-reconcile"
}

# The counter has three parts, and together they see every program start:
#   - a shim for every executable on the real PATH, so a program started by its
#     name, anywhere in the watcher's tree, logs itself (tmux gets a fake);
#   - BASH_ENV: every bash script started in the tree logs itself, unless a
#     shim just logged it, so a script started by a path ("$SCRIPT_DIR/...",
#     "$FM_CREW_STATE_BIN") is counted exactly once;
#   - a DEBUG trap in the watcher and its subshells for the one case left: a
#     non-bash program named by a path (/usr/bin/stat, LC_ALL=C /bin/ps, a
#     path held in a variable). It reads only the word a simple command runs;
#     bash runs the trap for each simple command, including the ones inside a
#     pipeline, a $(...), and a compound command, in their own subshells.
install_counter() {  # <dir>
  local dir=$1 real_path d p name
  local -a dirs=()
  mkdir -p "$dir/shims"
  real_path=${FM_IDLE_ROUND_PATH:-$PATH}
  IFS=: read -r -a dirs <<< "$real_path"
  for d in "${dirs[@]}"; do
    [ -d "$d" ] || continue
    case "$d" in *[!A-Za-z0-9._/+-]*) continue ;; esac
    for p in "$d"/*; do
      name=${p##*/}
      case "$name" in ''|tmux|*[!A-Za-z0-9._+-]*) continue ;; esac
      [ -f "$p" ] && [ -x "$p" ] || continue
      [ ! -e "$dir/shims/$name" ] || continue
      {
        printf '#!/bin/sh\n'
        printf 'printf "program %%s\\n" %s >> "$EVENTS"\n' "$name"
        printf 'BUDGET_SHIMMED=%s; export BUDGET_SHIMMED\n' "$name"
        printf 'exec %s "$@"\n' "$p"
      } > "$dir/shims/$name"
    done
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
  chmod +x "$dir/shims"/*
  cat > "$dir/instrument" <<'SH'
# A bash script other than the watcher: count it, unless the shim that started
# it by name already did (bash -c and sh -c carry no script name of their own).
if [ "$0" != "$BUDGET_TARGET" ]; then
  case "${BUDGET_SHIMMED-}" in
    "${0##*/}"|bash|sh) ;;
    *) printf 'program %s\n' "${0##*/}" >> "$EVENTS" ;;
  esac
  unset BUDGET_SHIMMED
  return 0
fi
unset BUDGET_SHIMMED
[ "${BASH_VERSINFO[0]}" -ge 4 ] || return 0
# The watcher itself. Its rounds are marked where each one starts: the
# top-of-loop beat in the main process.
budget_debug() {
  local __bd_cmd=$1 __bd_caller=$2 __bd_word __bd_name __bd_path __bd_head __bd_i=0 __bd_open __bd_close
  local -a __bd_words=()
  shift 2
  if [ "$BASHPID" = "$$" ] && [ "$__bd_caller:$__bd_cmd" = main:watcher_beat ]; then
    budget_round=$((${budget_round:-0} + 1))
    if [ "$budget_round" -gt "$BUDGET_LAST_ROUND" ]; then
      printf 'end %s\n' "$BUDGET_LAST_ROUND" >> "$EVENTS"
      trap - DEBUG
      exit 0
    fi
    printf 'round %s\n' "$budget_round" >> "$EVENTS"
    return 0
  fi
  case "$__bd_cmd" in */*|*'$'*) ;; *) return 0 ;; esac
  read -r -a __bd_words <<< "$__bd_cmd" || true
  while [ "$__bd_i" -lt "${#__bd_words[@]}" ]; do
    __bd_word=${__bd_words[$__bd_i]}
    case "$__bd_word" in
      [A-Za-z_]*=*)
        __bd_name=${__bd_word%%=*}
        case "$__bd_name" in *[!A-Za-z0-9_]*) break ;; esac
        # A substitution that runs past this word (`x=$(f "$a/$b")`) holds the
        # rest of the command; set -T traces the commands inside it on their own.
        __bd_open=${__bd_word//[!(]/}
        __bd_close=${__bd_word//[!)]/}
        [ "${#__bd_open}" -le "${#__bd_close}" ] || return 0
        ;;
      exec|'!'|command) ;;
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
  case "$__bd_word" in
    */*) ;;
    *) return 0 ;;
  esac
  case "$__bd_word" in
    *'$'*|*'`'*) printf 'program ?%s\n' "$__bd_word" >> "$EVENTS"; return 0 ;;
  esac
  [ -f "$__bd_word" ] && [ -x "$__bd_word" ] || return 0
  # A bash script counts itself through BASH_ENV.
  __bd_head=
  IFS= read -r __bd_head < "$__bd_word" 2>/dev/null || true
  case "$__bd_head" in '#!'*bash*) return 0 ;; esac
  printf 'program %s\n' "${__bd_word##*/}" >> "$EVENTS"
}
set -T
trap 'budget_debug "$BASH_COMMAND" "${FUNCNAME[0]:-main}" "$@"' DEBUG
SH
}

test_an_idle_secondmate_round_starts_under_fifty_programs() {
  local dir state counter events started rounds watcher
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
    BUDGET_LAST_ROUND="$MEASURE_ROUND" \
    "$watcher" "$WATCH" > "$dir/watch.out" 2>&1
  rounds=$(awk '$1 == "round" { n++ } END { printf "%d", n+0 }' "$events")
  [ "$rounds" -ge "$MEASURE_ROUND" ] \
    || fail "the idle watcher never reached round $MEASURE_ROUND ($rounds round markers, $(wc -c < "$events" | tr -d ' ') event bytes): $(tail -20 "$dir/watch.out")"
  [ -s "$events" ] || fail "the idle watcher wrote no events"
  grep -qx "end $MEASURE_ROUND" "$events" \
    || fail "the idle watcher stopped before round $MEASURE_ROUND finished: $(tail -20 "$dir/watch.out")"
  started=$(awk '
    $1 == "round" { round=$2; next }
    $1 == "end" { round=-1; next }
    round == m && $1 == "program" { n++ }
    END { printf "%d", n+0 }
  ' m="$MEASURE_ROUND" "$events")
  case "$started" in ''|*[!0-9]*) fail "the idle round count was not a number: $started" ;; esac
  [ "$started" -gt 0 ] \
    || fail "the idle round recorded no program starts; the sampler did not see the round"
  [ "$started" -lt "$IDLE_ROUND_START_LIMIT" ] \
    || fail "the idle round started $started programs, not under $IDLE_ROUND_START_LIMIT: $(awk -v m="$MEASURE_ROUND" '$1=="round"{c=$2} $1=="end"{c=-1} c==m && $1=="program"{print $2}' "$events" | sort | uniq -c)"
  unset EVENTS
  pass "an idle second-mate round started $started programs"
}

if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
  exit 0
fi

test_an_idle_secondmate_round_starts_under_fifty_programs
