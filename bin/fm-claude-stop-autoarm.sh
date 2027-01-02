#!/usr/bin/env bash
# Claude Stop-owned watcher auto-arm (asyncRewake hook).
#
# Registered in tracked .claude/settings.json as a Stop command hook with
# "asyncRewake": true and an explicit multi-hour timeout. Claude Code fires it
# in the background on EVERY Stop of a Claude primary session, with no
# deduplication across firings. It owns routine tokenless watcher continuity
# for Claude primaries (main home and marked secondmate homes):
#
#   - Scope: only a genuine primary checkout (plain checkout or validly marked
#     secondmate home) with AGENTS.md, bin/, and the effective state dir - the
#     exact fm-turnend-guard.sh scope. Child crew/scout worktrees stay inert.
#   - Identity: only when THIS session holds state/.lock, as
#     bin/fm-session-lock-lib.sh decides it: the recorded pid is a harness
#     ancestor, or a live lock was recorded under this same trusted Claude
#     session id (which is what keeps a background session arming after its
#     transient helper chain is recycled).
#     When an existing numeric owner fails the shared harness-liveness predicate,
#     the hook delegates guarded recovery to bin/fm-lock.sh and then re-verifies
#     ownership. A live owner, missing lock, malformed lock, or unresolved
#     ancestry remains inert, so a competing session never arms or rewakes.
#   - AFK: while state/.afk exists the away daemon owns the watcher and triage;
#     this hook exits 0 and NEVER rewakes the primary (checked again at
#     translation time so a mid-cycle AFK transition is honored).
#   - Need: arms only while the home needs supervision, as
#     bin/fm-supervision-lib.sh defines it; an idle home exits 0.
#   - Single-flight: Claude does not dedupe async hooks, so exactly one
#     GENERATION owner arms per event epoch: the epoch ledger's monotonic
#     sequence is the claim generation, every firing defers (exit 0) to a live
#     open claim, and a stuck, dead, identity-mismatched, or finished claim is
#     superseded by taking the next generation instead of being unlocked or
#     revoked. No mutex is ever held across arming or output - the owner lock
#     survives only as the micro-mutex serializing individual ledger writes -
#     and a superseded owner goes completely silent: ownership is re-verified
#     before every arm invocation, episode-state mutation, ledger write, and
#     continuation (fm_autoarm_claim_open/fm_autoarm_claim_next in
#     bin/fm-wake-lib.sh own the contract, including the legacy shim for a
#     pre-generation lock).
#   - Foreground arm: the owner runs bin/fm-watch-arm.sh as a tracked child it
#     waits on inside this hook-owned process tree (never a fire-and-forget
#     shell &); Claude owns the process group, so its timeout/session teardown
#     kills arm and watcher together, and the hook TERMs the arm with itself.
#     HUP, TERM, and INT are translated through the ordinary durable failure
#     handoff instead of leaving the generation frozen at arming. Claude does
#     not deliver the exit 2 of a hook it terminated at the configured timeout
#     as a rewake (measured on Claude Code 2.1.278 and 2.1.281,
#     docs/verification/supervision.md), so a park that outlives that timeout
#     records the failure durably without waking an idle primary; nothing here
#     shortens a quiet park, because no-change heartbeats are absorbed without
#     closing the arm.
#     config/detached-home-watcher (docs/configuration.md) changes only this
#     paragraph when its single line is 1: the parked watcher is started once
#     per home, and this hook waits for that park's wake instead of parenting
#     the watcher. Where bin/fm-memcap.sh --mechanism reports cgroup, the park
#     is its own systemd user unit, named from the home so two homes never
#     share one, and ending the session scope leaves that unit. Elsewhere the
#     park uses the detached nohup launch below. A session process-group TERM
#     kills this hook and leaves the park. The file absent, or any other
#     contents, keeps the in-process arm above. The supervision host's path is
#     unchanged either way.
#     The park writes state/.detached-home-watcher.pid as two lines, its pid
#     and fm_pid_identity, after taking state/.detached-home-watcher.claim so
#     two sessions cannot start two parks. --stop-detached stops the per-home
#     unit and signals the recorded pid only when its identity still matches.
#     While state/.lock is not a live
#     harness, an actionable wake is posted once with `t3 thread send` into
#     the confirmed thread in state/.t3-leader-handover.json, after
#     `t3 thread show` proves that thread idle, and never with --wait. A
#     running turn, a failed show or send, or a thread id that read cannot
#     prove is left queued. One outcome line in
#     state/.detached-home-watcher.delivery names which, and that wake id is
#     not posted again. The queue itself is not drained.
#   - Handling successor: Pi, omp, and OpenCode start the next arm before they
#     deliver an actionable wake, so the fleet stays covered while the model
#     handles it. After an actionable close, including an attached peer cycle
#     that ended, this hook starts one successor bin/fm-watch-arm.sh with the
#     closed arm's pid as FM_WATCH_PREDECESSOR_ARM_PID, the same handoff the
#     Pi extension passes for its closed arm child, so the arm starts a
#     handling-successor watcher and links the lifecycle ledger. A child of
#     this hook cannot outlive the exit-2 rewake, so the successor is launched
#     the one way a process survives a Claude hook: nohup, stdio detached, in
#     its own process group (the shape bin/fm-startup-network.sh uses;
#     docs/verification/supervision.md records the survival check). The hook
#     waits for the successor's one status line, adds one banner line when no
#     live watcher was confirmed, and never withholds the wake for it; the
#     next Stop's foreground arm attaches to that live cycle. When the detached
#     home watcher is on and its park is alive, the park's next cycle is this
#     successor: the hook waits for a new live watcher pid and does not launch
#     a second detached arm. A dead park still uses the launch above. The
#     supervision host owns its own successors, so its path is unchanged.
#   - Supervision host: a home that runs it (by default on this Claude
#     primary; docs/configuration.md "Supervision host" owns the gate and its
#     opt-out) runs bin/fm-supervision-host.sh in the arm's place, bound
#     to this generation.
#     To this hook it is an arm that also takes away-posture wakes itself and
#     ends its own park before the hook timeout with a "supervision-host:"
#     line, which is actionable here like a wake line; its rewake banner
#     carries every "supervision-host:" line the host printed, in order, while
#     its wake lines keep the arm's eight-line cap. A "supervision-host stood
#     down:" close exits 0 silently, and a host that died without a close is
#     retried instead of being judged by the healthy-watcher predicate
#     (docs/supervision-host.md). On a home that opted out nothing below
#     changes.
#   - Translation: while supervision is still needed and AFK remains inactive,
#     an actionable arm close (signal:/stale:/check:/heartbeat) prints one
#     rewake banner to stderr and exits 2, which wakes Claude even while idle
#     ("Stop hook feedback"). The irrevocable commit point is the EXIT STATUS:
#     the harness delivers the collected stderr only on exit 2, so an owned
#     terminal commit decides the exit. Markerless outcomes commit with the
#     ledger write; the failure notice additionally requires its marker write.
#     A refused generation exits 0 silently even after printing. A close that
#     reports no actionable reason is benign when a live identity-matched
#     watcher still has a fresh beacon.
#   - Failure handling: a typed failure is rechecked against the same live,
#     fresh watcher predicate and retried a bounded number of times in this
#     hook. Only an exhausted failure with no verified watcher emits one
#     last-resort notice per failure episode; later consecutive failures still
#     exit 2 to guarantee the next Stop-owned retry without repeating notice,
#     until the synchronous guard has consumed its attended fail-open.
#
# The epoch ledger state/.claude-autoarm-epoch records the latest claim
# generation and outcome, and binds rewake outcomes to the session-lock pid and
# watcher recovery generation, so the synchronous Stop guard
# (bin/fm-turnend-guard.sh --claude) can allow a stop whose recovery this hook
# already owns, instead of forcing a duplicate continuation for the same event
# epoch. The failure marker
# state/.claude-autoarm-failure-notified deduplicates the last-resort notice,
# and state/.claude-autoarm-failure-alarmed bounds the attended fail-open and
# suppresses any later automatic continuation in that unresolved episode.
#
# In hook mode it never blocks the Stop decision itself or prints to stdout:
# exit 0 is silent, and exit 2 carries the rewake banner on stderr.
# On any uncertainty such as unresolvable ancestry, malformed lock state, or
# lock contention, it exits 0 and leaves continuity to the synchronous guard and
# the model.
#
# The Stop hook passes no arguments. -h or --help prints usage and an unknown
# argument is refused, both before anything is sourced, read, or armed.
# --detached-park and --stop-detached are internal: the hook launches the
# first, and bin/fm-watch-arm.sh --stop launches the second. Neither is a
# manual arm. A park started from a model's tool call would be owned by that
# short-lived process and leave supervision down once it exits.
set -u
DETACHED_PARK=0
STOP_DETACHED=0

