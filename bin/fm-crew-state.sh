#!/usr/bin/env bash
# fm-crew-state.sh - deterministic read of a crew's CURRENT state.
#
# Why this exists: state/<id>.status is an append-only, best-effort EVENT LOG.
# Crews append only wake-worthy transitions (done/needs-decision/blocked/paused/failed)
# and nothing when they silently resume, so `tail -1` of that log reports the
# last EVENT, not the current STATE. After firstmate resolves a needs-decision
# or blocked and the crew resumes (responds to the gate, the pipeline fixes, it
# re-validates), the log's last line stays stale. This helper never infers the
# current state from a tail of the log: it reads the authoritative source (a
# no-mistakes run-step attributed under bin/fm-nm-run-lib.sh's contract, else
# the pane busy-signature) and reconciles the possibly-stale log against it.
# A ship `done:` is current-state done only when bin/fm-dod-lib.sh accepts the
# named head as reachable outside the worker's disposable copy; otherwise blocked.
#
# The determinism lives entirely here - run-step / pane / log reads, fixed
# mapping logic, and terminal passed-run PR detail from bounded evidence only,
# with no heuristics and no LLM.
# For a terminal passed no-mistakes run, a matching merge-poll retirement
# receipt is local merged evidence; otherwise a 5s-bounded forge read is tried.
# FM_CREW_STATE_NO_FORGE=1 keeps the receipt read but skips the forge fallback.
# An absent or unreadable PR identity yields an honest unknown, never an
# optimistic merged claim.
# FM_REMOTE_PROBE_TIMEOUT bounds the remote secondmate endpoint read in seconds;
# hitting it reads as unknown-remote. The watcher sets it; unset means unbounded.
# Output is one stable, parseable, token-tight line firstmate can read every
# heartbeat:
#
#   state: <working|parked|done|blocked|paused|failed|quota-blocked|unreadable|unknown> · source: <run-step|pane|status-log|remote-endpoint|park-record|none> · <detail>
#
# Every state word but `unreadable` is a claim about the CREW. `unreadable` is
# the reader's claim about ITSELF: NO CREW CLAIM COULD BE ESTABLISHED here, and
# nothing follows about what the crew is doing. That class is wider than a
# failed read. It covers a source this reader could not read at all, and
# equally a source it read perfectly that still settled nothing: records that
# read fine and contradict each other, two live runs that cannot be told apart,
# a record read whole but not tied to this task copy, a status or outcome word
# read exactly as written and outside this reader's vocabulary, and a record
# left unverified because the daemon probe answered down. Its detail always
# opens with what specifically could not be ESTABLISHED and why - a read that
# failed says so; a read that succeeded names the thing it could not settle
# instead of claiming a failure that did not happen - and it never carries a
# bare verdict. A reader that cannot see has to say so about itself rather than
# answer for the crew with a confident-sounding `unknown`, and a reader that
# may report at a coarser grain than it knows must not advertise a precision it
# does not have.
# The run-step reader mints it today; the other sources still report `unknown`
# and are unchanged by that rule.
# `quota-blocked` is a CREW claim too, and the one state here that names a
# condition no supervision ladder can recover by inspecting, interrupting, or
# relaunching the worker in place: its vendor seat ran out of credits or hit a
# usage limit, which stops the agent AND stops it appending a status line about
# the stop, so a reader with no word for it reports a possible wedge and points
# recovery at a worker nothing in the pane can fix. Only the no-run pane
# fallback mints it, from a pane that is not provably working and carries one
# vendor's own recorded wall banner; bin/fm-quota-wall-lib.sh owns the banner
# text, the detail spelling, and the bounded automatic recovery the watcher
# drives from this verdict. It is never minted from silence, never over an exact
# busy verdict, and never while a run step answers for the crew, which is what
# keeps an automatic move from orphaning a live pipeline. Its detail reports the
# liveness evidence it had, because a vendor with no verified semantic busy
# source (Codex) can only ever supply an unverified one.
#
# Consumers that act on a CREW claim match `working`, `paused`, `parked`,
# `done`, or `failed` positively (fm-classify-lib.sh's crew_absorb_class,
# fm-inactive-reconcile.sh), so `unreadable` and `quota-blocked` are handled
# exactly as `unknown` was: no absorb, no terminal claim, surface the wake.
# One consumer instead
# matches the unreadable verdict itself positively - fm-fleet-snapshot.sh's
# secondmate home summary, which reports a child whose current state could not
# be read as `child_current_unavailable` - so it accepts BOTH words, and any
# new consumer of the unreadable verdict must too.
#
# Logic, in order:
#   1. Resolve worktree + backend target + kind from state/<id>.meta. A meta
#      recording remote_host= is a remote secondmate: its worktree and endpoint
#      live on that host, so the local worktree and pane reads are skipped and
#      the remote host is asked for the endpoint's recovery-grade state
#      (fm-on.sh + fm-remote-secondmate-control.sh state). alive falls through
#      to the routed status log; dead/missing report the remote verdict; an
#      unreachable or unreadable remote reports unknown-remote, never a false
#      gone/dead. A bound park record in the LIVE state directory answers here
#      and skips every probe below, including the expensive `axi status` one.
#   2. Matching no-mistakes run for this crew's branch AND current code identity,
#      active or terminal (from `axi status`, or the coarse `no-mistakes runs`
#      fallback)? Branch name alone is not enough: a historical run on a reused
#      branch whose head was rewritten or diverged must not be attributed.
#      A run EXECUTING on this crew's branch (pending, running, fixing or ci -
#      the detail-object vocabulary, which carries all four; the selected route
#      re-reads it by id and the legacy route passes the same detail SHAPE, and
#      neither is the overview table's narrower status column)
#      is authoritative REGARDLESS of head (fm_nm_run_is_executing in
#      bin/fm-nm-run-lib.sh) as long as an explicit probe has not ANSWERED that
#      the daemon is down (nm_daemon_answered_down): the pipeline rebases the
#      branch and
#      commits its fix rounds in its own checkout, so a live run's head
#      routinely differs from the local head, and reading an older run that
#      still matches the local head would report a working crew as failed - but
#      a record still saying `running` because the daemon died under it is
#      evidence from a dead instrument, exactly as for a terminal record, and
#      must not answer once the worktree has moved off the run head. Every
#      other run -
#      terminal, or parked at a gate - matches only when its head equals the
#      worktree HEAD, or the worktree HEAD is an ancestor of the run head
#      (pipeline fix commits advanced the run on the same line of history);
#      local work that advanced past the run head, or diverged from it,
#      invalidates attribution. While the pipeline owns the branch
#      (branch_sync.state=pipeline_owned), its own custody attribution also
#      binds ANY ACTIVE run - executing or parked - without head equality
#      (fm_nm_run_is_pipeline_owned_active in bin/fm-nm-run-lib.sh), and that
#      route is deliberately OUTSIDE the daemon rule below: while the pipeline
#      holds custody its own attribution is the attribution, and second-guessing
#      it here is a change to a route this fix does not otherwise touch.
#      A parked run head whose commit object the task copy never fetched cannot
#      be verified locally; that row is recognized only as a provable
#      pipeline-owned continuation - the branch's ACTIVE newest ledger row,
#      anchored by the row immediately before it having ended at exactly this
#      worktree's head (rule owned by fm_nm_runs_status_for_worktree in
#      bin/fm-nm-run-lib.sh). The coarse runs-ledger fallback has NO
#      branch-name-only acceptance: an executing `axi status` record is the one
#      live bind, so a ledger row that cannot be tied to this worktree's head
#      never answers on branch name alone. A record whose daemon has ANSWERED
#      down reads unreadable and names the dead instrument on exactly ONE route:
#      the id-addressed selected run whose head this copy cannot resolve and
#      whose continuation the ledger anchor proves. The coarse ledger fallback
#      carries NO such verdict - it reports the same status word for a
#      head-matching row and an anchored one, so any rule there would also catch
#      head-tied rows, and a record whose head still equals or precedes the
#      worktree HEAD keeps its original working reading, as it always has.
#      A record whose
#      identity is proven by NEITHER head nor ledger anchor is not this
#      worktree's run to report on: it leaves HAVE_RUN=0 so the pane and status
#      log answer, because a stale record naming this branch must never override
#      a crew that is visibly working.
#      A run PARKED at a gate is exempt from the dead-instrument verdict: an
#      open decision stays open when the instrument dies, so it keeps its gate
#      and findings.
#      fm_nm_select_run in bin/fm-nm-run-lib.sh owns complete run selection
#      and ambiguity reporting. The selected run's id-addressed status must
#      agree on id, branch, and live/terminal class before attribution;
#      disagreement reports unreadable with available candidate ids.
#      The run-step is AUTHORITATIVE: running/fixing -> working, ci -> working
#      (the id-addressed detail read carries step words the overview does not),
#      awaiting_approval/fix_review -> parked (with gate findings), terminal
#      passed/checks-passed/passed-with-override/passed-with-skips -> done,
#      failed -> failed, cancelled -> unknown (no verdict unless the green
#      delivery safeguard below applies). A cancelled outcome takes precedence
#      over an interrupted step's failed status or outstanding gate findings;
#      it does not rewrite historical events or backlog records.
#      passed-with-override is a passing outcome
#      carrying an explicitly approved Test or CI exception (no-mistakes' own
#      vocabulary), read identically to a clean passed. passed-with-skips is
#      also a passing outcome (publication or CI verification was
#      automatically skipped, no-mistakes' own vocabulary), read as done but
#      with that skip kept visible in the detail, unlike a clean passed.
#      EXCEPT: while
#      the active step is ci, `axi status` alone cannot tell "still waiting on
#      checks" from "checks green, waiting on merge" (see nm_ci_checks_state) -
#      a check of the full ci-step log overrides working -> done once checks read
#      green, so a green PR is never silently read as still-validating. And a
#      terminal failed or cancelled run whose only unfinished step is the ci
#      monitor, after every substantive step completed (an explicitly skipped
#      rebase is allowed) and the ci log's last marker reads checks green,
#      also reads done only when the bounded forge read confirms the PR is
#      open (held-for-merge) or merged. Closed, missing, unreadable, or skipped
#      forge evidence leaves the original failed or unknown classification.
#      A monitor whose only remaining job is to observe a merge decision must not
#      convert the absence of that decision into a failure verdict
#      (nm_reclassify_failed_run_as_held_green). In the
#      coarse runs-ledger fallback (no steps table, no ci log), a terminal
#      FAILED record whose daemon an explicit probe proves down reads unreadable,
#      never failed: an instrument failure must not read as work failure
#      (nm_daemon_probe_down).
#   3. Reconcile the status log through fm-classify-lib.sh's status_current_line:
#      open decisions survive unrelated events and continuation prose cannot
#      hide a declaration. A terminal done/failed declaration never closes an
#      open decision; only a close for its exact key does. If it says
#      needs-decision/blocked but
#      the run-step shows the run moved on, the log is deterministically stale and
#      is flagged superseded. A genuinely parked run plus a needs-decision log
#      agree, and are reported as parked. A `blocked:` line that reports a
#      refused or missing daemon socket remains blocked even if an attributed
#      run record is stale or terminal, for as long as that blocker is still the
#      log's latest event. The same holds for any open decision when the run
#      record itself is UNVERIFIED (its daemon answered down): the crew saw its
#      gate or blocker first hand, so needs-decision stays parked and blocked
#      stays blocked, with the unverified record named as the reason.
#      Other daemon, timeout, or unreachability
#      claims are superseded BECAUSE THE RUN IS ALIVE when the run is
#      running/fixing with recent reported activity: a killed or timed-out drive
#      call is not daemon death, so that claim is answered by steering the crew
#      to reattach, not by escalating.
#   4. No current run for this crew (pre-validation, uninitialized repository,
#      proven historical head, or kind=scout): a crew already declared paused or
#      parked whose status log AND metadata have both sat unchanged for
#      FM_CREW_STATE_IDLE_SHORT_CIRCUIT_SECONDS (default 86400, 24h) skips the
#      live probe entirely and reports that last known state with a
#      not-live-probed marker. Otherwise fall back to the recorded backend's
#      pane busy state, then - for any verdict short of an exact busy - the
#      vendor quota wall (fm_quota_wall_detect), then the resolved status
#      declaration when its verb maps to a recognized run-state. Decision-only
#      events such as `resolved` never become current state or detail. The wall
#      read sits between the busy read and the log precisely because both
#      neighbours get it wrong: a busy pane has moved past the banner, and the
#      log's last line is whatever the worker wrote BEFORE the wall took its
#      turn away.
#   5. Missing meta or torn-down worktree: report unknown · none. If no run is
#      attributed to this crew, a dead endpoint also reports unknown · none rather
#      than trusting a stale status log. On tmux and herdr, which own a
#      recovery-grade classifier, only its positive death evidence reads as gone
#      (the endpoint is authoritatively absent, or its pane holds no agent); an
#      endpoint that merely failed to answer reports unknown · none as
#      unreachable, and an alive endpoint whose scrollback read failed is still
#      classified by step 4. Backends with no classifier keep reading a failed
#      capture as gone. The fallback's own comment owns the per-verdict rules.
#
# Read-only and side-effect free. Always exits 0 on a successful read regardless
# of state; exit 2 only on a usage error (no id).
set -u

# Builtin path resolution (no dirname/cd/pwd subshell): matches bin/fm-watch.sh's
# fork-free SCRIPT_DIR derivation, which this script's own worktree pool
# invocation shape already relies on (no symlinked bin/, always run from an
# absolute path).
SCRIPT_DIR=${BASH_SOURCE[0]%/*}
[ "$SCRIPT_DIR" != "${BASH_SOURCE[0]}" ] || SCRIPT_DIR=.
case $SCRIPT_DIR in /*) ;; .) SCRIPT_DIR=$PWD ;; *) SCRIPT_DIR=$PWD/${SCRIPT_DIR#./} ;; esac
FM_ROOT="${FM_ROOT_OVERRIDE:-${SCRIPT_DIR%/*}}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

# shellcheck source=bin/fm-tmux-lib.sh
. "$SCRIPT_DIR/fm-tmux-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-crew-state-lib.sh
. "$SCRIPT_DIR/fm-crew-state-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# The vendor quota wall: this reader mints the state, that library owns which
# banner text means one and how the detail component is spelled.
# shellcheck source=bin/fm-quota-wall-lib.sh
. "$SCRIPT_DIR/fm-quota-wall-lib.sh"
# shellcheck source=bin/fm-nm-run-lib.sh
. "$SCRIPT_DIR/fm-nm-run-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$SCRIPT_DIR/fm-dod-lib.sh"

ID=${1:-}
[ -n "$ID" ] || { echo "usage: fm-crew-state.sh <id>" >&2; exit 2; }

# Fleet snapshot composition supplies its captured metadata path here so every
# state read resolves the same task generation selected by that snapshot.
# An override is honoured only when its basename is this task's own file name.
# An override inherited from another task's environment, for example through a
# long-lived server started inside that task's snapshot child, names a different
# task and must fall through to $STATE/$ID.* instead of reading another task's
# captured generation.
case ${FM_CREW_STATE_META_OVERRIDE:-} in
  "$ID.meta"|*/"$ID.meta") META=$FM_CREW_STATE_META_OVERRIDE ;;
  *) META=$STATE/$ID.meta ;;
esac
case ${FM_CREW_STATE_STATUS_OVERRIDE:-} in
  "$ID.status"|*/"$ID.status") LOG=$FM_CREW_STATE_STATUS_OVERRIDE ;;
  *) LOG=$STATE/$ID.status ;;
esac
NM_TIMEOUT=${FM_CREW_STATE_NM_TIMEOUT:-10}
case "$NM_TIMEOUT" in ''|*[!0-9]*) NM_TIMEOUT=10 ;; esac
# How many of the most recent `no-mistakes runs` rows each ledger read
# (fm_nm_runs_status_for_worktree in bin/fm-nm-run-lib.sh) scans for the legacy
# fallback or an unfetched-head continuation (docs/configuration.md owns the
# setting). Generous enough to
# still find a branch's own run on a busy multi-crew fleet without listing the
# entire history every call.
FM_CREW_STATE_RUNS_LIMIT=${FM_CREW_STATE_RUNS_LIMIT:-200}
case "$FM_CREW_STATE_RUNS_LIMIT" in ''|*[!0-9]*) FM_CREW_STATE_RUNS_LIMIT=200 ;; esac
SEP=' · '

# Emit the one canonical line and exit 0. Detail is optional.
emit() {  # <state> <source> [detail]
  local line="state: $1${SEP}source: $2"
  [ -n "${3:-}" ] && line="$line${SEP}$3"
  printf '%s\n' "$line"
  exit 0
}

# --- meta resolution --------------------------------------------------------

[ -f "$META" ] || emit unknown none "no metadata for $ID"

meta_value() {  # <key>
  fm_meta_get "$META" "$1"
}

# Read these related fields together, without a pipeline or subshell per key.
# Last-key-wins and an unterminated final line match fm_meta_get; later probes
# still read their live inputs, with no cross-invocation cache.
WT='' KIND='' HARNESS='' REMOTE_HOST=''
while IFS= read -r meta_line || [ -n "$meta_line" ]; do
  case "$meta_line" in
    worktree=*) WT=${meta_line#*=} ;;
    kind=*) KIND=${meta_line#*=} ;;
    harness=*) HARNESS=${meta_line#*=} ;;
    remote_host=*) REMOTE_HOST=${meta_line#*=} ;;
  esac
done < "$META" 2>/dev/null || true
unset meta_line
[ -n "$KIND" ] || KIND=ship

# shellcheck source=bin/fm-worker-park-lib.sh
. "$SCRIPT_DIR/fm-worker-park-lib.sh"
# The park record always comes from the LIVE state directory: a snapshot's
# captured metadata copy has no record beside it, and deriving the path from
# $META would miss the park and pay for a full `axi status` probe instead.
if fm_worker_park_load "$META" "$STATE/$ID.park"; then
  emit parked park-record "$FM_WORKER_PARK_PHASE; waiting on $FM_WORKER_PARK_REASON"
fi

if [ "$KIND" = secondmate ] && { [ -e "$STATE/.secondmate-park-$ID" ] || [ -L "$STATE/.secondmate-park-$ID" ]; }; then
  park_record="$STATE/.secondmate-park-$ID"
  park_phase=$(sed -n 's/^phase=//p' "$park_record")
  case "$park_phase" in
    parking|parked) emit parked park-record "secondmate $park_phase; session=$(sed -n 's/^resume_mode=//p' "$park_record")" ;;
  esac
fi

# A torn-down (or never-created) worktree has no current state to read. A
# remote secondmate's recorded worktree is a path on ITS host, so the local
# probe proves nothing for it - the remote arm below reads the true source.
if [ -z "$REMOTE_HOST" ] && { [ -z "$WT" ] || [ ! -d "$WT" ]; }; then
  emit unknown none "worktree gone (torn down?)"
fi

# --- status log ------------------------------------------------------------

# Map a status-log verb onto a canonical state for the fallback path. `paused` is
# the deliberate-external-wait verb (fm-classify-lib.sh's FM_CLASSIFY_PAUSED_VERB):
# a crew with no active run and an idle pane that declared a known external wait
# reports `paused` distinctly, so a supervisor reading this sees a declared pause
# and its reason rather than a wedge-suspect idle.
# A ship `done:` is not current-state done while bin/fm-dod-lib.sh refuses the
# named-head reachability gate: that claim is blocked so a disposable copy is
# not treated as finished-and-safe.
emit_ship_status_done() {  # [extra-detail]
  local extra=${1:-} reason
  if reason=$(fm_dod_accept_ship_done "$KIND" "$(meta_value mode)" "$WT" "$(meta_value project)" "$LOG_LINE" "$STATE" "$ID" "$META"); then
    emit "done" status-log "$(status_line_note "$LOG_LINE")${extra:+${SEP}$extra}"
  fi
  emit blocked status-log "$reason"
}

LOG_LINE=$(status_current_line "$LOG" "$KIND")
status_line_verb "$LOG_LINE" LOG_VERB