usage() {
  cat <<'EOF'
Usage: fm-claude-stop-autoarm.sh

Claude Stop hook registered in .claude/settings.json; not for manual use.
It reads the Stop payload on stdin and, in a primary home that needs
supervision, arms the watcher or supervision host for this session.
Exit 0 is silent; exit 2 carries a rewake banner on stderr.
EOF
}

if [ "$#" -gt 0 ]; then
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --detached-park) [ "$#" -eq 1 ] || { echo "error: --detached-park takes no arguments" >&2; exit 2; }; DETACHED_PARK=1 ;;
    --stop-detached) [ "$#" -eq 1 ] || { echo "error: --stop-detached takes no arguments" >&2; exit 2; }; STOP_DETACHED=1 ;;
    *) echo "error: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
fi

# Resolve this script's directory without forking `dirname` on the common
# path: Claude always invokes hooks with the absolute
# "$CLAUDE_PROJECT_DIR"/bin/... path, so a leading "/" lets a pure parameter
# expansion stand in for it. A relative invocation (manual runs, tests) falls
# back to the original dirname-based resolution unchanged.
case "${BASH_SOURCE[0]}" in
  /*) _SRC_DIR=${BASH_SOURCE[0]%/*}; [ -n "$_SRC_DIR" ] || _SRC_DIR=/ ;;
  *) _SRC_DIR=$(dirname "${BASH_SOURCE[0]}") ;;
esac
SCRIPT_DIR="$(cd "$_SRC_DIR" && pwd)"
unset _SRC_DIR
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
# shellcheck source=bin/fm-secondmate-park-lib.sh
. "$SCRIPT_DIR/fm-secondmate-park-lib.sh"
# --stop-detached must still reach a parked secondmate, or its watcher outlives
# the home. Every other entry, including --detached-park, stays inert there.
if [ "$STOP_DETACHED" -eq 0 ] && fm_secondmate_home_parked "$FM_HOME"; then exit 0; fi
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
OWNER_LOCK="$STATE/.claude-autoarm.lock"
FAILURE_NOTICE="$STATE/.claude-autoarm-failure-notified"
FAILURE_ALARM="$STATE/.claude-autoarm-failure-alarmed"
AUTOARM_ATTEMPTS=${FM_CLAUDE_AUTOARM_ATTEMPTS:-2}
case "$AUTOARM_ATTEMPTS" in
  1|2|3) : ;;
  *) AUTOARM_ATTEMPTS=2 ;;
esac

# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
# shellcheck source=bin/fm-supervision-lib.sh
. "$SCRIPT_DIR/fm-supervision-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-hook-host-lib.sh
. "$SCRIPT_DIR/fm-hook-host-lib.sh"
# shellcheck source=bin/fm-supervision-engine-lib.sh
. "$SCRIPT_DIR/fm-supervision-engine-lib.sh"

# fm-watch.sh touches the liveness beacon once per cycle, immediately before
# its terminal wait, so a healthy watcher's beacon can legitimately age up to
# FM_POLL seconds between touches (docs/turnend-guard.md "Guard grace and the
# poll cadence"). fm_poll_derived_grace (bin/fm-wake-lib.sh) is the single
# owner of that max(300, poll+60) derivation.
GRACE=${FM_GUARD_GRACE:-$(fm_poll_derived_grace)}

# --- detached home watcher ----------------------------------------------------
# The switch, the pid file, and gap delivery are owned here. docs/configuration.md
# owns the file schema. bin/fm-watch-arm.sh --stop is the home shutdown path:
# it calls --stop-detached before the watcher stop so the park cannot restart it.
# The park polls with sleep rather than fm_poll_wait. That wait defers signals
# for the hook's traps, and this loop has its own TERM trap.

detached_home_watcher_enabled() {
  local file=$CONFIG/detached-home-watcher line n=0
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    if [ "$n" -eq 1 ]; then
      [ "$line" = 1 ] || return 1
    else
      case "$line" in
        *[![:space:]]*) return 1 ;;
      esac
    fi
  done < "$file"
  [ "$n" -ge 1 ]
}

detached_park_read() {
  local file=$STATE/.detached-home-watcher.pid
  DETACHED_PARK_PID=
  DETACHED_PARK_IDENTITY=
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  {
    IFS= read -r DETACHED_PARK_PID || return 1
    IFS= read -r DETACHED_PARK_IDENTITY || return 1
  } < "$file"
  case "$DETACHED_PARK_PID" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ -n "$DETACHED_PARK_IDENTITY" ]
}

detached_park_process_alive() {
  local current
  detached_park_read || return 1
  fm_pid_alive "$DETACHED_PARK_PID" || return 1
  current=$(fm_pid_identity "$DETACHED_PARK_PID" 2>/dev/null) || return 1
  [ "$current" = "$DETACHED_PARK_IDENTITY" ]
}

detached_park_still_self() {
  detached_park_process_alive || return 1
  [ "$DETACHED_PARK_PID" = "$$" ]
}

detached_stop_live_watcher() {
  local lock_pid i
  fm_read_file_to lock_pid "$STATE/.watch.lock/pid" || return 0
  fm_watcher_lock_matches_pid "$STATE" "$SCRIPT_DIR/fm-watch.sh" "$lock_pid" "$FM_HOME" || return 0
  kill -TERM "$lock_pid" 2>/dev/null || true
  i=0
  while [ "$i" -lt 50 ] && fm_pid_alive "$lock_pid"; do
    sleep 0.1
    i=$((i + 1))
  done
}

detached_park_clear_self_record() {
  if [ -L "$STATE/.detached-home-watcher.pid" ]; then
    rm -f "$STATE/.detached-home-watcher.pid"
    return 0
  fi
  detached_park_read || { rm -f "$STATE/.detached-home-watcher.pid"; return 0; }
  if [ "$DETACHED_PARK_PID" = "$$" ]; then
    rm -f "$STATE/.detached-home-watcher.pid"
  fi
}

detached_park_finish() {
  if [ -n "${DETACHED_PARK_ARM_PID:-}" ] && fm_pid_alive "$DETACHED_PARK_ARM_PID"; then
    kill -TERM "$DETACHED_PARK_ARM_PID" 2>/dev/null || true
    wait "$DETACHED_PARK_ARM_PID" 2>/dev/null || true
  fi
  DETACHED_PARK_ARM_PID=
  detached_stop_live_watcher
  detached_park_clear_self_record
}

# shellcheck disable=SC2329 # Invoked indirectly by the park's signal trap.
detached_park_on_signal() {
  DETACHED_PARK_STOP=1
  if [ -n "${DETACHED_PARK_ARM_PID:-}" ] && fm_pid_alive "$DETACHED_PARK_ARM_PID"; then
    kill -TERM "$DETACHED_PARK_ARM_PID" 2>/dev/null || true
  fi
}

detached_stop_recorded_park() {
  local pid identity current i unit
  if command -v systemctl >/dev/null 2>&1 && unit=$(detached_park_unit); then
    systemctl --user stop "$unit" >/dev/null 2>&1 || true
  fi
  if [ -L "$STATE/.detached-home-watcher.pid" ]; then
    rm -f "$STATE/.detached-home-watcher.pid"
    return 0
  fi
  if ! detached_park_read; then
    rm -f "$STATE/.detached-home-watcher.pid"
    return 0
  fi
  pid=$DETACHED_PARK_PID
  identity=$DETACHED_PARK_IDENTITY
  if ! fm_pid_alive "$pid"; then
    rm -f "$STATE/.detached-home-watcher.pid"
    return 0
  fi
  current=$(fm_pid_identity "$pid" 2>/dev/null || true)
  if [ "$current" != "$identity" ]; then
    rm -f "$STATE/.detached-home-watcher.pid"
    return 0
  fi
  kill -TERM "$pid" 2>/dev/null || true
  i=0
  while [ "$i" -lt 50 ] && fm_pid_alive "$pid"; do
    sleep 0.1
    i=$((i + 1))
  done
  if fm_pid_alive "$pid"; then
    current=$(fm_pid_identity "$pid" 2>/dev/null || true)
    if [ "$current" = "$identity" ]; then
      return 1
    fi
  fi
  rm -f "$STATE/.detached-home-watcher.pid"
  return 0
}

stand_down_detached_park() {
  if [ -e "$STATE/.detached-home-watcher.pid" ] || [ -L "$STATE/.detached-home-watcher.pid" ]; then
    "$SCRIPT_DIR/fm-watch-arm.sh" --stop >/dev/null 2>&1 || true
  else
    detached_stop_recorded_park >/dev/null 2>&1 || true
  fi
}

detached_gap_record() {  # <id> <outcome>
  printf 'id=%s outcome=%s\n' "$1" "$2" >> "$STATE/.detached-home-watcher.delivery"
}

detached_gap_mark_posted() {  # <id>
  printf '%s\n' "$1" >> "$STATE/.detached-home-watcher.posted"
}

detached_gap_already_posted() {  # <id>
  local line
  [ -f "$STATE/.detached-home-watcher.posted" ] || return 1
  while IFS= read -r line; do
    [ "$line" = "$1" ] && return 0
  done < "$STATE/.detached-home-watcher.posted"
  return 1
}

detached_gap_claude_alive() {
  local lock_pid
  fm_read_file_to lock_pid "$STATE/.lock" || return 1
  fm_harness_pid_alive "$lock_pid"
}

detached_gap_thread() {
  local record=$STATE/.t3-leader-handover.json home
  GAP_BINARY=
  GAP_BASE=
  GAP_THREAD=
  [ -f "$record" ] && [ ! -L "$record" ] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  home=$(cd "$FM_HOME" && pwd -P) || return 1
  GAP_THREAD=$(jq -er --arg home "$home" '
    select(.version == 1 and .phase == "confirmed" and .destination == "t3" and .home == $home
      and (.threadId | type == "string" and length > 0)
      and (.binary | type == "string" and length > 0)
      and (.base | type == "string" and length > 0))
    | .threadId' "$record" 2>/dev/null) || return 1
  [ -n "$GAP_THREAD" ] && [ "$GAP_THREAD" != null ] || return 1
  GAP_BINARY=$(jq -er '.binary' "$record" 2>/dev/null) || return 1
  GAP_BASE=$(jq -er '.base' "$record" 2>/dev/null) || return 1
  [ -x "$GAP_BINARY" ] && [ ! -L "$GAP_BINARY" ] && [ -d "$GAP_BASE" ] && [ ! -L "$GAP_BASE" ]
}

detached_gap_show_state() {  # <json>
  printf '%s' "$1" | jq -er '
    if (.thread.activeRunId | type) == "string" or (.thread.pendingRequestCount // 0) > 0 then "busy"
    elif .thread.activeRunId == null and ((.thread.pendingRequestCount // 0) == 0)
      and (.thread.status as $s | ["completed","idle","interrupted","failed","cancelled","rolled_back"] | index($s)) != null then "idle"
    else "unknown" end' 2>/dev/null
}

detached_gap_deliver() {  # <id> <reason-file>
  local id=$1 reason=$2 show state msg
  if detached_gap_claude_alive; then
    detached_gap_record "$id" claude-alive
    return 0
  fi
  if detached_gap_already_posted "$id"; then
    detached_gap_record "$id" already-posted
    return 0
  fi
  if ! detached_gap_thread; then
    detached_gap_record "$id" thread-unknown
    detached_gap_mark_posted "$id"
    return 0
  fi
  if ! show=$("$GAP_BINARY" thread show "$GAP_THREAD" --base-dir "$GAP_BASE" --json 2>/dev/null); then
    detached_gap_record "$id" show-failed
    detached_gap_mark_posted "$id"
    return 0
  fi
  state=$(detached_gap_show_state "$show" || true)
  case "$state" in
    busy)
      detached_gap_record "$id" turn-running
      detached_gap_mark_posted "$id"
      return 0
      ;;
    idle) ;;
    *)
      detached_gap_record "$id" show-failed
      detached_gap_mark_posted "$id"
      return 0
      ;;
  esac
  msg=$(
    printf '%s\n' 'firstmate watcher wake - one supervision event needs a handling turn now.'
    cat "$reason"
    printf '%s\n' 'Run bin/fm-wake-drain.sh first, handle the wake, then run its exact WAKE_ACK_REQUIRED --ack-through command.'
  )
  if ! printf '%s\n' "$msg" | "$GAP_BINARY" thread send "$GAP_THREAD" - --base-dir "$GAP_BASE" >/dev/null 2>&1; then
    detached_gap_record "$id" send-failed
    detached_gap_mark_posted "$id"
    return 0
  fi
  detached_gap_record "$id" sent
  detached_gap_mark_posted "$id"
}

detached_output_actionable() {  # <file>
  grep -Eq '^(signal:|stale:|check:|heartbeat($|:))' "$1" 2>/dev/null
}

detached_publish_wake() {  # <arm-output>
  local out=$1 reason_tmp hook_seq queue_seq id
  reason_tmp=$(mktemp "$STATE/.detached-home-watcher.reason.XXXXXX") || return 1
  grep -E '^(signal:|stale:|check:|heartbeat($|:))' "$out" 2>/dev/null | head -8 > "$reason_tmp" || true
  mv -f "$reason_tmp" "$STATE/.detached-home-watcher.wake-reason"
  hook_seq=0
  fm_read_file_to hook_seq "$STATE/.detached-home-watcher.wake-seq" || hook_seq=0
  case "$hook_seq" in ''|*[!0-9]*) hook_seq=0 ;; esac
  hook_seq=$((hook_seq + 1))
  printf '%s\n' "$hook_seq" > "$STATE/.detached-home-watcher.wake-seq"
  queue_seq=
  fm_read_file_to queue_seq "$STATE/.wake-queue.seq" || queue_seq=
  case "$queue_seq" in
    ''|*[!0-9]*) id=park-$hook_seq ;;
    *) id=queue-$queue_seq ;;
  esac
  detached_gap_deliver "$id" "$STATE/.detached-home-watcher.wake-reason"
}

wait_detached_park_alive() {  # <seconds>
  local seconds=$1 now deadline
  fm_epoch_seconds_to now
  deadline=$((now + seconds))
  while :; do
    detached_park_process_alive && return 0
    fm_epoch_seconds_to now
    [ "$now" -ge "$deadline" ] && return 1
    sleep 0.2
  done
}

# fm-memcap.sh owns the probe. cgroup means a user scope actually started.
detached_park_systemd_user_works() {
  local mechanism
  mechanism=$("$SCRIPT_DIR/fm-memcap.sh" --mechanism 2>/dev/null) || return 1
  [ "$mechanism" = cgroup ]
}

# Stable across launches, distinct across homes. The token is a hash of the
# canonical home path, so the unit name never embeds the path itself.
detached_park_unit() {
  local home token
  home=$(cd "$FM_HOME" && pwd -P) || return 1
  if command -v sha256sum >/dev/null 2>&1; then
    token=$(printf '%s' "$home" | sha256sum)
  elif command -v shasum >/dev/null 2>&1; then
    token=$(printf '%s' "$home" | shasum -a 256)
  else
    token=$(printf '%s' "$home" | cksum)
  fi
  token=${token%%[[:space:]]*}
  case "$token" in
    ''|*[!0-9A-Fa-f]*) return 1 ;;
  esac
  printf 'fm-detached-park-%s\n' "$token"
}

detached_park_prepare_log() {
  if [ -L "$STATE/.detached-home-watcher.log" ]; then
    rm -f "$STATE/.detached-home-watcher.log"
  fi
}

# The unit does not inherit the hook's environment. Always pass the home,
# HOME, and PATH. Also pass FM_* variables and XDG_RUNTIME_DIR when this
# hook already has them, so the arm sees the same supervision settings it
# saw from the previous detached launch.
detached_park_env_flags() {  # <array-name>
  local -n _env=$1
  local name value seen_home=0 seen_path=0 seen_user_home=0
  while IFS= read -r name; do
    case "$name" in
      FM_*|HOME|PATH|XDG_RUNTIME_DIR) ;;
      *) continue ;;
    esac
    value=${!name-}
    [ -n "$value" ] || continue
    case "$name" in
      FM_HOME) seen_home=1 ;;
      PATH) seen_path=1 ;;
      HOME) seen_user_home=1 ;;
    esac
    _env+=("--setenv=${name}=${value}")
  done < <(compgen -e)
  [ "$seen_home" -eq 1 ] || _env+=("--setenv=FM_HOME=$FM_HOME")
  [ "$seen_path" -eq 1 ] || _env+=("--setenv=PATH=$PATH")
  if [ "$seen_user_home" -eq 0 ] && [ -n "${HOME:-}" ]; then
    _env+=("--setenv=HOME=$HOME")
  fi
}

detached_park_launch_nohup() {
  local monitor_was_on=0 launched claim
  claim=$STATE/.detached-home-watcher.claim
  detached_park_prepare_log
  case $- in *m*) monitor_was_on=1 ;; esac
  set -m 2>/dev/null || true
  nohup "$SCRIPT_DIR/fm-claude-stop-autoarm.sh" --detached-park >>"$STATE/.detached-home-watcher.log" 2>&1 </dev/null &
  launched=$!
  [ "$monitor_was_on" -eq 1 ] || set +m 2>/dev/null || true
  printf '%s\n' "$launched" > "$claim/starter" 2>/dev/null || true
  if wait_detached_park_alive 5; then
    return 0
  fi
  kill -TERM "$launched" 2>/dev/null || true
  return 1
}

detached_park_launch_systemd() {
  local unit log claim working_directory name value
  local FM_HOME=$FM_HOME FM_ROOT_OVERRIDE=${FM_ROOT_OVERRIDE:-}
  local FM_STATE_OVERRIDE=${FM_STATE_OVERRIDE:-} FM_CONFIG_OVERRIDE=${FM_CONFIG_OVERRIDE:-}
  local -a cmd
  working_directory=$(pwd -P) || return 1
  for name in FM_HOME FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE; do
    value=${!name}
    [ -n "$value" ] || continue
    case "$value" in
      /*) ;;
      *) printf -v "$name" '%s/%s' "$working_directory" "$value" ;;
    esac
    export "${name?}"
  done
  claim=$STATE/.detached-home-watcher.claim
  unit=$(detached_park_unit) || return 1
  log=$(CDPATH='' cd -- "$STATE" && pwd -P) || return 1
  log=${log%/}/.detached-home-watcher.log
  detached_park_prepare_log
  : >>"$log" || return 1
  if systemctl --user is-active --quiet "$unit"; then
    if wait_detached_park_alive 5; then
      return 0
    fi
    # Our unit is up, but it never published a live park record. Stop that
    # unit and start it again. This name is per home, so a hand-started unit
    # under another name is not this one.
    systemctl --user stop "$unit" >/dev/null 2>&1 || true
  fi
  cmd=(systemd-run --user --collect --unit="$unit" --expand-environment=no
    -p Restart=on-failure
    -p RestartSec=1
    -p TimeoutStopSec=5
    -p "WorkingDirectory=$working_directory"
    -p "StandardOutput=append:$log"
    -p "StandardError=append:$log")
  detached_park_env_flags cmd
  cmd+=(-- "$SCRIPT_DIR/fm-claude-stop-autoarm.sh" --detached-park)
  if ! "${cmd[@]}" >>"$log" 2>&1; then
    if wait_detached_park_alive 5; then
      return 0
    fi
    return 1
  fi
  printf '%s\n' "$$" > "$claim/starter" 2>/dev/null || true
  if wait_detached_park_alive 5; then
    return 0
  fi
  systemctl --user stop "$unit" >/dev/null 2>&1 || true
  return 1
}

ensure_detached_park() {
  local claim starter now deadline use_systemd=0 rc=0
  if detached_park_process_alive; then
    return 0
  fi
  if [ -e "$STATE/.detached-home-watcher.pid" ] || [ -L "$STATE/.detached-home-watcher.pid" ]; then
    if ! detached_park_process_alive; then
      rm -f "$STATE/.detached-home-watcher.pid"
    fi
  fi
  if detached_park_systemd_user_works; then
    use_systemd=1
  fi
  claim=$STATE/.detached-home-watcher.claim
  if [ -d "$claim" ] || [ -L "$claim" ]; then
    starter=
    fm_read_file_to starter "$claim/starter" || starter=
    fm_epoch_seconds_to now
    deadline=$((now + 5))
    while :; do
      detached_park_process_alive && return 0
      if [ -n "$starter" ] && ! fm_pid_alive "$starter"; then
        break
      fi
      fm_epoch_seconds_to now
      [ "$now" -ge "$deadline" ] && return 1
      sleep 0.2
    done
    detached_park_process_alive && return 0
    rm -rf "$claim"
  fi
  if ! mkdir "$claim" 2>/dev/null; then
    wait_detached_park_alive 5
    return $?
  fi
  if detached_park_process_alive; then
    rm -rf "$claim"
    return 0
  fi
  printf '%s\n' "$$" > "$claim/starter"
  if [ "$use_systemd" -eq 1 ]; then
    detached_park_launch_systemd || rc=1
  else
    detached_park_launch_nohup || rc=1
  fi
  if [ "$rc" -ne 0 ]; then
    rm -rf "$claim"
    return 1
  fi
  return 0
}

wait_detached_watcher() {  # <deadline-epoch>
  local deadline=$1 now
  while :; do
    if [ -e "$STATE/.afk" ]; then
      return 1
    fi
    if fm_watcher_healthy "$STATE" "$SCRIPT_DIR/fm-watch.sh" "$GRACE" "$FM_HOME"; then
      return 0
    fi
    detached_park_process_alive || return 1
    fm_epoch_seconds_to now
    [ "$now" -ge "$deadline" ] && return 1
    fm_poll_wait 0.2
  done
}

run_detached_park_wait() {  # <output file, or empty>
  local out=$1 budget now deadline snap cur
  if ! ensure_detached_park; then
    [ -z "$out" ] || printf 'watcher: FAILED - detached home watcher exited\n' > "$out"
    return 1
  fi
  budget=$(fm_arm_confirm_budget "${FM_ARM_CONFIRM_TIMEOUT:-30}")
  case "$budget" in ''|*[!0-9]*) budget=30 ;; esac
  fm_epoch_seconds_to now
  deadline=$((now + budget + 2))
  DETACHED_WATCHER_PID=
  if ! wait_detached_watcher "$deadline"; then
    if [ -e "$STATE/.afk" ]; then
      return 0
    fi
    [ -z "$out" ] || printf 'watcher: FAILED - detached home watcher exited\n' > "$out"
    return 1
  fi
  DETACHED_WATCHER_PID=$FM_WATCHER_HEALTHY_PID
  snap=0
  fm_read_file_to snap "$STATE/.detached-home-watcher.wake-seq" || snap=0
  case "$snap" in ''|*[!0-9]*) snap=0 ;; esac
  while :; do
    if [ -e "$STATE/.afk" ]; then
      return 0
    fi
    if ! detached_park_process_alive; then
      [ -z "$out" ] || printf 'watcher: FAILED - detached home watcher exited\n' > "$out"
      return 1
    fi
    cur=0
    fm_read_file_to cur "$STATE/.detached-home-watcher.wake-seq" || cur=0
    case "$cur" in ''|*[!0-9]*) cur=0 ;; esac
    if [ "$cur" != "$snap" ] && [ -s "$STATE/.detached-home-watcher.wake-reason" ]; then
      if [ -n "$out" ]; then
        cp "$STATE/.detached-home-watcher.wake-reason" "$out"
      fi
      return 0
    fi
    fm_poll_wait 0.2
  done
}

wait_detached_park_successor() {
  local budget now deadline pid
  budget=$(fm_arm_confirm_budget "${FM_ARM_CONFIRM_TIMEOUT:-30}")
  case "$budget" in ''|*[!0-9]*) budget=30 ;; esac
  fm_epoch_seconds_to now
  deadline=$((now + budget + 2))
  while :; do
    if fm_watcher_healthy "$STATE" "$SCRIPT_DIR/fm-watch.sh" "$GRACE" "$FM_HOME"; then
      pid=$FM_WATCHER_HEALTHY_PID
      if [ -n "$pid" ] && [ "$pid" != "${DETACHED_WATCHER_PID:-}" ]; then
        return 0
      fi
    fi
    detached_park_process_alive || break
    fm_epoch_seconds_to now
    [ "$now" -ge "$deadline" ] && break
    fm_poll_wait 0.2
  done
  SUCCESSOR_FAILURE='The detached home watcher did not confirm the next cycle; this handling turn runs uncovered until the next turn end re-arms.'
  return 1
}

detached_park_external_stop() {
  [ "${DETACHED_PARK_STOP:-0}" -eq 1 ] && return 0
  [ -e "$STATE/.afk" ] && return 0
  detached_home_watcher_enabled || return 0
  fm_supervision_host_enabled "$CONFIG" claude && return 0
  fm_supervision_needed "$STATE" "$GRACE" || return 0
  return 1
}

detached_park_main() {
  local out closed predecessor='' identity tmp
  DETACHED_PARK_STOP=0
  DETACHED_PARK_ARM_PID=
  trap detached_park_on_signal TERM INT HUP
  fm_primary_scope_matches "$FM_ROOT" "$STATE" || exit 0
  fm_secondmate_home_parked "$FM_HOME" && exit 0
  detached_home_watcher_enabled || exit 0
  fm_supervision_host_enabled "$CONFIG" claude && exit 0
  identity=$(fm_pid_identity "$$") || exit 1
  tmp=$(mktemp "$STATE/.detached-home-watcher.pid.XXXXXX") || exit 1
  printf '%s\n%s\n' "$$" "$identity" > "$tmp" || { rm -f "$tmp"; exit 1; }
  mv -f "$tmp" "$STATE/.detached-home-watcher.pid"
  rm -rf "$STATE/.detached-home-watcher.claim"
  while :; do
    if detached_park_external_stop || ! detached_park_still_self; then
      if detached_park_external_stop; then
        detached_park_finish
      fi
      exit 0
    fi
    out=$(mktemp "$STATE/.detached-home-watcher.arm.XXXXXX") || { sleep 1; continue; }
    if [ -n "$predecessor" ]; then
      FM_WATCH_PREDECESSOR_ARM_PID=$predecessor FM_GUARD_GRACE="$GRACE" \
        "$SCRIPT_DIR/fm-watch-arm.sh" >"$out" 2>&1 &
    else
      FM_GUARD_GRACE="$GRACE" \
        "$SCRIPT_DIR/fm-watch-arm.sh" >"$out" 2>&1 &
    fi
    DETACHED_PARK_ARM_PID=$!
    while fm_pid_alive "$DETACHED_PARK_ARM_PID"; do
      if detached_park_external_stop || ! detached_park_still_self; then
        if detached_park_external_stop; then
          kill -TERM "$DETACHED_PARK_ARM_PID" 2>/dev/null || true
          wait "$DETACHED_PARK_ARM_PID" 2>/dev/null || true
          DETACHED_PARK_ARM_PID=
          rm -f "$out"
          detached_park_finish
        else
          rm -f "$out"
        fi
        exit 0
      fi
      sleep 0.2
    done
    closed=$DETACHED_PARK_ARM_PID
    wait "$closed" 2>/dev/null || true
    DETACHED_PARK_ARM_PID=
    if detached_output_actionable "$out"; then
      detached_publish_wake "$out" || true
      predecessor=$closed
      rm -f "$out"
      continue
    fi
    rm -f "$out"
    sleep 1
  done
}

if [ "$STOP_DETACHED" -eq 1 ]; then
  detached_stop_recorded_park
  exit $?
fi
if [ "$DETACHED_PARK" -eq 1 ]; then
  detached_park_main
  exit $?
fi

# Consume the Stop payload once. The decisions below are state-based; the
# payload is read so a slow writer can never wedge on a full pipe, and its host
# is inspected before anything else runs. Builtin-only slurp avoids the fork
# `cat` would cost on every Stop. Trailing-newline handling differs from
# $(cat) (read keeps them, command substitution would strip them), which is
# immaterial here - PAYLOAD is only ever handed to jq, which ignores trailing
# whitespace.
PAYLOAD=''
IFS= read -r -d '' PAYLOAD || true

# Cursor loads the tracked Claude settings too. Cursor has no asyncRewake, so if
# a future Cursor build starts firing the Claude-shaped Stop entry, this arm
# would run SYNCHRONOUSLY inside Cursor's stop step and hold that turn open for
# the declared multi-hour timeout - the exact wedge grok 1.0.0 produced
# (docs/turnend-guard.md "Harness integrations"). Cursor's own park adapter owns
# its turn boundary, so stand down on a Cursor-delivered payload.
fm_hook_payload_is_foreign_host "$PAYLOAD" && exit 0

# pi-code (Pi's Claude-hook compatibility extension) also loads the tracked
# Claude settings and has no asyncRewake, so it awaits every Stop hook and this
# arm would run SYNCHRONOUSLY inside Pi's turn end, holding that turn open for
# the declared multi-hour timeout - the same wedge as Cursor above (issue
# #3343). Pi's own native extensions own Pi supervision, so stand down on a
# pi-code-delivered payload. The signal is again the PAYLOAD, not the
# environment: pi-code stamps every hook payload's transcript_path with Pi's
# own session file under .pi/, which a Claude transcript path never contains.
# Fail direction matches the guard above: no payload, no jq, or no
# transcript_path means the hook RUNS.
if [ -n "$PAYLOAD" ] && command -v jq >/dev/null 2>&1; then
  printf '%s' "$PAYLOAD" | jq -e '(.transcript_path // "") | type == "string" and contains("/.pi/")' >/dev/null 2>&1 && exit 0
fi

# --- scope: genuine primary checkout only -----------------------------------
fm_primary_scope_matches "$FM_ROOT" "$STATE" || exit 0

# --- identity: only the lock-owning session's hooks may arm ------------------
# A prior session may have died after leaving its numeric harness pid in .lock.
# Use the shared liveness predicate to recognize only that stale-owner case.
# Defer the mutating claim until after the unchanged AFK and need gates, so an
# idle or away home remains byte-for-byte inert. Missing or malformed locks are
# uncertainty rather than stale-owner evidence and remain inert.
RECOVER_SESSION_LOCK=0
if ! fm_session_lock_owned_by_self "$STATE"; then
  LOCK_PID=$(cat "$STATE/.lock" 2>/dev/null || true)
  case "$LOCK_PID" in
    ''|*[!0-9]*) exit 0 ;;
  esac
  fm_harness_pid_alive "$LOCK_PID" && exit 0
  RECOVER_SESSION_LOCK=1
fi

# --- AFK: the away daemon owns the watcher and triage; never rewake ----------
if [ -e "$STATE/.afk" ]; then
  stand_down_detached_park
  exit 0
fi

# --- need: whatever bin/fm-supervision-lib.sh counts as supervision need ------
need_supervision() {
  fm_supervision_needed "$STATE" "$GRACE"
}
if ! need_supervision; then
  stand_down_detached_park
  exit 0
fi

# --- stale session-lock recovery ---------------------------------------------
# Delegate the claim to fm-lock.sh so its live-owner refusal and write semantics
# remain the single acquisition owner, then re-verify current-session identity
# before touching any auto-arm state.
if [ "$RECOVER_SESSION_LOCK" -eq 1 ]; then
  "$SCRIPT_DIR/fm-lock.sh" >/dev/null 2>&1 || exit 0
  fm_session_lock_owned_by_self "$STATE" || exit 0
fi

# --- single-flight generation claim --------------------------------------------
# Claude runs one background process per firing with no dedupe. Exactly one
# generation owner arms and translates per event epoch: every firing defers to
# a live open claim, and a stuck, dead, identity-mismatched, or finished claim
# is superseded by taking the next generation (fm_autoarm_claim_open and
# fm_autoarm_claim_next in bin/fm-wake-lib.sh own the contract). No mutex is
# held past this point. A micro-mutex contention with a bare hold is another
# participant's short ledger section and the next Stop firing simply retries,
# while a role-carrying hold is a legacy lock-holding claim from a
# pre-generation build (or the guard's own terminal-check), which the legacy
# shim defers to while genuinely deciding and reclaims once when proven
# abandoned.
fm_autoarm_claim_open "$STATE" "$GRACE" && exit 0
fm_autoarm_claim_next "$STATE" "$GRACE"
CLAIM_RC=$?
if [ "$CLAIM_RC" -ne 0 ]; then
  [ "$CLAIM_RC" -eq 2 ] && exit 0
  ROLE=$(fm_lock_role "$OWNER_LOCK" 2>/dev/null || true)
  [ -n "$ROLE" ] || exit 0
  fm_autoarm_release_abandoned "$STATE" "$GRACE" || exit 0
  fm_autoarm_claim_next "$STATE" "$GRACE" || exit 0
fi
MY_GEN=$FM_AUTOARM_MY_GEN
[ -n "$MY_GEN" ] || exit 0

# Commit <outcome> (optionally with the once-per-episode notice marker) for
# this generation. Success means this generation's translation WINS and the
# caller exits 2 unconditionally. Markerless outcomes commit with the owned
# ledger write; a notice wins only when its following marker write succeeds in
# the same hold. Failure means refused or unverifiable: the caller goes silent
# (cleanup, exit 0) - the harness discards the collected stderr on exit 0, so
# even an already-printed banner is never delivered by a losing generation.
autoarm_commit() {  # <outcome> [marker-file]
  local outcome=$1 marker=${2:-} session_pid recovery
  if [ "$outcome" = rewake ]; then
    fm_session_lock_owned_by_self "$STATE" || return 2
    session_pid=$(sed -n '1p' "$STATE/.lock" 2>/dev/null || true)
    fm_recovery_marker_snapshot "$STATE/.watcher-down" || return 2
    case "$FM_RECOVERY_MARKER_TOKEN" in
      pending:downtime:*|announced:downtime:*) recovery=${FM_RECOVERY_MARKER_TOKEN##*:} ;;
      *) return 2 ;;
    esac
    fm_autoarm_write_owned "$STATE" "$MY_GEN" "$outcome" "$marker" "$session_pid" "$recovery"
  elif [ -n "$marker" ]; then
    fm_autoarm_write_owned "$STATE" "$MY_GEN" "$outcome" "$marker"
  else
    fm_autoarm_write_owned "$STATE" "$MY_GEN" "$outcome"
  fi
}

# Best-effort ownership-checked record for exit-0 paths, where supersession
# changes nothing about the action taken.
autoarm_record() {  # <outcome>
  fm_autoarm_write_owned "$STATE" "$MY_GEN" "$1" >/dev/null 2>&1 || true
}

# Claude terminates the complete async-hook process tree when the configured
# hook timeout expires. The arm is intentionally allowed to follow a healthy
# watcher until its next wake, so that wait cannot be shortened without adding
# artificial turns. Translate a host interruption through the ordinary durable
# failure protocol instead: the winning generation records a terminal outcome,
# creates the episode marker, and exits 2 so Claude delivers a recovery turn -
# except after Claude's own timeout kill, whose exit 2 is dropped (header).
# A superseded generation remains silent, and an episode whose attended
# fail-open was already consumed must not restart automatic continuation.
# shellcheck disable=SC2329 # Invoked indirectly by the signal traps below.
handle_autoarm_signal() {
  local signal=$1
  trap - HUP TERM INT
  if [ -n "${ARM_PID:-}" ]; then
    kill -TERM "$ARM_PID" 2>/dev/null || true
    wait "$ARM_PID" 2>/dev/null || true
  fi
  [ -z "${OUT:-}" ] || rm -f "$OUT" 2>/dev/null || true
  if [ -e "$FAILURE_ALARM" ]; then
    autoarm_record failed-suppressed
    exit 0
  fi
  if [ ! -e "$FAILURE_NOTICE" ]; then
    printf 'firstmate watcher auto-arm INTERRUPTED by %s - the Stop-owned automatic supervision mechanism did not reach a terminal watcher outcome.\n' "$signal" >&2
    printf 'Do not launch a manual background arm from this notice; investigate the automatic Stop hook and watcher startup before ending blind.\n' >&2
    autoarm_commit failed "$FAILURE_NOTICE" && exit 2
    exit 0
  fi
  autoarm_commit failed-suppressed && exit 2
  exit 0
}

trap 'fm_poll_wait_signal handle_autoarm_signal HUP' HUP
trap 'fm_poll_wait_signal handle_autoarm_signal TERM' TERM
trap 'fm_poll_wait_signal handle_autoarm_signal INT' INT
# Defer durable signal cleanup until a timed poll read has returned.

# X mode cadence: source the generated config so an X instance polls at its
# 30s cadence (fm-bootstrap.sh x_mode_setup contract).
# shellcheck source=/dev/null
[ -f "$CONFIG/x-mode.env" ] && . "$CONFIG/x-mode.env"

# --- foreground the real arm wrapper ------------------------------------------
# The arm is a tracked child this hook waits on, never a fire-and-forget shell
# & whose child would be reaped when the hook returned: this hook process tree
# is the harness-owned lifecycle. The arm forks the watcher as its own tracked
# child exactly as it does for the model-driven background-task path, and
# propagates the wake reason on close. Holding the arm's pid lets the signal
# handler TERM it with the hook and lets the handling successor below name it
# as the predecessor whose cycle just closed.
# Every non-actionable close is checked against the same identity-matched live
# watcher and fresh-beacon predicate used by the turn-end guard before it is
# retried or translated into an operator-visible failure.
ARM_PID=
CLOSED_ARM_PID=
run_arm() {  # <output file, or empty for none>
  # Switch on: do not parent an arm. A follower arm would die with the session
  # and could swallow the wake, and an in-process owner would put the watcher
  # back in the session process group.
  if [ "$HOST_MODE" -eq 0 ] && detached_home_watcher_enabled; then
    ARM_PID=
    CLOSED_ARM_PID=
    run_detached_park_wait "$1" || true
    return
  fi
  if [ -n "$1" ]; then
    FM_GUARD_GRACE="$GRACE" "$SCRIPT_DIR/fm-watch-arm.sh" >"$1" 2>&1 &
  else
    FM_GUARD_GRACE="$GRACE" "$SCRIPT_DIR/fm-watch-arm.sh" >/dev/null 2>&1 &
  fi
  ARM_PID=$!
  wait "$ARM_PID" || true
  CLOSED_ARM_PID=$ARM_PID
  ARM_PID=
}

# --- handling successor --------------------------------------------------------
# Start the next arm before the rewake delivers the wake, as the Pi, omp, and
# OpenCode adapters do from their child-close handlers, so a watcher covers the
# handling turn instead of the home waiting uncovered for the next Stop. The
# successor receives the closed arm's pid as FM_WATCH_PREDECESSOR_ARM_PID; it
# must outlive this hook's exit, so it is detached three ways: nohup, stdio
# away from the hook's pipes, and its own process group. Its one status line
# is awaited within the arm's own confirmation budget plus slack. Sets
# SUCCESSOR_FAILURE to the banner line for an unconfirmed successor.
SUCCESSOR_FAILURE=
start_handling_successor() {  # <closed-arm-pid>
  local out pid deadline budget line now output_line confirmed failed monitor_was_on=0
  # The arm's own pre-lock budget, which grows with the host's run queue, so a
  # loaded machine is not reported as an unconfirmed successor while the arm is
  # still legitimately waiting for its watcher (bin/fm-wake-lib.sh).
  budget=$(fm_arm_confirm_budget "${FM_ARM_CONFIRM_TIMEOUT:-30}")
  case "$budget" in ''|*[!0-9]*) budget=30 ;; esac
  if ! out=$(mktemp "$STATE/.claude-autoarm-successor.XXXXXX"); then
    SUCCESSOR_FAILURE='The handling successor did not confirm a live watcher (its output file could not be created); this handling turn runs uncovered until the next turn end re-arms.'
    return 1
  fi
  case $- in *m*) monitor_was_on=1 ;; esac
  set -m 2>/dev/null || true
  FM_WATCH_PREDECESSOR_ARM_PID=$1 FM_GUARD_GRACE="$GRACE" \
    nohup "$SCRIPT_DIR/fm-watch-arm.sh" >"$out" 2>&1 </dev/null &
  pid=$!
  [ "$monitor_was_on" -eq 1 ] || set +m 2>/dev/null || true
  fm_epoch_seconds_to now
  deadline=$((now + budget + 2))
  while :; do
    confirmed=0 failed=0
    while IFS= read -r output_line || [ -n "$output_line" ]; do
      if [[ $output_line =~ ^watcher:\ (started|attached)\ pid=[0-9]+ ]]; then
        confirmed=1
      fi
      case "$output_line" in 'watcher: FAILED'*) failed=1 ;; esac
    done < "$out"
    if [ "$confirmed" -eq 1 ]; then
      rm -f "$out" 2>/dev/null || true
      return 0
    fi
    [ "$failed" -eq 0 ] || break
    fm_epoch_seconds_to now
    [ "$now" -ge "$deadline" ] && break
    fm_poll_wait 0.2
  done
  line=$(grep '^watcher: FAILED' "$out" 2>/dev/null | head -n 1 || true)
  rm -f "$out" 2>/dev/null || true
  [ -z "$line" ] || line=" ($line)"
  SUCCESSOR_FAILURE="The handling successor pid=$pid did not confirm a live watcher$line; this handling turn runs uncovered until the next turn end re-arms."
  return 1
}

OUT=
ACTIONABLE=0
HEALTHY=0
HOST_MODE=0
HOST_RC=0
ACTIONABLE_RE='^(signal:|stale:|check:|heartbeat($|:))'
# The home gate's owner decides (docs/configuration.md "Supervision host").
if fm_supervision_host_enabled "$CONFIG" claude; then
  HOST_MODE=1
  ACTIONABLE_RE='^(signal:|stale:|check:|heartbeat($|:)|supervision-host:)'
fi
# A leftover park must not keep running once this home is back on the
# in-process arm or the supervision host.
if [ "$HOST_MODE" -eq 1 ] || ! detached_home_watcher_enabled; then
  stand_down_detached_park
fi
attempt=0
while [ "$attempt" -lt "$AUTOARM_ATTEMPTS" ]; do
  # A superseded owner must not start or attach another watcher or mutate any
  # watcher/wake state: re-verify generation ownership before every arm
  # invocation, first attempt and retries alike.
  if ! fm_autoarm_still_owner "$STATE" "$MY_GEN"; then
    [ -z "$OUT" ] || rm -f "$OUT" 2>/dev/null || true
    exit 0
  fi
  attempt=$((attempt + 1))
  OUT=$(mktemp "$STATE/.claude-autoarm-output.XXXXXX") || OUT=
  if [ "$HOST_MODE" -eq 1 ]; then
    HOST_RC=0
    FM_SUPERVISION_HOST_AUTOARM_GEN=$MY_GEN FM_SUPERVISION_HOST_OWNER_PID=$$ \
      FM_SUPERVISION_HOST_PRIMARY=claude FM_GUARD_GRACE="$GRACE" \
      "$SCRIPT_DIR/fm-supervision-host.sh" park >"${OUT:-/dev/null}" 2>&1 || HOST_RC=$?
  else
    run_arm "$OUT"
  fi

  # AFK may have appeared mid-cycle: the daemon owns triage now, so suppress
  # every subsequent classification and handoff.
  if [ -e "$STATE/.afk" ]; then
    stand_down_detached_park
    autoarm_record afk
    [ -z "$OUT" ] || rm -f "$OUT" 2>/dev/null || true
    exit 0
  fi

  ACTIONABLE=0
  if [ -n "$OUT" ]; then
    grep -Eq "$ACTIONABLE_RE" "$OUT" 2>/dev/null && ACTIONABLE=1
  fi
  [ "$ACTIONABLE" -eq 1 ] && break
  if [ "$HOST_MODE" -eq 1 ]; then
    # The host stood down because this session or generation no longer owns
    # supervision: whoever does owns continuity now.
    if [ -n "$OUT" ] && grep -q '^supervision-host stood down:' "$OUT" 2>/dev/null; then
      autoarm_record clean
      rm -f "$OUT" 2>/dev/null || true
      exit 0
    fi
    # A host that died without a close may have left its cycle running with
    # no owner to deliver the close; retrying lets the next host stop what it
    # left and own a fresh cycle, which the healthy-watcher predicate cannot.
    if [ "$HOST_RC" -gt 128 ] || [ -z "$OUT" ] || [ ! -s "$OUT" ]; then
      [ "$attempt" -lt "$AUTOARM_ATTEMPTS" ] || break
      [ -z "$OUT" ] || rm -f "$OUT" 2>/dev/null || true
      OUT=
      continue
    fi
    # A failed hand-back cannot be dismissed just because its successor
    # watcher is healthy: the close is still undelivered.
    [ "$HOST_RC" -eq 0 ] || break
  fi

  # A non-actionable close is benign when another verified watcher already owns
  # this home and is still beating within the shared grace window.
  if fm_watcher_healthy "$STATE" "$SCRIPT_DIR/fm-watch.sh" "$GRACE" "$FM_HOME"; then
    HEALTHY=1
    break
  fi
  [ "$attempt" -lt "$AUTOARM_ATTEMPTS" ] || break
  [ -z "$OUT" ] || rm -f "$OUT" 2>/dev/null || true
  OUT=
done

# The need may have vanished mid-cycle (fleet torn down, X opted out): nothing
# left to supervise, so close quietly instead of waking the model.
if ! need_supervision; then
  stand_down_detached_park
  autoarm_record clean
  [ -z "$OUT" ] || rm -f "$OUT" 2>/dev/null || true
  exit 0
fi

if [ "$HEALTHY" -eq 1 ]; then
  fm_autoarm_reset_owned "$STATE" "$MY_GEN"
  RESET_RC=$?
  if [ "$RESET_RC" -eq 0 ]; then
    autoarm_record clean
    [ -z "$OUT" ] || rm -f "$OUT" 2>/dev/null || true
    exit 0
  fi
  if [ "$RESET_RC" -eq 2 ]; then
    [ -z "$OUT" ] || rm -f "$OUT" 2>/dev/null || true
    exit 0
  fi
  if autoarm_commit failed-suppressed; then
    [ -z "$OUT" ] || rm -f "$OUT" 2>/dev/null || true
    [ -e "$FAILURE_ALARM" ] && exit 0
    exit 2
  fi
  [ -z "$OUT" ] || rm -f "$OUT" 2>/dev/null || true
  exit 0
fi

# After the synchronous guard has consumed the episode's attended fail-open,
# do not create another exit-2 continuation that could defeat it.
if [ -e "$FAILURE_ALARM" ]; then
  autoarm_record failed-suppressed
  [ -z "$OUT" ] || rm -f "$OUT" 2>/dev/null || true
  exit 0
fi

if [ "$ACTIONABLE" -eq 1 ]; then
  # Cheap early-out before composing the banner; the real commit decision is
  # the owned terminal write below.
  if ! fm_autoarm_still_owner "$STATE" "$MY_GEN"; then
    [ -z "$OUT" ] || rm -f "$OUT" 2>/dev/null || true
    exit 0
  fi
  # The host owns its own successors and stops its cycle before handing back.
  if [ "$HOST_MODE" -eq 0 ]; then
    if detached_home_watcher_enabled && detached_park_process_alive; then
      wait_detached_park_successor || true
    else
      start_handling_successor "$CLOSED_ARM_PID" || true
    fi
  fi
  {
    printf 'firstmate watcher wake - one supervision event needs a handling turn now.\n'
    if [ "$HOST_MODE" -eq 1 ]; then
      [ -n "$OUT" ] && awk '/^supervision-host:/ { print; next } /^(signal:|stale:|check:|heartbeat)/ && shown++ < 8' "$OUT" 2>/dev/null
    else
      [ -n "$OUT" ] && grep -E '^(signal:|stale:|check:|heartbeat)' "$OUT" 2>/dev/null | head -8
    fi
    if [ "$HOST_MODE" -eq 1 ] && [ -e "$STATE/.afk-contract" ] \
      && [ "$(FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-afk-contract.sh" mode 2>/dev/null)" != quiet ]; then
      printf 'This wake comes from automatic supervision under the away-posture record, not from the captain: it is not a return, so handle it under the away posture.\n'
    fi
    [ -z "$SUCCESSOR_FAILURE" ] || printf '%s\n' "$SUCCESSOR_FAILURE"
    printf 'Run bin/fm-wake-drain.sh first, handle the wake, then run its exact WAKE_ACK_REQUIRED --ack-through command. Until that post-handling acknowledgement, interruption leaves the wake durable for idempotent re-handling. This Stop hook owns watcher continuity: when the handling turn ends, the next needed cycle arms automatically - do NOT run bin/fm-watch-arm.sh after an ordinary wake.\n'
  } >&2
  if autoarm_commit rewake; then
    [ -z "$OUT" ] || rm -f "$OUT" 2>/dev/null || true
    exit 2
  fi
  if [ "$HOST_MODE" -eq 1 ] && fm_autoarm_still_owner "$STATE" "$MY_GEN" \
    && fm_recovery_marker_snapshot "$STATE/.watcher-down" \
    && [[ "$FM_RECOVERY_MARKER_TOKEN" == pending:handling:* || "$FM_RECOVERY_MARKER_TOKEN" == announced:handling:* ]] \
    && ! fm_watcher_healthy "$STATE" "$SCRIPT_DIR/fm-watch.sh" "$GRACE" "$FM_HOME"; then
    LOST_HANDBACK_COMMITTED=0
    if [ ! -e "$FAILURE_NOTICE" ]; then
      printf 'firstmate watcher auto-arm FAILED - the supervision host returned an actionable wake, but its rewake could not be committed.\n' >&2
      autoarm_commit failed "$FAILURE_NOTICE" && LOST_HANDBACK_COMMITTED=1
    else
      autoarm_commit failed-suppressed && LOST_HANDBACK_COMMITTED=1
    fi
    if [ "$LOST_HANDBACK_COMMITTED" -eq 1 ]; then
      [ -z "$OUT" ] || rm -f "$OUT" 2>/dev/null || true
      exit 2
    fi
  fi
  [ -z "$OUT" ] || rm -f "$OUT" 2>/dev/null || true
  exit 0
fi

# Notify only once for this continuous failure episode; every later invocation
# still exits 2 so Claude must continue into another Stop-owned retry without
# creating a repeated operator notice or manual-arm loop. The notice marker
# commits in the same owned critical section as the winning failed write, so a
# losing generation can neither consume nor deliver it.
if [ ! -e "$FAILURE_NOTICE" ]; then
  if ! fm_autoarm_still_owner "$STATE" "$MY_GEN"; then
    [ -z "$OUT" ] || rm -f "$OUT" 2>/dev/null || true
    exit 0
  fi
  {
    printf 'firstmate watcher auto-arm FAILED - the Stop-owned automatic supervision mechanism is broken after %s bounded attempts, and no live watcher with a fresh beacon was verified.\n' "$attempt"
    [ -n "$OUT" ] && grep -E '^(watcher:|signal:|stale:|check:|heartbeat|supervision-host)' "$OUT" 2>/dev/null | head -8
    [ "$HOST_MODE" -eq 0 ] || printf 'The supervision host (docs/supervision-host.md) ran these cycles; its last one exited %s without a wake.\n' "$HOST_RC"
    printf 'Do not launch a manual background arm from this notice; investigate the automatic Stop hook and watcher startup before ending blind.\n'
  } >&2
  if autoarm_commit failed "$FAILURE_NOTICE"; then
    [ -z "$OUT" ] || rm -f "$OUT" 2>/dev/null || true
    exit 2
  fi
  [ -z "$OUT" ] || rm -f "$OUT" 2>/dev/null || true
  exit 0
fi
if autoarm_commit failed-suppressed; then
  [ -z "$OUT" ] || rm -f "$OUT" 2>/dev/null || true
  exit 2
fi
[ -z "$OUT" ] || rm -f "$OUT" 2>/dev/null || true
exit 0