# --- remote secondmate: the true source is the remote endpoint ---------------
# A remote mate's recorded worktree and backend target live on its own host, so
# the local worktree probe above and the local pane reads below would misreport
# a healthy remote mate as gone or dead. Ask the remote host for the endpoint's
# recovery-grade state over the same fm-on.sh transport fm-send uses, then read
# current activity from the routed status log exactly as for a local
# secondmate (an idle endpoint is healthy for a secondmate either way). An
# unreachable host or unreadable endpoint is reported as unknown-remote -
# explicitly NOT proof of death - so a transport blip never reads as a torn
# down or dead mate; only the remote host's own dead/missing verdict may say
# the endpoint is actually gone.
if [ -n "$REMOTE_HOST" ]; then
  REMOTE_BOUND=()
  case "${FM_REMOTE_PROBE_TIMEOUT:-}" in
    ''|*[!0-9]*|0) ;;
    *) REMOTE_BOUND=(fm_run_timed "$FM_REMOTE_PROBE_TIMEOUT") ;;
  esac
  if ! REMOTE_STATE=$(${REMOTE_BOUND[@]+"${REMOTE_BOUND[@]}"} \
    env FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-on.sh" "$ID" \
    fm-remote-secondmate-control.sh state "$ID" < /dev/null 2>/dev/null); then
    REMOTE_STATE=
  fi
  REMOTE_STATE=${REMOTE_STATE##*$'\n'}
  case "$REMOTE_STATE" in
    alive)
      if [ -n "$LOG_VERB" ]; then
        LOG_STATE=$(fm_crew_log_state "$LOG_LINE")
        if [ "$LOG_STATE" != unknown ]; then
          emit "$LOG_STATE" status-log "$(status_line_note "$LOG_LINE")${SEP}remote endpoint alive on $REMOTE_HOST"
        fi
      fi
      emit unknown remote-endpoint "alive on $REMOTE_HOST (an idle secondmate is healthy)"
      ;;
    dead|missing)
      emit unknown remote-endpoint "remote endpoint $REMOTE_STATE on $REMOTE_HOST"
      ;;
    '')
      emit unknown remote-endpoint "unknown-remote: $REMOTE_HOST unreachable or endpoint unreadable (not proof of death)"
      ;;
    *)
      emit unknown remote-endpoint "unknown-remote: endpoint state '$REMOTE_STATE' on $REMOTE_HOST (not proof of death)"
      ;;
  esac
fi

# pane_readable is consulted ONLY in the no-run fallback below. The run-step path
# stays authoritative regardless of pane liveness - judge by the run-step, not the
# shell - so a finished crew whose endpoint has closed still reports its run-step
# state (e.g. done) instead of being masked as unknown. Backend-aware
# (fm_backend_of_meta defaults absent backend= to tmux, the P1 contract): a
# herdr task is read through fm_backend_capture while tmux uses the shared
# endpoint-existence predicate.
fm_backend_of_meta_to TASK_BACKEND "$META"
fm_backend_target_of_meta_to BACKEND_TARGET "$META"
EXPECTED_LABEL="fm-$ID"
pane_readable() {  # <target>
  case "$TASK_BACKEND" in
    tmux) fm_backend_target_exists tmux "$1" ;;
    *) fm_backend_capture "$TASK_BACKEND" "$1" 1 "$EXPECTED_LABEL" >/dev/null 2>&1 ;;
  esac
}
# crew_busy_verdict: the crew's semantic busy state from the one contract
# owner (bin/fm-busy-lib.sh), as "<busy|idle|unknown> <source>". A converted
# adapter answers from its own lifecycle record; Grok answers from its
# isolated rendered-tail fallback; a herdr crew's native `busy` is accepted
# when no record exists, but its native `idle` is NOT, because agent.get
# reports generation state (idle while a crew blocks on its own long-running
# foreground tool call) rather than turn state. The tail is captured
# unconditionally (not just for Grok) so this authoritative read also sees
# fm_busy_lib's launch-prompt backstop: without it, a launch parked on a
# recognized interactive prompt would report `working` here while the
# watcher's own poll (which always captures a tail) already classifies it
# unknown - the exact split issue #1792 describes for a different cause.
# The tail is captured by the CALLER and passed in, rather than captured here,
# because the quota-wall read below asks a second question of the same pane and
# one capture must serve both. A global set inside this function could not: its
# only call site reads the verdict through a command substitution, so anything
# assigned here would die with that subshell.
crew_pane_tail() {  # <target>
  fm_backend_capture "$TASK_BACKEND" "$1" 40 "$EXPECTED_LABEL" 2>/dev/null || true
}
crew_busy_verdict() {  # <target> <tail40>
  fm_busy_classify "$TASK_BACKEND" "$1" "$HARNESS" "$ID" "$STATE" "${2-}"
}

# --- no-mistakes run lookup (authoritative when a run matches this branch) --
# trim, strip_quotes, the bounded nm_run call, nm_field's TOON parse, and the
# attribution helpers below are thin wrappers over the ONE owner in
# bin/fm-nm-run-lib.sh, shared with fm-teardown.sh's pre-teardown run abort.

trim() { fm_nm_trim "$@"; }
strip_quotes() { fm_nm_strip_quotes "$@"; }
nm_run() {  # <args...>
  fm_nm_run "$WT" "$NM_TIMEOUT" "$@"
}

# Scalar value of a TOON key in the captured run output ($RUN_OUT).
RUN_OUT=""
nm_field() {  # <key>
  fm_nm_field "$RUN_OUT" "$1"
}

pr_read_record_bounded() {  # <owner> <repo> <number>
  local record state merged
  # shellcheck disable=SC2016  # The inner script expands after bash -c receives positional args.
  if ! record=$(fm_run_timed 5 bash -c '
    . "$1"
    fm_pr_github_read_record "$2" "$3" "$4" || exit 1
    printf "state=%s\nmerged=%s\n" "$FM_PR_RECORD_STATE" "$FM_PR_RECORD_MERGED"
  ' _ "$SCRIPT_DIR/fm-pr-lib.sh" "$1" "$2" "$3" 2>/dev/null); then
    return 1
  fi
  state=$(printf '%s\n' "$record" | sed -n 's/^state=//p' | head -1)
  merged=$(printf '%s\n' "$record" | sed -n 's/^merged=//p' | head -1)
  [ -n "$state" ] || return 1
  [ "$merged" = true ] || [ "$merged" = false ] || return 1
  FM_PR_RECORD_STATE=$state
  FM_PR_RECORD_MERGED=$merged
}

mr_read_record_bounded() {  # <host> <path> <number>
  local record state merged
  # shellcheck disable=SC2016  # The inner script expands after bash -c receives positional args.
  if ! record=$(fm_run_timed 5 bash -c '
    . "$1"
    fm_pr_gitlab_read_record "$2" "$3" "$4" || exit 1
    printf "state=%s\nmerged=%s\n" "$FM_PR_RECORD_STATE" "$FM_PR_RECORD_MERGED"
  ' _ "$SCRIPT_DIR/fm-pr-lib.sh" "$1" "$2" "$3" 2>/dev/null); then
    return 1
  fi
  state=$(printf '%s\n' "$record" | sed -n 's/^state=//p' | head -1)
  merged=$(printf '%s\n' "$record" | sed -n 's/^merged=//p' | head -1)
  [ -n "$state" ] || return 1
  [ "$merged" = true ] || [ "$merged" = false ] || return 1
  FM_PR_RECORD_STATE=$state
  FM_PR_RECORD_MERGED=$merged
}

forgejo_read_record_bounded() {  # <host> <path> <number>
  local record state merged
  # shellcheck disable=SC2016  # The inner script expands after bash -c receives positional args.
  if ! record=$(fm_run_timed 5 bash -c '
    . "$1"
    fm_pr_forgejo_read_record "$2" "$3" "$4" || exit 1
    printf "state=%s\nmerged=%s\n" "$FM_PR_RECORD_STATE" "$FM_PR_RECORD_MERGED"
  ' _ "$SCRIPT_DIR/fm-pr-lib.sh" "$1" "$2" "$3" 2>/dev/null); then
    return 1
  fi
  state=$(printf '%s\n' "$record" | sed -n 's/^state=//p' | head -1)
  merged=$(printf '%s\n' "$record" | sed -n 's/^merged=//p' | head -1)
  [ -n "$state" ] || return 1
  [ "$merged" = true ] || [ "$merged" = false ] || return 1
  FM_PR_RECORD_STATE=$state
  FM_PR_RECORD_MERGED=$merged
}

change_read_record_bounded() {  # <host> <number>
  local record state merged
  # shellcheck disable=SC2016  # The inner script expands after bash -c receives positional args.
  if ! record=$(fm_run_timed 5 bash -c '
    . "$1"
    fm_pr_gerrit_read_record "$2" "$3" || exit 1
    printf "state=%s\nmerged=%s\n" "$FM_PR_RECORD_STATE" "$FM_PR_RECORD_MERGED"
  ' _ "$SCRIPT_DIR/fm-pr-lib.sh" "$1" "$2" 2>/dev/null); then
    return 1
  fi
  state=$(printf '%s\n' "$record" | sed -n 's/^state=//p' | head -1)
  merged=$(printf '%s\n' "$record" | sed -n 's/^merged=//p' | head -1)
  [ -n "$state" ] || return 1
  [ "$merged" = true ] || [ "$merged" = false ] || return 1
  FM_PR_RECORD_STATE=$state
  FM_PR_RECORD_MERGED=$merged
}

passed_pr_detail() {
  local provider url host path number owner repo raw_pr state_lc
  raw_pr=$(strip_quotes "$(nm_field pr)")
  if fm_pr_url_parse "$raw_pr"; then
    provider=$FM_PR_PROVIDER
    url=$FM_PR_URL
    host=$FM_PR_HOST
    path=$FM_PR_PATH
    number=$FM_PR_NUMBER
  elif fm_pr_metadata_identity_parse "$META"; then
    provider=$FM_PR_META_PROVIDER
    url=$FM_PR_META_URL
    host=$FM_PR_META_HOST
    path=$FM_PR_META_PATH
    number=$FM_PR_META_NUMBER
  else
    printf 'run passed: PR state unknown (no PR identity)'
    return
  fi
  if fm_pr_poll_retirement_receipt_valid "$STATE" "$ID" \
    && [ "$FM_PR_RETIRE_PROVIDER" = "$provider" ] \
    && [ "$FM_PR_RETIRE_URL" = "$url" ] \
    && [ "$FM_PR_RETIRE_HOST" = "$host" ] \
    && [ "$FM_PR_RETIRE_PATH" = "$path" ] \
    && [ "$FM_PR_RETIRE_NUMBER" = "$number" ]; then
    printf 'run passed: PR merged'
    return
  fi
  if [ "${FM_CREW_STATE_NO_FORGE:-0}" = 1 ]; then
    printf 'run passed: PR state unknown (forge read skipped)'
    return
  fi

  case "$provider" in
    github)
      owner=${path%%/*}
      repo=${path#*/}
      if ! pr_read_record_bounded "$owner" "$repo" "$number"; then
        printf 'run passed: PR state unknown (unreadable)'
        return
      fi
      if [ "$FM_PR_RECORD_MERGED" = true ]; then
        printf 'run passed: PR merged'
        return
      fi
      state_lc=$(printf '%s' "$FM_PR_RECORD_STATE" | tr '[:upper:]' '[:lower:]')
      case "$state_lc" in
        open)   printf 'run passed: PR open' ;;
        closed) printf 'run passed: PR closed' ;;
        *)      printf 'run passed: PR state %s' "$state_lc" ;;
      esac
      ;;
    gitlab)
      if ! mr_read_record_bounded "$host" "$path" "$number"; then
        printf 'run passed: PR state unknown (unreadable)'
        return
      fi
      if [ "$FM_PR_RECORD_MERGED" = true ]; then
        printf 'run passed: PR merged'
        return
      fi
      state_lc=$(printf '%s' "$FM_PR_RECORD_STATE" | tr '[:upper:]' '[:lower:]')
      case "$state_lc" in
        open|opened) printf 'run passed: PR open' ;;
        closed)      printf 'run passed: PR closed' ;;
        *)           printf 'run passed: PR state %s' "$state_lc" ;;
      esac
      ;;
    forgejo)
      if ! forgejo_read_record_bounded "$host" "$path" "$number"; then
        printf 'run passed: PR state unknown (unreadable)'
        return
      fi
      if [ "$FM_PR_RECORD_MERGED" = true ]; then
        printf 'run passed: PR merged'
        return
      fi
      # Forgejo reports a merged pull request as closed with merged true, so
      # an unmerged one is its own open or closed state.
      state_lc=$(printf '%s' "$FM_PR_RECORD_STATE" | tr '[:upper:]' '[:lower:]')
      case "$state_lc" in
        open)   printf 'run passed: PR open' ;;
        closed) printf 'run passed: PR closed' ;;
        *)      printf 'run passed: PR state %s' "$state_lc" ;;
      esac
      ;;
    gerrit)
      if ! change_read_record_bounded "$host" "$number"; then
        printf 'run passed: PR state unknown (unreadable)'
        return
      fi
      if [ "$FM_PR_RECORD_MERGED" = true ]; then
        printf 'run passed: PR merged'
        return
      fi
      # Gerrit spells an open change NEW and a closed one ABANDONED.
      state_lc=$(printf '%s' "$FM_PR_RECORD_STATE" | tr '[:upper:]' '[:lower:]')
      case "$state_lc" in
        new)       printf 'run passed: PR open' ;;
        abandoned) printf 'run passed: PR closed' ;;
        *)         printf 'run passed: PR state %s' "$state_lc" ;;
      esac
      ;;
    *)
      printf 'run passed: PR state unknown (unreadable: %s)' "$url"
      ;;
  esac
}
nm_gate_step_row() {
  local row step rest status findings
  row=$(printf '%s\n' "$RUN_OUT" | grep -E "$FM_NM_GATE_ROW_RE" | head -1)
  [ -n "$row" ] || return 0
  row=$(trim "$row")
  step=$(trim "${row%%,*}")
  rest=${row#*,}
  status=$(strip_quotes "$(trim "${rest%%,*}")")
  rest=${rest#*,}
  findings=$(trim "${rest%%,*}")
  printf '%s|%s|%s' "$step" "$status" "$findings"
}
nm_gate_status() {
  local s row
  s=$(printf '%s\n' "$RUN_OUT" | grep -E "$FM_NM_GATE_SCALAR_RE" | head -1)
  if [ -n "$s" ]; then
    s=$(strip_quotes "$(trim "${s#*:}")")
    printf '%s' "$s"
    return
  fi
  row=$(nm_gate_step_row)
  [ -n "$row" ] && { row=${row#*|}; printf '%s' "${row%%|*}"; }
}
nm_has_gate() {
  printf '%s\n' "$RUN_OUT" | grep -Eq "$FM_NM_GATE_LINE_RE"
}
nm_gate_line_name() {
  local gate step
  gate=$(strip_quotes "$(nm_field gate)")
  [ -n "$gate" ] && { printf '%s' "$gate"; return; }
  step=$(printf '%s\n' "$RUN_OUT" | sed -n '/^[[:space:]]*gate:[[:space:]]*$/,/^[^[:space:]][^:]*:/s/^[[:space:]]*step:[[:space:]]*\(.*\)/\1/p' | head -1)
  step=$(strip_quotes "$step")
  [ -n "$step" ] && printf '%s' "$step"
}
nm_gate_name() {
  local gate row
  gate=$(nm_gate_line_name)
  [ -n "$gate" ] && { printf '%s' "$gate"; return; }
  row=$(nm_gate_step_row)
  [ -n "$row" ] && printf '%s' "${row%%|*}"
}
# Read only the unique top-level gate object emitted by AXI status. Findings
# elsewhere in the payload belong to other steps/rounds and prove no authority
# over this gate. Return <count>|<human|crewmate|undecided>; an unidentifiable
# table leaves count empty. Validate the entire table before claiming authority,
# including its row count, so a truncated ask-user row cannot decide the gate.
# No harness/backend-specific evidence is involved: every adapter uses this
# serialized no-mistakes contract, pinned by tests/fm-crew-state.test.sh.
nm_gate_findings() {
  printf '%s\n' "$RUN_OUT" | awk '
    function trim(s) { sub(/^[[:space:]]+/, "", s); sub(/[[:space:]]+$/, "", s); return s }
    function scalar(s) {
      s = trim(s)
      if (s ~ /^"[^"]*"$/) s = substr(s, 2, length(s) - 2)
      return s
    }
    # Parse through the action field, respecting quoted commas and escapes.
    # Description is allowed unquoted commas, so never use its fields as action.
    function action(row, idx, ncols,    i, c, n, quoted, closed, field) {
      n = 1; field = ""; quoted = 0; closed = 0
      for (i = 1; i <= length(row); i++) {
        c = substr(row, i, 1)
        if (quoted) {
          if (c == "\\") { field = field c substr(row, ++i, 1); continue }
          if (c == "\"") { quoted = 0; closed = 1; continue }
          field = field c; continue
        }
        if (c == ",") {
          if (n == idx) return closed ? field : trim(field)
          n++; field = ""; closed = 0; continue
        }
        if (c == "\"") {
          if (trim(field) != "" || closed) return ""
          field = ""; quoted = 1; continue
        }
        if (closed) { if (c !~ /[[:space:]]/) return ""; continue }
        field = field c
      }
      if (!quoted && n == idx && idx == ncols) return closed ? field : trim(field)
      return ""
    }
    /^gate:/ {
      gates++; in_gate = 1; in_table = 0
      if ($0 !~ /^gate:[[:space:]]*$/) bad = 1
      next
    }
    /^[^[:space:]]/ { in_gate = 0; in_table = 0 }
    !in_gate || /^[[:space:]]*$/ { next }
    /^  step:/ { steps++; step = scalar(substr($0, 8)); in_table = 0; next }
    /^  status:/ { statuses++; status = scalar(substr($0, 10)); in_table = 0; next }
    /^  findings/ {
      tables++; in_table = 0
      if ($0 !~ /^  findings\[[0-9]+\]\{[^}]+\}:[[:space:]]*$/) { bad = 1; next }
      count = $0; sub(/^  findings\[/, "", count); sub(/\].*$/, "", count)
      header = $0; sub(/^[^{]*\{/, "", header); sub(/\}.*$/, "", header)
      ncols = split(header, cols, ","); idx = 0
      for (j = 1; j <= ncols; j++) {
        name = scalar(cols[j])
        if (name == "action") { if (idx) unsafe = 1; idx = j }
        else if (!idx && name !~ /^(id|severity|file|line)$/) unsafe = 1
      }
      if (!idx) unsafe = 1
      in_table = 1; next
    }
    in_table && /^    [^[:space:]]/ {
      rows++
      value = action(substr($0, 5), idx, ncols)
      if (value == "ask-user") human = 1
      else if (value !~ /^(auto-fix|info|no-op)$/) unsafe = 1
      next
    }
    in_table { in_table = 0 }
    END {
      if (gates != 1 || steps != 1 || step == "" || statuses != 1 ||
          status !~ /^(awaiting_approval|fix_review)$/ || tables != 1 || bad || rows + 0 != count + 0) {
        print "|undecided"; exit
      }
      print count "|" (unsafe ? "undecided" : (human ? "human" : "crewmate"))
    }
  '
}
log_reports_ci_ready() {
  [ "$LOG_VERB" = "done" ] || return 1
  fm_dod_note_reports_ci_ready "$(status_line_note "$LOG_LINE")"
}

# 0 when a status-log line reports positive daemon socket failure rather than a
# client-side timeout or generic unreachability.
log_reports_daemon_socket_down() {  # <line>
  local line
  line=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  case "$line" in
    *daemon*|*no-mistakes*) ;;
    *) return 1 ;;
  esac
  case "$line" in
    *"connection refused"*|*"connections refused"*|*"socket refused connection"*|*"socket refuses connection"*|*"socket refusing connection"*|*"socket missing"*|*"socket is missing"*|*"missing socket"*) return 0 ;;
  esac
  return 1
}

# 0 when a status-log line blames the pipeline's transport rather than the work.
# None of these claims alone is evidence the daemon died: a drive call is only
# waiting for a read while the fix round runs in the background.
log_claims_pipeline_unreachable() {  # <line>
  case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
    *daemon*|*timeout*|*"timed out"*|*unreachab*) return 0 ;;
  esac
  return 1
}

# Rows of the `steps[N]{step,status,findings,duration_ms}:` table in the
# captured run output ($RUN_OUT) - the full per-step ledger, present on
# terminal runs too, unlike active_steps[] which the pipeline emits only while
# a step is actually running or fixing. Column order is deliberately not
# assumed: the header's own indentation bounds the block, and callers below
# read the table as text.
nm_steps_rows() {
  printf '%s\n' "$RUN_OUT" | awk '
    /^[[:space:]]*steps\[[0-9]+\]\{/ { hdr = index($0, "steps"); inblock = 1; next }
    inblock {
      if ($0 ~ /^[[:space:]]*$/) { inblock = 0; next }
      match($0, /[^ \t]/)
      if (RSTART <= hdr) { inblock = 0; next }
      print
    }
  '
}

# 0 when the pipeline itself reports RECENT activity on an actively running or
# fixing step. The client prefixes a step's `last_activity` with `quiet` once no
# step log or native-agent lifecycle event has arrived for longer than its
# configured quiet warning, so its own recency verdict is the signal here rather
# than a second threshold invented in firstmate. Positive evidence is required:
# an absent/malformed activity field is not recency. Read last_activity by its
# header position, accepting only known comma-free columns before it, so free
# text elsewhere cannot mint this proof. The optional quoted log detail after
# its duration is not part of the verdict.
nm_run_activity_is_recent() {
  printf '%s\n' "$RUN_OUT" | awk '
    /^[[:space:]]*active_steps\[[0-9]+\]\{/ {
      if (++tables > 1) exit 1
      hdr = index($0, "active_steps")
      expected = $0; sub(/^.*active_steps\[/, "", expected); sub(/\].*/, "", expected)
      cols = $0; sub(/^[^{]*\{/, "", cols); sub(/\}.*/, "", cols)
      n = split(cols, names, ","); idx = 0
      for (i = 1; i <= n; i++) {
        if (names[i] == "last_activity") { idx = i; break }
        if (names[i] !~ /^(step|status|active_for|round_active_for)$/) exit 1
      }
      if (!idx) exit 1
      inblock = 1; next
    }
    inblock {
      match($0, /[^ \t]/)
      if (!RSTART || RSTART <= hdr) { inblock = 0; next }
      split($0, fields, ",")
      activity = fields[idx]
      sub(/^[ \t]*"?/, "", activity); sub(/"?[ \t]*$/, "", activity)
      if (activity !~ /^[0-9]+[dhms]([0-9]+[dhms])*($| ago(:|$))/) exit 1
      seen++
    }
    END { if (!seen || seen != expected) exit 1 }
  '
}

# 0 when a terminal failed or cancelled run ended at the ci monitor and the
# ci log's last recognized marker reads checks green. Requires the exact
# shape, all on positive evidence: a steps[] table where every step completed
# except `ci` failed/cancelled and an optional skipped rebase (any other
# non-completed step disqualifies), plus nm_ci_checks_state=green (a genuinely red
# check, or an unreadable ci log, cannot prove delivery). This is the
# orphaned-CI-monitor gap (2026-09-05 jr-voice): a run held for a captain
# merge decision polls until the shared daemon restarts under it and marks
# the run failed, although GitHub's own check state - the actual shippability
# authority - is green and every substantive step completed.
nm_failed_run_is_green_held_ci() {
  local rows row rest step status saw_ci_failed
  rows=$(nm_steps_rows)
  [ -n "$rows" ] || return 1
  saw_ci_failed=0
  while IFS= read -r row; do
    row=$(trim "$row")
    step=$(trim "${row%%,*}")
    rest=${row#*,}
    status=$(strip_quotes "$(trim "${rest%%,*}")")
    case "$status" in
      completed) continue ;;
      skipped)
        [ "$step" = rebase ] || return 1
        continue
        ;;
      failed|cancelled)
        [ "$step" = ci ] || return 1
        saw_ci_failed=1
        continue
        ;;
      *) return 1 ;;
    esac
  done <<EOF
$rows
EOF
  [ "$saw_ci_failed" = 1 ] || return 1
  [ "$(nm_ci_checks_state)" = green ]
}

# Apply the header's terminal-delivery safeguard. The earlier green log cannot
# prove current PR disposition: a subsequent close can itself end the monitor.
nm_reclassify_failed_run_as_held_green() {
  nm_failed_run_is_green_held_ci || return 1
  local disposition pr_url
  disposition=$(passed_pr_detail)
  case "$disposition" in
    "run passed: PR open") RUN_DETAIL="checks green: PR held for merge (ci monitor ended)" ;;
    "run passed: PR merged") RUN_DETAIL="checks green: PR merged (ci monitor ended)" ;;
    *) return 1 ;;
  esac
  RUN_STATE="done"
  pr_url=$(strip_quotes "$(nm_field pr)")
  [ -n "$pr_url" ] && RUN_DETAIL="$RUN_DETAIL: $pr_url"
  return 0
}

# 0 when an explicit probe proves the shared daemon down: `no-mistakes daemon
# status` is the canonical down-probe (the same one fm-brief.sh hands crews
# before a blocked append) and exits non-zero when the daemon is not running.
# Bounded like every other CLI call; a probe that fails for any reason -
# refused socket, timeout, non-zero answer - means the daemon is not provably
# up, which is the only fact the coarse fallback needs.
nm_daemon_probe_down() {
  nm_daemon_probe
  [ "$NM_DAEMON_ANSWER" != up ]
}

# 0 only when the probe ANSWERED and that answer was "down". Suppressing a LIVE
# record needs this stricter question: `not provably up` above is fail-closed,
# which is safe when it degrades a terminal record to unreadable, but on a live
# record it would drop a working crew back to a possibly-stale status log every
# time the probe merely ran slow - the crew would flap between working and
# failed on probe latency alone. 124 is the bounded call's own did-not-answer
# code (bin/fm-timeout-lib.sh's convention, reported by every mechanism it
# selects), and proves nothing about the daemon.
nm_daemon_answered_down() {
  nm_daemon_probe
  [ "$NM_DAEMON_ANSWER" = down ]
}

# ONE bounded `daemon status` call per crew read, cached with the three answers
# its two readers need to stay distinguishable: `up`, `unanswered` (the bounded
# call's own 124), and `down`. Collapsing `up` and `unanswered` into a single
# not-down bucket is what would force a second subprocess, and on a wedged
# daemon each probe burns the full timeout inside the supervisor's per-crew
# polling loop.
nm_daemon_probe() {
  local rc=0 daemon_status
  [ -n "$NM_DAEMON_ANSWER" ] && return 0
  daemon_status=$(fm_nm_run_checked "$WT" "$NM_TIMEOUT" daemon status) || rc=$?
  case "$rc" in
    0)
      # A clean stop also exits 0, with "○ daemon not running".
      if printf '%s\n' "$daemon_status" | grep -Eq '(^|[[:space:]])daemon running([[:space:]]|$)'; then
        NM_DAEMON_ANSWER=up
      else
        NM_DAEMON_ANSWER=down
      fi ;;
    124) NM_DAEMON_ANSWER=unanswered ;;
    *)   NM_DAEMON_ANSWER=down ;;
  esac
}

nm_ci_step_status() {
  local row rest
  row=$(printf '%s\n' "$RUN_OUT" | grep -E '^[[:space:]]*ci,[[:space:]]*"?(running|fixing)"?[[:space:]]*,' | head -1)
  [ -n "$row" ] || return 0
  row=$(trim "$row")
  rest=${row#*,}
  strip_quotes "$(trim "${rest%%,*}")"
}

nm_effective_ci_step_status() {
  local step_status
  if [ "${RUN_STATUS:-}" = fixing ]; then
    printf 'fixing'
    return 0
  fi
  step_status=$(nm_ci_step_status)
  if [ -n "$step_status" ]; then
    printf '%s' "$step_status"
    return 0
  fi
  if [ "${RUN_STATUS:-}" = ci ]; then
    printf 'running'
  fi
}

# Root cause of the PR #252 incident (2026-07): for a repo where merge is left
# to the captain, no-mistakes' ci step (and therefore top-level status/outcome)
# stays "running" for the ENTIRE CI-monitor phase, including long after GitHub
# reports every check green - it only reaches outcome=passed once the PR is
# actually merged (or failed/cancelled if closed). `axi status`'s steps[] table
# never distinguishes "still waiting on checks" from "checks green, waiting on
# merge": both read as plain `ci,running,...`. The only place that transition is
# recorded is the ci step's own log text, e.g. "all CI checks passed - still
# monitoring until merged or closed" or "no CI checks reported - still
# monitoring until merged or closed" (verified against 360+ real run logs under
# ~/.no-mistakes/logs/*/ci.log on the installed v1.32.2 binary, including the
# actual PR #252 run). Reads the ci step's log via `axi logs --full` and scans
# it for the MOST RECENT recognized marker (the log is append-only/chronological,
# so the last match is current): green with nothing red after it means CI is
# green right now, still only waiting on merge/close.
# "base branch advanced (..), re-arming CI monitor timeout" is deliberately NOT
# a marker: the monitor logs a checks state only when that state changes, and a
# base advance re-arms only its idle timeout without clearing readiness, so the
# green marker before it is still current (no-mistakes' own ci-log parser
# ignores the line the same way, v1.32.2 through v1.79.0). Reading it as
# not-ready held a green PR at working for as long as main kept advancing.
nm_ci_checks_state() {
  local run_id ci_log marker
  run_id=$(strip_quotes "$(nm_field id)")
  [ -n "$run_id" ] || { printf 'unknown'; return; }
  ci_log=$(nm_run axi logs --step ci --run "$run_id" --full) || true
  [ -n "$ci_log" ] || { printf 'unknown'; return; }
  marker=$(printf '%s\n' "$ci_log" \
    | grep -E 'CI checks passed|no CI checks reported - still monitoring|no CI checks reported yet|checks failed|issues detected|CI checks running' \
    | tail -1)
  case "$marker" in
    *"checks passed"*|*"no CI checks reported - still monitoring"*) printf 'green' ;;
    *"no CI checks reported yet"*|*"checks failed"*|*"issues detected"*|*"CI checks running"*) printf 'not-ready' ;;
    *) printf 'unknown' ;;
  esac
}
# Coarse fallback when the bare `axi status` answer is not this branch's own
# matching run: either it names another branch (routine once several crews
# validate the same underlying repo concurrently - a worktree with its own
# active run reliably gets that run answered, even under concurrent load), or
# it names this branch's run but the strict head rule rejected it - a run that
# is parked, terminal, or executing with the daemon answered down, since an
# executing run whose daemon still answers binds before this fallback is
# reached. The ledger resolves every answer STRICTLY: it never accepts a row on
# branch name alone, so a head-tied row can re-bind such a record as working. The real
# run-listing command is the top-level `no-mistakes runs` (the `axi` surface
# has no runs-listing subcommand; tests/fm-crew-state.test.sh owns the
# 2026-07-02 dead-code incident history this fallback replaced).
# fm_nm_runs_status_for_worktree in bin/fm-nm-run-lib.sh is the ONE owner of
# the ledger format, the newest-row-decides rule, and the anchored
# pipeline-continuation recognition
# (model-routing-benchmark-hardening: an active fix round whose head object the
# task copy never fetched used to be rejected here, letting the older failed row
# answer as current), so both attribution routes share one rule.
# The same reader checks for conflicting run records when the AXI overview
# cannot identify this branch's run.
nm_runs_list() {
  nm_run runs --limit "$FM_CREW_STATE_RUNS_LIMIT"
}

# CREW_BRANCH is empty at detached HEAD (a just-spawned crew, or a scout's
# scratch worktree); with no branch there is no run to attribute to this crew.
# Scouts and secondmates never drive a no-mistakes validation of their own
# worktree (the lookup below skips them on $KIND alone), so this probe - and
# the git fork behind it - only runs when that lookup could actually use it.
CREW_BRANCH=''
if [ "$KIND" = ship ] && command -v no-mistakes >/dev/null 2>&1; then
  CREW_BRANCH=$(git -C "$WT" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
fi

# 0 if the active axi-status run's head field matches this worktree's code
# identity. Branch match is a precondition (caller). Rule owned by
# fm_nm_head_matches_worktree in bin/fm-nm-run-lib.sh.
nm_run_head_matches_worktree() {
  local run_head
  run_head=$(strip_quotes "$(nm_field head)")
  fm_nm_head_matches_worktree "$WT" "$run_head"
}

HAVE_RUN=0
# RUN_SOURCE distinguishes the two ways HAVE_RUN=1 can happen: "full" means
# $RUN_OUT is real `axi status` TOON with step/gate detail (including a
# same-branch run the strict head rule rejected but the ledger proved is this
# worktree's pipeline-owned continuation); "coarse" means only a bare status
# word came back from the runs-list fallback, so the run-step block below skips
# the TOON field parsing entirely for this crew.
RUN_SOURCE=full
NM_DAEMON_ANSWER=""
RUN_DEAD_DAEMON=""
COARSE_STATUS=""
SELECTED_RUN_ID=""
# Scouts and secondmates never drive a no-mistakes validation of their own
# worktree, so skip the lookup for them and read state from pane/log directly.
if [ "$KIND" = ship ] && [ -n "$CREW_BRANCH" ] && command -v no-mistakes >/dev/null 2>&1; then
  RUN_OUT=$(nm_run axi status)
  if [ "$(strip_quotes "$(printf '%s\n' "$RUN_OUT" | sed -n 's/^error: //p')")" = "repo not initialized (run 'no-mistakes init' first)" ]; then
    RUN_OUT=""
  fi
  if [ -n "$RUN_OUT" ]; then
    # The overview includes run ids and creation order, which the plain runs
    # listing omits. Keep the primary empty-call bound above: a nonresponding
    # CLI is not retried. Older CLI surfaces without the table retain the
    # coarse fallback below, but cannot turn a replacement into a vague live
    # verdict when its identity and gate cannot be read.
    overview_ok=1
    run_overview=$(fm_nm_run_checked "$WT" "$NM_TIMEOUT" axi) || overview_ok=0
    [ -n "$run_overview" ] || emit unreadable run-step "could not read the run inventory: \`no-mistakes axi\` returned nothing; run id: $(strip_quotes "$(nm_field id)")"
    run_choice=$(fm_nm_select_run "$CREW_BRANCH" "$run_overview" "$WT" "$NM_TIMEOUT")
    if [ "$overview_ok" != 1 ]; then
      case "$run_choice" in
        *'run ids: '*) overview_ids=${run_choice##*run ids: } ;;
        selected\|*)   overview_ids=${run_choice##*|} ;;
        *)             overview_ids="" ;;
      esac
      run_ids=$(strip_quotes "$(nm_field id)")
      [ -z "$overview_ids" ] || run_ids="${run_ids:+$run_ids, }$overview_ids"
      emit unreadable run-step "could not read the run inventory: \`no-mistakes axi\` failed; run ids: $run_ids"
    fi
    case "$run_choice" in
      unknown\|*)
        known_run_id=""
        if [ "$(strip_quotes "$(nm_field branch)")" = "$CREW_BRANCH" ]; then
          known_run_id=$(strip_quotes "$(nm_field id)")
        fi
        emit unreadable run-step "${run_choice#*|}${known_run_id:+; last reported run id: $known_run_id}"
        ;;
      selected\|*)
        IFS='|' read -r _ selected_id selected_status candidate_ids <<< "$run_choice"
        RUN_OUT=$(fm_nm_run_checked "$WT" "$NM_TIMEOUT" axi status --run "$selected_id") \
          || emit unreadable run-step "could not read the selected run: its own status read failed; run ids: $candidate_ids"
        if [ "$(strip_quotes "$(nm_field id)")" != "$selected_id" ] \
          || [ "$(strip_quotes "$(nm_field branch)")" != "$CREW_BRANCH" ]; then
          emit unreadable run-step "could not confirm the selected run: it answered with another id or branch; run ids: $candidate_ids"
        fi
        case "$(strip_quotes "$(nm_field status)")" in
          pending|running|fixing|ci|awaiting_approval|fix_review|completed|failed|cancelled|ci_monitor_interrupted) ;;
          *) emit unreadable run-step "could not settle the selected run's status: it reports a word this reader does not recognize; run ids: $candidate_ids" ;;
        esac
        if fm_nm_run_is_active "$RUN_OUT"; then current_class=live; else current_class=terminal; fi
        if [ "$(fm_nm_run_status_class "$selected_status")" != "$current_class" ]; then
          emit unreadable run-step "could not settle the selected run's status: its own record and the inventory disagree; run ids: $candidate_ids"
        fi
        if nm_run_head_matches_worktree || fm_nm_run_is_pipeline_owned_active "$RUN_OUT" \
          || { fm_nm_run_is_executing "$RUN_OUT" && ! nm_daemon_answered_down; }; then
          HAVE_RUN=1
        elif [ -z "$(fm_nm_resolve_commit "$WT" "$(strip_quotes "$(nm_field head)")")" ]; then
          if fm_nm_run_is_active "$RUN_OUT" \
            && [ "$(fm_nm_runs_status_for_worktree "$WT" "$CREW_BRANCH" "$(nm_runs_list)" "$(strip_quotes "$(nm_field head)")")" = running ]; then
            # The anchor PROVED code identity; only liveness can still fail, so
            # a dead daemon is reported as such rather than as an identity
            # failure, and a parked run keeps its gate and findings.
            HAVE_RUN=1
            if ! fm_nm_run_is_parked "$RUN_OUT" && nm_daemon_answered_down; then
              RUN_DEAD_DAEMON="could not verify this run: the no-mistakes daemon is unreachable, so its last record ($(strip_quotes "$(nm_field status)")) is unverified"
            fi
          else
            emit unreadable run-step "could not tie the selected run to this task copy: its head is not here and no ledger anchor proves it; run ids: $candidate_ids"
          fi
        fi
        SELECTED_RUN_ID=$selected_id
        ;;
    esac
    if [ "$HAVE_RUN" = 0 ] && [ -z "$SELECTED_RUN_ID" ]; then
      run_branch=$(strip_quotes "$(nm_field branch)")
      # Head equality, the pipeline-owned parked-run exemption, or executing
      # regardless of head: a live run on this branch is current even after a
      # rebase, and while the pipeline owns this branch a parked run binds
      # without the lane head being a git object here (fm_nm_run_is_executing
      # and fm_nm_run_is_pipeline_owned_active in bin/fm-nm-run-lib.sh). The
      # head-free route additionally needs the daemon not provably down, so a
      # record left saying `running` by a dead daemon stops answering once the
      # worktree moves off the run head.
      if [ -n "$run_branch" ] && [ "$run_branch" = "$CREW_BRANCH" ] \
        && { nm_run_head_matches_worktree || fm_nm_run_is_pipeline_owned_active "$RUN_OUT" \
          || { fm_nm_run_is_executing "$RUN_OUT" && ! nm_daemon_answered_down; }; }; then
        HAVE_RUN=1
        # Without run ids, contradictory liveness cannot prove precedence.
        # A live replacement also needs an id-addressed status read: a bare
        # "running" row cannot tell working from waiting at a gate.
        ledger_status=$(fm_nm_runs_status_for_worktree "$WT" "$CREW_BRANCH" "$(nm_runs_list)")
        if fm_nm_run_is_active "$RUN_OUT"; then
          if [ "$(fm_nm_run_status_class "$ledger_status")" = terminal ]; then
            emit unreadable run-step "could not settle this branch's run: the live record and the ledger disagree and the competing run has no id; run ids: $(strip_quotes "$(nm_field id)"), competing identity unavailable"
          fi
        else
          if [ "$(fm_nm_run_status_class "$ledger_status")" = live ]; then
            emit unreadable run-step "could not read the replacement run: the ledger reports a live one with no id; run ids: $(strip_quotes "$(nm_field id)"), replacement unavailable"
          elif [ -n "$ledger_status" ] \
            && [ "$ledger_status" != "$(strip_quotes "$(nm_field status)")" ] \
            && [ "$ledger_status" != "$(strip_quotes "$(nm_field outcome)")" ]; then
            COARSE_STATUS=$ledger_status
            RUN_SOURCE=coarse
          fi
        fi
      else
        # The active-or-most-recent run is for another branch, or it names this
        # branch with a head this copy cannot verify (a pipeline-advanced fix
        # round, or a rewritten tip). Deliberately nested inside
        # `[ -n "$RUN_OUT" ]`: an empty/timed-out primary call means the CLI
        # itself did not respond, so retrying it immediately with a second
        # bounded call would just double the wait for no better answer.
        COARSE_STATUS=$(fm_nm_runs_status_for_worktree "$WT" "$CREW_BRANCH" "$(nm_runs_list)")
        if [ -n "$COARSE_STATUS" ]; then
          HAVE_RUN=1
          # A branch-matching answer the strict rule rejected is this branch's
          # own current run once the ledger proves the pipeline-owned
          # continuation, so its axi TOON is the authoritative run detail
          # (RUN_SOURCE stays full); only a foreign-branch answer leaves
          # coarse status-word detail.
          [ "$run_branch" = "$CREW_BRANCH" ] || RUN_SOURCE=coarse
        fi
      fi
    fi
  fi
fi

# --- run-step authoritative path -------------------------------------------

if [ "$HAVE_RUN" = 1 ]; then
  RUN_STATE=working
  RUN_DETAIL=""
  CI_STEP_STATUS=""
  CI_LOG_STATE=""
  RUN_STATUS=""
  if [ -n "$RUN_DEAD_DAEMON" ]; then
    # ONE dead-instrument verdict for every route that reaches one. It is set,
    # not emitted, so the status-log reconciliation below still runs: an
    # unverified record must not silence the crew's own open decision.
    RUN_STATE=unreadable
    RUN_DETAIL=$RUN_DEAD_DAEMON
  elif [ "$RUN_SOURCE" = coarse ]; then
    # No step/gate detail is available from the plain runs list - only ever
    # working, done, failed, or unreadable. Gate detail requires the identity-aware
    # read above. The status event span remains independently available to the
    # supervisor through fm-classify-lib.sh's status_span_first_actionable.
    case "$COARSE_STATUS" in
      running) RUN_STATE=working; RUN_DETAIL="validating (background run)" ;;
      completed) RUN_STATE="done";  RUN_DETAIL="run completed" ;;
      failed)
        # The ledger row is terminal but the coarse path has no steps table
        # and no ci log, so the orphaned-monitor shape cannot be recognized
        # here. With the daemon provably down, the row is unverified evidence
        # from a dead instrument and must not read as work failure.
        if nm_daemon_probe_down; then
          RUN_STATE=unreadable
          RUN_DETAIL="could not verify this run: the no-mistakes daemon is unreachable, so its last ledger record (failed) is unverified"
        else
          RUN_STATE=failed; RUN_DETAIL="run failed"
        fi ;;
      cancelled) RUN_STATE=unknown; RUN_DETAIL="run cancelled: no verdict" ;;
      ci_monitor_interrupted) RUN_STATE=unknown; RUN_DETAIL="CI monitoring interrupted: no verdict" ;;
      *)         RUN_STATE=unreadable; RUN_DETAIL="could not settle this run's state: the ledger reports a status this reader does not recognize ($COARSE_STATUS)" ;;
    esac
  else
    status=$(strip_quotes "$(nm_field status)")
    RUN_STATUS=$status
    outcome=$(strip_quotes "$(nm_field outcome)")
    awaiting=$(printf '%s\n' "$RUN_OUT" | grep -E "$FM_NM_AWAITING_AGENT_RE" | head -1 || true)
    gate_status=$(nm_gate_status)
    has_gate=0
    nm_has_gate && has_gate=1

    if [ "$status" = ci_monitor_interrupted ] || [ "$outcome" = ci-monitor-interrupted ]; then
      RUN_STATE=unknown; RUN_DETAIL="CI monitoring interrupted: no verdict"
    elif [ -n "$outcome" ]; then
      case "$outcome" in
        passed|passed-with-override) RUN_STATE="done"; RUN_DETAIL=$(passed_pr_detail) ;;
        passed-with-skips) RUN_STATE="done"; RUN_DETAIL="$(passed_pr_detail) (publication/CI verification skipped)" ;;
        checks-passed) RUN_STATE="done"; RUN_DETAIL="checks green: PR ready for review" ;;
        failed)
          if nm_reclassify_failed_run_as_held_green; then :; else
            RUN_STATE=failed; RUN_DETAIL="run failed"
          fi ;;
        cancelled)
          if nm_reclassify_failed_run_as_held_green; then :; else
            RUN_STATE=unknown; RUN_DETAIL="run cancelled: no verdict"
          fi ;;
        *)             RUN_STATE=unreadable; RUN_DETAIL="could not settle this run's outcome: it reports a result this reader does not recognize ($outcome)" ;;
      esac
    elif [ -n "$awaiting" ] || [ "$status" = awaiting_approval ] || [ "$status" = fix_review ] || [ -n "$gate_status" ] || [ "$has_gate" = 1 ]; then
      if [ "$has_gate" = 1 ]; then
        gate=$(nm_gate_line_name)
      else
        gate=$(nm_gate_name)
      fi
      [ -n "$gate" ] || gate=$status
      [ -n "$gate" ] || gate=gate
      RUN_STATE=parked
      RUN_DETAIL="parked at $gate"
      gate_findings=$(nm_gate_findings)
      fcount=${gate_findings%%|*}
      if [ -z "$fcount" ]; then
        gate_row=$(nm_gate_step_row)
        fcount=${gate_row##*|}
        case "$fcount" in *[!0-9]*) fcount= ;; esac
      fi
      [ -n "$fcount" ] && RUN_DETAIL="$RUN_DETAIL: $fcount finding(s)"
      # Its own ${SEP} component, not free text inside the detail: consumers
      # compare a whole component for equality, so nothing a gate name or a
      # later note happens to contain can mint it.
      case "${gate_findings#*|}" in
        human) RUN_DETAIL="$RUN_DETAIL${SEP}$FM_GATE_HUMAN_DECISION" ;;
        undecided) RUN_DETAIL="$RUN_DETAIL${SEP}gate authority: undecided (could not establish current gate findings)" ;;
      esac
    else
      case "$status" in
        ci)             RUN_STATE=working; RUN_DETAIL="ci running" ;;
        running|fixing) RUN_STATE=working; RUN_DETAIL="validating ($status)" ;;
        completed)      RUN_STATE="done"; RUN_DETAIL="run completed" ;;
        failed)
          if nm_reclassify_failed_run_as_held_green; then :; else
            RUN_STATE=failed; RUN_DETAIL="run failed"
          fi ;;
        cancelled)
          if nm_reclassify_failed_run_as_held_green; then :; else
            RUN_STATE=unknown; RUN_DETAIL="run cancelled: no verdict"
          fi ;;
        "")             RUN_STATE=working; RUN_DETAIL="run active" ;;
        *)              RUN_STATE=working; RUN_DETAIL="run active ($status)" ;;
      esac
      if [ "$RUN_STATE" = working ]; then
        CI_STEP_STATUS=$(nm_effective_ci_step_status)
        case "$CI_STEP_STATUS" in
          running)
            CI_LOG_STATE=$(nm_ci_checks_state)
            if [ "$CI_LOG_STATE" = green ]; then
              RUN_STATE="done"
              RUN_DETAIL="checks green: PR ready for review (still monitoring for merge/close)"
              # The run's own PR URL makes this reading actionable even when
              # the worker never reported it and no pr= was recorded.
              ci_pr_url=$(strip_quotes "$(nm_field pr)")
              [ -z "$ci_pr_url" ] || RUN_DETAIL="$RUN_DETAIL: $ci_pr_url"
            fi
            ;;
          fixing)
            CI_LOG_STATE=not-ready
            ;;
        esac
      fi
    fi
  fi

  if [ "$RUN_STATE" = working ] && log_reports_ci_ready; then
    if [ "$RUN_SOURCE" = coarse ]; then
      emit_ship_status_done "run still monitoring PR"
    fi
    [ -n "$CI_STEP_STATUS" ] || CI_STEP_STATUS=$(nm_effective_ci_step_status)
    if [ "$RUN_STATUS" = fixing ]; then
      CI_LOG_STATE=not-ready
    elif [ "$CI_STEP_STATUS" = running ] && [ -z "$CI_LOG_STATE" ]; then
      CI_LOG_STATE=$(nm_ci_checks_state)
    elif [ "$CI_STEP_STATUS" = fixing ]; then
      CI_LOG_STATE=not-ready
    fi
    if [ "$CI_LOG_STATE" != not-ready ]; then
      emit_ship_status_done "run still monitoring PR"
    fi
  fi

  # Reconcile the status log. A needs-decision/blocked log line that the run-step
  # has moved past (anything but a genuinely parked run) is deterministically
  # stale: the gate resolved and the run resumed or finished.
  #
  # A refused or missing daemon socket is positive daemon-down evidence and
  # outranks any attributed run record, including a terminal one left behind
  # after the daemon stopped, but only while that blocker is itself the log's
  # LATEST recognized event: a later event of any kind means the crew has moved
  # on, and the attributed run is the better witness again. The evidence is
  # therefore read off that latest event, not off the reconciled declaration -
  # the two are the same line while the blocker is current, and when they differ
  # the open blocker is by definition no longer the log's tip. Other blocked
  # claims caused by a timed-out drive call are contradicted only when the run
  # reports recent activity; the answer is then to steer the crew to reattach
  # without touching the shared daemon.
  case "$LOG_VERB" in
    needs-decision|blocked)
      LOG_LATEST=$(last_status_line "$LOG")
      if [ "$LOG_VERB" = blocked ] \
        && [ "$(status_line_verb "$LOG_LATEST")" = blocked ] \
        && log_reports_daemon_socket_down "$LOG_LATEST"; then
        emit blocked status-log "$(status_line_note "$LOG_LATEST")${SEP}daemon socket down despite attributed run record"
      fi
      # An UNVERIFIED record cannot close an open decision. The crew observed
      # its gate or its blocker first hand; a record the dead instrument left
      # behind is the weaker witness, so the log answers and the unverified
      # record is reported as the reason rather than replacing it.
      LOG_TIP_STATE=$(fm_crew_log_state "$LOG_LINE")
      if [ -n "$RUN_DEAD_DAEMON" ]; then
        emit "$LOG_TIP_STATE" status-log "$(status_line_note "$LOG_LINE")${SEP}${RUN_DEAD_DAEMON}${SELECTED_RUN_ID:+${SEP}run: $SELECTED_RUN_ID}"
      fi
      if [ "$RUN_STATE" != parked ]; then
        if [ "$RUN_STATE" = working ]; then
          if [ "$LOG_VERB" = blocked ] \
            && log_claims_pipeline_unreachable "$LOG_LINE" \
            && { [ "$RUN_STATUS" = running ] || [ "$RUN_STATUS" = fixing ]; } \
            && nm_run_activity_is_recent; then
            RUN_DETAIL="$RUN_DETAIL${SEP}status-log superseded: run alive, not a daemon failure (steer reattach)"
          else
            RUN_DETAIL="$RUN_DETAIL${SEP}status-log superseded by active run"
          fi
        else
          RUN_DETAIL="$RUN_DETAIL${SEP}status-log superseded (run $RUN_STATE)"
        fi
      fi
      ;;
  esac

  # Export the pipeline's own recency verdict for the stale timer to recheck.
  # A coarse status word, parked gate or terminal run is never activity proof.
  if [ "$RUN_STATE" = working ] && [ "$RUN_SOURCE" = full ] \
    && fm_nm_run_is_executing "$RUN_OUT" \
    && nm_run_activity_is_recent; then
    RUN_DETAIL="$RUN_DETAIL${SEP}$FM_RUN_ACTIVITY_RECENT"
    [ -n "$SELECTED_RUN_ID" ] || SELECTED_RUN_ID=$(strip_quotes "$(nm_field id)")
  fi
  [ -z "$SELECTED_RUN_ID" ] || RUN_DETAIL="$RUN_DETAIL${SEP}run: $SELECTED_RUN_ID"
  emit "$RUN_STATE" run-step "$RUN_DETAIL"
fi

# --- idle-age short-circuit: skip the live probe for a long-parked crew ----
# A crew already declared paused or parked (fm_crew_log_state's verdict on the
# already-computed LOG_LINE - no new read), whose status log AND metadata have
# BOTH sat unchanged for FM_CREW_STATE_IDLE_SHORT_CIRCUIT_SECONDS (default
# 86400, 24h), skips every live probe below and reports that last known state
# with an explicit not-live-probed marker instead. This never fires for a crew
# that is working, blocked, done, failed, or newly dispatched (no status line
# yet - LOG_VERB empty): only a paused/parked verdict on a log and meta that
# have each been idle-enough qualifies, and recent activity on either file
# disqualifies it immediately. A resumed crew that never appends a new status
# line stays invisible for up to the threshold - the accepted trade-off named
# by the sizing report this short-circuit answers.
FM_CREW_STATE_IDLE_SHORT_CIRCUIT_SECONDS=${FM_CREW_STATE_IDLE_SHORT_CIRCUIT_SECONDS:-86400}
case "$FM_CREW_STATE_IDLE_SHORT_CIRCUIT_SECONDS" in
  ''|*[!0-9]*) FM_CREW_STATE_IDLE_SHORT_CIRCUIT_SECONDS=86400 ;;
esac
if [ -n "$LOG_VERB" ]; then
  IDLE_LOG_STATE=$(fm_crew_log_state "$LOG_LINE")
  case "$IDLE_LOG_STATE" in
    paused|parked)
      IDLE_LOG_MTIME=$(_fm_status_file_mtime "$LOG") || IDLE_LOG_MTIME=
      IDLE_META_MTIME=$(_fm_status_file_mtime "$META") || IDLE_META_MTIME=
      case "$IDLE_LOG_MTIME" in ''|*[!0-9]*) IDLE_LOG_MTIME= ;; esac
      case "$IDLE_META_MTIME" in ''|*[!0-9]*) IDLE_META_MTIME= ;; esac
      if [ -n "$IDLE_LOG_MTIME" ] && [ -n "$IDLE_META_MTIME" ]; then
        IDLE_NOW=$(date +%s)
        IDLE_LOG_AGE=$((IDLE_NOW - IDLE_LOG_MTIME))
        IDLE_META_AGE=$((IDLE_NOW - IDLE_META_MTIME))
        if [ "$IDLE_LOG_AGE" -ge "$FM_CREW_STATE_IDLE_SHORT_CIRCUIT_SECONDS" ] \
          && [ "$IDLE_META_AGE" -ge "$FM_CREW_STATE_IDLE_SHORT_CIRCUIT_SECONDS" ]; then
          emit "$IDLE_LOG_STATE" status-log \
            "$(status_line_note "$LOG_LINE")${SEP}not live-probed (idle ${IDLE_LOG_AGE}s)"
        fi
      fi
      ;;
  esac
fi

# --- fallback: no run attributed to this crew ------------------------------
# The run-step path above already handled any crew with a run, regardless of pane
# liveness, so a finished-but-pane-closed crew never reaches here. Down here there
# is no run to consult, so only positive evidence that the target is gone may
# read as death - a backend that failed to answer is unknown, never death, for
# both classifier-backed backends (tmux and herdr) - and every death-class
# verdict reports unknown rather than trusting a possibly-stale status log as
# the current state.
[ -n "$BACKEND_TARGET" ] || emit unknown none "no backend target recorded"
if ! pane_readable "$BACKEND_TARGET"; then
  # A failed probe is not itself evidence the pane is gone: the herdr CLI can
  # error or stall under load, and tmux can fail to be executed at all (a
  # trimmed PATH) or answer non-definitively, while the pane is alive - a busy
  # box would otherwise score dozens of live claims dead. Both backends own a
  # recovery-grade classifier (fm_backend_agent_state), which separates the
  # outcomes:
  #   missing - the endpoint is authoritatively absent: herdr's pane get
  #             answered pane_not_found; tmux's successful window inventory
  #             omitted the exact recorded window, or tmux gave one of its
  #             definitive no-session/no-server/no-socket responses (which
  #             fm_backend_tmux_agent_state owns as death, since fm-bootstrap
  #             and fm-session-start depend on it to license a respawn after a
  #             genuine server death - a socket-connection failure is NOT
  #             covered by the unknown-never-death rule above).
  #   dead    - the endpoint exists but confidently has no agent (herdr's agent
  #             get answered agent_not_found, or its registration lingers over a
  #             pane whose processes are nothing but shells - issue #4115;
  #             tmux's readable foreground process group is nothing but
  #             shells), still positive death evidence.
  #   alive   - the endpoint and its agent answered and only the heavy
  #             scrollback read failed, so the live state is classified by the
  #             normal flow below instead of being discarded.
  #   anything else - the cheap probes themselves failed to answer or
  #             contradicted themselves, which is unknown, never death.
  # Backends with no classifier (orca, zellij, and cmux all report unverified)
  # keep their historical capture-failure-means-gone reading.
  case "$TASK_BACKEND" in
    tmux|herdr) AGENT_STATE=$(fm_backend_agent_state "$TASK_BACKEND" "$BACKEND_TARGET") ;;
    *) AGENT_STATE=none ;;
  esac
  case "$TASK_BACKEND:$AGENT_STATE" in
    tmux:alive|herdr:alive)
      ;;
    tmux:missing|herdr:missing)
      emit unknown none "backend target gone: $BACKEND_TARGET"
      ;;
    tmux:dead|herdr:dead)
      emit unknown none "backend target gone: $BACKEND_TARGET (agent gone, pane shell remains)"
      ;;
    tmux:*|herdr:*)
      emit unknown none "backend unreachable ($TASK_BACKEND endpoint state: $AGENT_STATE)"
      ;;
    *)
      emit unknown none "backend target gone: $BACKEND_TARGET"
      ;;
  esac
fi

# Terminal secondmates idle on their own watcher (idle pane = healthy), so
# their state comes from the status log. T3 has a native per-thread run state,
# which answers current activity without claiming recovery-grade process life.
# Only an exact busy verdict reports working here, and only an exact idle
# verdict permits the status-log fallback below. Missing, malformed, stale, or
# unverified semantic state remains unknown.
if [ "$KIND" != secondmate ] || [ "$TASK_BACKEND" = t3 ]; then
  CREW_PANE_TAIL=$(crew_pane_tail "$BACKEND_TARGET")
  BUSY_VERDICT=$(crew_busy_verdict "$BACKEND_TARGET" "$CREW_PANE_TAIL")
  # An exact busy verdict is read first and answers on its own: a pane that is
  # provably working has moved past whatever its tail still shows.
  case "${BUSY_VERDICT%% *}" in
    busy) emit working pane "harness busy (${BUSY_VERDICT#* })" ;;
  esac
  # Everything else is a pane that is NOT PROVABLY WORKING, which is the same
  # rule the watcher's own busy gate applies (window_is_busy), and the vendor's
  # own wall banner in that pane is positive crew evidence rather than a reader
  # verdict. Deliberately not narrowed to the exact `idle` verdict: Codex has no
  # verified semantic busy source at all (fm_busy_codex_semantic_source), so
  # every stopped Codex worker reads `unknown codex-unverified` - the exact
  # vendor whose credit wall this exists for - and an idle-only gate would be
  # unreachable for it. The quality of that liveness evidence is reported in the
  # detail instead of being hidden, and `busy` above is still never crossed.
  # Reaching here at all already proves no run step answered for this crew,
  # which is what keeps an automatic move off a live pipeline.
  if QUOTA_WALL=$(fm_quota_wall_detect "$HARNESS" "$CREW_PANE_TAIL"); then
    read -r QUOTA_WALL_VENDOR QUOTA_WALL_CLASS QUOTA_WALL_NEEDLE <<< "$QUOTA_WALL"
    QUOTA_WALL_PROFILE=$(meta_value "${QUOTA_WALL_VENDOR}_seat")
    emit "$FM_QUOTA_WALL_STATE" pane \
      "$(fm_quota_wall_detail "$QUOTA_WALL_VENDOR" "$QUOTA_WALL_CLASS" "$QUOTA_WALL_NEEDLE")${SEP}harness state: $BUSY_VERDICT${SEP}seat profile: ${QUOTA_WALL_PROFILE:-(ambient default login)}"
  fi
  case "${BUSY_VERDICT%% *}" in
    idle) ;;
    *) emit unknown pane "harness state unavailable ($BUSY_VERDICT)" ;;
  esac
fi

# Fall back to the resolved status declaration, but ONLY when its verb maps to a real
# run-state. A decision-closing event - resolved: (fm-classify-lib.sh's
# FM_CLASSIFY_RESOLVE_VERB), and any future decision-only sibling - is NOT a state:
# it exists solely to CLOSE a keyed decision in the durable fold, so a trailing
# resolved: must never become the current state or leak its resolution prose as the
# detail. Skipping it lets a just-resolved idle crew (typically a secondmate, which
# has no busy check above) fall through to the idle default instead of rendering
# `unknown` with the resolution note as `doing`. fm_crew_log_state is the single owner of
# the verb->state mapping (including the configurable paused verb), so reusing its
# `unknown` verdict as the "not a state" test needs no second verb list here.
if [ -n "$LOG_VERB" ]; then
  if [ "$LOG_VERB" = "done" ]; then
    emit_ship_status_done
  fi
  LOG_STATE=$(fm_crew_log_state "$LOG_LINE")
  if [ "$LOG_STATE" != unknown ]; then
    emit "$LOG_STATE" status-log "$(status_line_note "$LOG_LINE")"
  fi
fi

emit unknown none "no current-state source available"
