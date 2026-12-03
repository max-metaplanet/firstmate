#!/usr/bin/env bash
# Regression test for the fm-spawn.sh treehouse-get worktree-detection settle
# loop and acquisition safety.
#
# On some tmux/WSL setups a brand-new window's pane_current_path transiently
# reports a stale, unrelated-but-real path on the very first poll, before the
# pane actually settles into the worktree treehouse get moved it to. That stale
# path still passes the loop's "differs from the project" check and
# validate_spawn_worktree's "is a real, distinct worktree" check (it IS a real
# git checkout, just the wrong one), so a naive single-read loop silently
# records the wrong worktree= in state/<id>.meta. This test simulates that
# transient-then-settled pane_current_path sequence with a fake tmux and
# asserts the recorded worktree resolves to the real, settled worktree, never
# the stale first read.
#
# The same loop has a second transient to survive: `treehouse get` reports the
# REPOSITORY's primary checkout as its own cwd while it is still preparing a
# slot. From a linked spawning home that path is not the project, so a poll
# comparing only against the project adopted it and the isolation guard then
# refused the launch. The cases below cover both the transient and the pane
# that never leaves the primary at all.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-worktree-settle)

# make_settle_fakebin <dir> builds a fake tmux whose `#{pane_current_path}`
# query returns FM_FAKE_PANE_STALE for the first FM_FAKE_PANE_STALE_READS
# calls, then FM_FAKE_PANE_PATH forever after - reproducing a pane that
# transiently reports a stale cwd before settling into the real worktree.
make_settle_fakebin() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
window_file="${FM_FAKE_PANE_COUNTFILE:?FM_FAKE_PANE_COUNTFILE unset}.window"

# 0 while treehouse get still owns the pane, including before its pid exists.
# A zombie counts as stopped: cancellation treats that state as reaped.
pane_held_by_get() {
  local getpid getstat
  getpid=$(cat "${FM_FAKE_GET_LOG}.pid" 2>/dev/null || true)
  [ -n "$getpid" ] || return 0
  getstat=$(ps -p "$getpid" -o stat= 2>/dev/null || true)
  case "$getstat" in ''|*Z*) return 1 ;; *) return 0 ;; esac
}

case "$*" in
  *"#{pane_current_path}"*)
    countfile="${FM_FAKE_PANE_COUNTFILE:?FM_FAKE_PANE_COUNTFILE unset}"
    n=0
    [ -f "$countfile" ] && n=$(cat "$countfile")
    n=$((n + 1))
    printf '%s\n' "$n" > "$countfile"
    if [ "$n" -le "${FM_FAKE_PANE_STALE_READS:-0}" ]; then
      printf '%s\n' "${FM_FAKE_PANE_STALE:-}"
    elif [ "${FM_FAKE_PANE_FOLLOWS_CD:-0}" = 1 ]; then
      # While get is alive the pane is inside its subshell. Once that process
      # is gone, only a cd sent to the shell that remains moves the pane.
      if pane_held_by_get; then
        printf '%s\n' "${FM_FAKE_PANE_PATH:-}"
      elif [ -s "$countfile.cd" ]; then
        cat "$countfile.cd"
      else
        printf '%s\n' "${FM_FAKE_PANE_START:-}"
      fi
    else
      printf '%s\n' "${FM_FAKE_PANE_PATH:-}"
    fi
    exit 0
    ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  list-windows) [ ! -s "$window_file" ] || cat "$window_file"; exit 0 ;;
  new-window)
    name=
    previous=
    for arg in "$@"; do
      [ "$previous" = -n ] && name=$arg
      previous=$arg
    done
    printf '%s\n' "$name" > "$window_file"
    exit 0 ;;
  kill-window) : > "$window_file"; exit 0 ;;
  has-session|new-session) exit 0 ;;
  send-keys)
    if [ "${FM_FAKE_EXEC_GET:-0}" = 1 ]; then
      for arg in "$@"; do
        case "$arg" in
          bash\ *get.sh*)
            (/bin/sleep "${FM_FAKE_GET_QUEUE_DELAY:-0}"; /bin/bash -c "$arg") </dev/null >"$FM_FAKE_GET_LOG" 2>&1 &
            ;;
          cd\ --\ *)
            if [ "${FM_FAKE_REENTER_FAIL:-0}" = 1 ] && [ -e "$FM_FAKE_GET_LOG.leased" ]; then
              exit 1
            fi
            if [ "${FM_FAKE_PANE_FOLLOWS_CD:-0}" = 1 ] && ! pane_held_by_get; then
              dest=${arg#cd -- }
              dest=${dest%% Enter}
              dest=${dest#\'}
              dest=${dest%\'}
              printf '%s\n' "$dest" > "${FM_FAKE_PANE_COUNTFILE}.cd"
            fi
            ;;
          '. '*launch*.sh*)
            if [ -n "${FM_FAKE_WORKER_OUTPUT:-}" ]; then
              printf 'worker work\n' > "$FM_FAKE_WORKER_OUTPUT"
            fi
            ;;
        esac
      done
    fi
    exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  fm_fake_exit0 "$fakebin" treehouse
  fm_test_fake_quota_unavailable "$fakebin"
  printf '%s\n' "$fakebin"
}

# make_settle_case <name> <id> <stale_reads> builds a home, a primary project
# with a real worktree (the eventual settled path), and a separate real git
# repo standing in for the stale path (a real checkout of something else
# entirely, distinct from both the project and the worktree - mirroring the
# live incident where the stale read was another real firstmate home).
make_settle_case() {
  local name=$1 id=$2 stale_reads=$3 case_dir home proj wt stale fakebin countfile
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  stale="$case_dir/stale-other-checkout"
  countfile="$case_dir/pane-call-count"
  fakebin=$(make_settle_fakebin "$case_dir/fake")
  mkdir -p "$home/data" "$home/projects" "$home/state" "$home/config"
  printf 'codex\n' > "$home/config/crew-harness"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  fm_git_init_commit "$stale"
  mkdir -p "$home/data/$id"
  cat > "$home/data/$id/brief.md" <<EOF
# Task
## Captain's intent
Exercise settled-worktree detection for $id.

## Firstmate spec
Record only the pane's stable worktree.

# Definition of done
Delivery contract: mode=no-mistakes
Ship branch: chore/no-ticket-$id
Ticket: no-ticket
Commit type: chore
EOF
  touch "$home/state/.last-watcher-beat"
  printf '%s\n' "$case_dir|$home|$proj|$wt|$stale|$fakebin|$countfile|$stale_reads"
}

read_settle_record() {
  IFS='|' read -r _ HOME_DIR PROJ_DIR WT_DIR STALE_DIR FAKEBIN_DIR COUNTFILE STALE_READS <<EOF
$1
EOF
}

run_settle_spawn() {
  local id=$1
  fm_test_seat_sealed "$HOME_DIR/user-home" \
    env FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" \
    FM_FAKE_PANE_PATH="$WT_DIR" FM_FAKE_PANE_STALE="$STALE_DIR" \
    FM_FAKE_PANE_STALE_READS="$STALE_READS" FM_FAKE_PANE_COUNTFILE="$COUNTFILE" \
    PATH="$FAKEBIN_DIR:$PATH" \
    "$SPAWN" "$id" "$PROJ_DIR" --mode no-mistakes --yolo off --ticket no-ticket --commit-type chore 2>&1
}

# A single stale first read (the exact incident) must not be accepted: the
# loop should keep polling until two consecutive reads agree, landing on the
# real settled worktree instead.
test_single_stale_first_read_is_not_accepted() {
  local rec id out status
  id=settle-single-stale-z1
  rec=$(make_settle_case settle-single "$id" 1)
  read_settle_record "$rec"

  out=$(run_settle_spawn "$id")
  status=$?
  expect_code 0 "$status" "spawn should succeed once the pane settles"
  assert_contains "$out" "spawned $id" "spawn did not report success"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" \
    "meta did not record the settled worktree"
  assert_no_grep "worktree=$STALE_DIR" "$HOME_DIR/state/$id.meta" \
    "meta wrongly recorded the transient stale path as the worktree"
  pass "a single transient stale pane_current_path read is not accepted as the worktree"
}

# A pane that reports the real worktree from the very first read costs exactly
# one confirming read - not a whole extra polling cycle on top of it. Counting
# the pane reads measures the loop itself; wall-clock time would fold in every
# other cost of a spawn (fetch, trust registration) and drift with the machine.
test_already_settled_pane_costs_one_confirm_read() {
  local rec id out status reads
  id=settle-already-settled-z2
  rec=$(make_settle_case settle-already-settled "$id" 0)
  read_settle_record "$rec"

  out=$(run_settle_spawn "$id")
  status=$?
  expect_code 0 "$status" "spawn should succeed when the pane is already settled"$'\n'"$out"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" \
    "meta did not record the already-settled worktree"
  reads=$(cat "$COUNTFILE")
  [ "$reads" -eq 3 ] || fail "already-settled pane took $reads reads to confirm - expected the first read, one confirmation, and the launch-boundary cwd check"
  pass "an already-settled pane confirms on the next read, not a whole extra cycle"
}

# make_primary_case <name> <id> <stale_reads> builds the linked-home shape: the
# spawning project is itself a LINKED worktree of the repository, and the path
# the pane transiently reports is that repository's PRIMARY checkout. `treehouse
# get` reports the repository it is preparing a slot from as its own cwd while
# it is still fetching and checking out, so the pane reads the primary for the
# first seconds. The primary is not the spawning project, so a poll that only
# compares against the project accepts it as the worktree, and the isolation
# guard then refuses the launch even though treehouse went on to enter a real
# slot. The settled path is a second linked worktree of the same repository.
make_primary_case() {
  local name=$1 id=$2 stale_reads=$3 case_dir home primary proj wt fakebin countfile
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  primary="$case_dir/primary"
  proj="$case_dir/mate"
  wt="$case_dir/slot"
  countfile="$case_dir/pane-call-count"
  fakebin=$(make_settle_fakebin "$case_dir/fake")
  fm_test_spawn_home "$home" codex
  fm_git_worktree "$primary" "$proj" "mate-$name"
  git -C "$primary" worktree add --quiet -b "slot-$name" "$wt"
  fm_test_spawn_ship_brief "$home" "$id" "Exercise primary-checkout transient detection for $id."
  printf '%s\n' "$case_dir|$home|$proj|$wt|$primary|$fakebin|$countfile|$stale_reads"
}

# The exact incident: the pane reports the repository primary for the first
# reads, then settles into the slot treehouse actually created. The primary must
# never be adopted as the worktree, so the spawn lands on the settled slot.
test_transient_primary_checkout_is_not_accepted() {
  local rec id out status
  id=settle-primary-transient-z3
  rec=$(make_primary_case settle-primary-transient "$id" 3)
  read_settle_record "$rec"
  fm_test_fake_sleep_noop "$FAKEBIN_DIR"

  out=$(run_settle_spawn "$id")
  status=$?
  expect_code 0 "$status" "spawn should succeed once the pane leaves the primary checkout"$'\n'"$out"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" \
    "meta did not record the settled worktree"
  assert_no_grep "worktree=$STALE_DIR" "$HOME_DIR/state/$id.meta" \
    "meta wrongly recorded the repository primary checkout as the worktree"
  pass "a transient primary-checkout pane read is not accepted as the worktree"
}

# A pane that never leaves the primary checkout must still fail at the deadline
# rather than waiting forever or recording the primary.
test_primary_checkout_that_never_settles_fails_at_the_deadline() {
  local rec id out status
  id=settle-primary-stuck-z4
  rec=$(make_primary_case settle-primary-stuck "$id" 100000)
  read_settle_record "$rec"
  fm_test_fake_sleep_noop "$FAKEBIN_DIR"

  out=$(FM_TREEHOUSE_GET_TIMEOUT=2 run_settle_spawn "$id")
  status=$?
  [ "$status" -ne 0 ] || fail "spawn accepted a pane that never left the primary checkout"$'\n'"$out"
  assert_contains "$out" "did not enter an isolated worktree" \
    "spawn did not explain that the pane never reached an isolated worktree"
  assert_contains "$out" "$STALE_DIR" \
    "the refusal did not name the path the pane kept reporting"
  assert_contains "$out" "repository's primary checkout" \
    "the refusal did not say why that path was rejected"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "refused spawn published task metadata"
  pass "a pane stuck on the primary checkout fails loudly at the deadline"
}

test_unborn_head_project_is_refused_at_once() {
  local rec id out status started elapsed
  id=settle-unborn-head-z5
  rec=$(make_settle_case settle-unborn "$id" 0)
  read_settle_record "$rec"
  PROJ_DIR="$TMP_ROOT/settle-unborn/unborn-project"
  git init -q "$PROJ_DIR"

  started=$SECONDS
  out=$(run_settle_spawn "$id")
  status=$?
  elapsed=$((SECONDS - started))
  expect_code 1 "$status" "spawn into a project with no commit should be refused"
  assert_contains "$out" "unborn HEAD" "the refusal did not name the unborn HEAD cause"
  assert_contains "$out" "make one commit" "the refusal did not name the remedy"
  [ "$elapsed" -lt 30 ] || fail "refusal took ${elapsed}s instead of failing before the treehouse wait"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "refused spawn published task metadata"
  [ -z "$(git -C "$PROJ_DIR" rev-list --all 2>/dev/null)" ] || fail "spawn committed into the project"
  pass "a project with an unborn HEAD is refused at once with its cause named"
}

test_slow_acquisition_survives_the_old_poll_limit() {
  local rec id out status
  id=settle-slow-get-z6
  rec=$(make_primary_case settle-slow-get "$id" 65)
  read_settle_record "$rec"
  fm_test_fake_sleep_noop "$FAKEBIN_DIR"
  out=$(run_settle_spawn "$id")
  status=$?
  expect_code 0 "$status" "spawn must allow an acquisition beyond 60 polls"$'\n'"$out"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" "slow acquisition recorded the wrong worktree"
  pass "an acquisition past the old 60-poll limit succeeds"
}

test_copied_gitdir_is_refused_before_refresh() {
  local rec id out status before
  id=settle-alias-z7
  rec=$(make_settle_case settle-alias "$id" 0)
  read_settle_record "$rec"
  before=$(git -C "$WT_DIR" rev-parse HEAD)
  mkdir "$WT_DIR-copy"
  cp "$WT_DIR/.git" "$WT_DIR-copy/.git"
  WT_DIR="$WT_DIR-copy"
  out=$(run_settle_spawn "$id")
  status=$?
  [ "$status" -ne 0 ] || fail "spawn accepted a copied worktree sharing another worktree's gitdir"
  assert_contains "$out" "gitdir" "alias refusal did not explain the shared gitdir"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "aliased candidate published task metadata"
  [ "$(git -C "$WT_DIR" rev-parse HEAD)" = "$before" ] || fail "alias refusal moved the shared HEAD"
  [ -f "$WT_DIR/.git" ] || fail "alias refusal removed the candidate"
  pass "a copied gitdir is refused without moving HEAD or deleting the copy"
}

test_timeout_stops_get_and_its_copy_process() {
  local rec id out status pid stat file
  id=settle-timeout-z8
  rec=$(make_primary_case settle-timeout "$id" 100000)
  read_settle_record "$rec"
  cat > "$FAKEBIN_DIR/treehouse" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" > "$FM_FAKE_GET_LOG.pid"
/bin/bash -c 'printf "%s\n" "$$" > "$FM_FAKE_GET_LOG.child"; /bin/sleep 6; touch "$FM_FAKE_GET_LOG.late-copy"' &
wait
SH
  out=$(FM_TREEHOUSE_GET_TIMEOUT=3 FM_FAKE_EXEC_GET=1 FM_FAKE_GET_LOG="$COUNTFILE.get" run_settle_spawn "$id")
  status=$?
  [ "$status" -ne 0 ] || fail "spawn accepted an acquisition that never settled"
  assert_contains "$out" "within 3s" "timeout refusal did not name its configured bound"
  assert_contains "$out" "pending acquisition stopped" "timeout did not confirm cancellation"$'\n'"$out"
  for file in "$COUNTFILE.get.pid" "$COUNTFILE.get.child"; do
    [ -s "$file" ] || fail "timeout test never started its acquisition/copy process"
    pid=$(cat "$file")
    stat=$(ps -p "$pid" -o stat= 2>/dev/null || true)
    case "$stat" in ''|*Z*) ;; *) fail "timeout left process $pid running ($stat)" ;; esac
  done
  /bin/sleep 4
  [ ! -e "$COUNTFILE.get.late-copy" ] || fail "timed-out get left a late physical copy"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "timed-out spawn published task metadata"
  pass "timeout stops get and its pending copy subprocess before a late copy can appear"
}

test_canonical_slot_with_an_aliased_neighbor_is_refused() {
  local rec id out status case_dir before
  id=settle-alias-neighbor-z10
  rec=$(make_settle_case settle-alias-neighbor "$id" 0)
  read_settle_record "$rec"
  case_dir=${COUNTFILE%/*}
  mkdir -p "$case_dir/pool/1" "$case_dir/pool/2/project"
  git -C "$PROJ_DIR" worktree add --quiet --detach "$case_dir/pool/1/project" HEAD
  WT_DIR="$case_dir/pool/1/project"
  cp "$WT_DIR/.git" "$case_dir/pool/2/project/.git"
  printf '{}\n' > "$case_dir/pool/treehouse-state.json"
  before=$(git -C "$WT_DIR" reflog)
  out=$(run_settle_spawn "$id")
  status=$?
  [ "$status" -ne 0 ] || fail "spawn accepted a canonical slot whose neighbor shares its gitdir"
  assert_contains "$out" "shares gitdir" "canonical slot refusal did not explain the alias"
  assert_contains "$out" "$case_dir/pool/2/project" "alias refusal did not identify the other copy"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "aliased canonical slot published metadata"
  [ "$(git -C "$WT_DIR" reflog)" = "$before" ] || fail "alias refusal reset the shared HEAD"
  [ -f "$case_dir/pool/2/project/.git" ] || fail "alias refusal deleted the other copy"
  pass "a canonical slot is refused when another physical pool slot aliases its gitdir"
}

# A blocking `treehouse get` whose pid and a child pid are recorded where the
# spawn's own cancellation can see them. /bin/sleep is intentional: the test
# PATH's sleep stand-in must not shorten the process the assertion reaps.
install_blocking_get() {  # <fakebin>
  local fakebin=$1
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" > "$FM_FAKE_GET_LOG.pid"
/bin/bash -c 'printf "%s\n" "$$" > "$FM_FAKE_GET_LOG.child"; exec /bin/sleep 30' &
wait
SH
  chmod +x "$fakebin/treehouse"
}

# Observable invariant: after spawn returns, neither the acquisition nor the
# copy it started is still running. A failure here kills the leftovers so the
# suite does not add to the leak it is proving.
assert_acquisition_reaped() {  # <log>
  local log=$1 file pid stat
  for file in "$log.pid" "$log.child"; do
    [ -s "$file" ] || fail "spawn never started its treehouse get ($file)"
    pid=$(cat "$file")
    stat=$(ps -p "$pid" -o stat= 2>/dev/null || true)
    case "$stat" in
      ''|*Z*) ;;
      *)
        kill -KILL "$pid" 2>/dev/null || true
        fail "spawn left treehouse get process $pid running ($stat)"
        ;;
    esac
  done
}

# A spawn that finishes, and one that dies after the pane has already entered
# the slot, must not leave `treehouse get` running. The lost-claim case is the
# slot race: the record used to be discarded at the moment the pane looked
# settled, so the exit that refuses the claim never stopped the get.
test_finished_or_lost_claim_reaps_treehouse_get() {
  local rec id out status log seed mode cd_seen
  seed=20261203
  # Fixed seed, both transitions, order mixed so the invariant is not tied to
  # one scripted sequence. Print the seed with any failure above.
  mode=$(awk -v seed="$seed" 'BEGIN { srand(seed); print int(rand() * 2) }')
  [ "$mode" = 0 ] || [ "$mode" = 1 ] || fail "seed $seed did not choose a transition"
  for mode in "$mode" $((1 - mode)); do
    if [ "$mode" = 0 ]; then
      id=settle-reap-finished-z11
      rec=$(make_settle_case settle-reap-finished "$id" 0)
      read_settle_record "$rec"
      fm_test_fake_sleep_noop "$FAKEBIN_DIR"
      log="$COUNTFILE.get"
      install_blocking_get "$FAKEBIN_DIR"
      out=$(FM_FAKE_EXEC_GET=1 FM_FAKE_GET_LOG="$log" FM_FAKE_PANE_FOLLOWS_CD=1 \
        FM_FAKE_PANE_START="$PROJ_DIR" run_settle_spawn "$id")
      status=$?
      expect_code 0 "$status" "a settled spawn should finish (seed $seed)"$'\n'"$out"
      assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" \
        "a finished spawn did not record its worktree"
      cd_seen=$(cat "$COUNTFILE.cd" 2>/dev/null || true)
      [ "$cd_seen" = "$WT_DIR" ] || fail "finished spawn left the pane in '${cd_seen:-nowhere}' after treehouse get stopped (seed $seed)"
      assert_acquisition_reaped "$log"
    else
      id=settle-reap-claim-z12
      rec=$(make_settle_case settle-reap-claim "$id" 0)
      read_settle_record "$rec"
      fm_test_fake_sleep_noop "$FAKEBIN_DIR"
      case_dir=${COUNTFILE%/*}
      mkdir -p "$case_dir/pool/1"
      git -C "$PROJ_DIR" worktree add --quiet --detach "$case_dir/pool/1/project" HEAD
      WT_DIR="$case_dir/pool/1/project"
      printf '{}\n' > "$case_dir/pool/treehouse-state.json"
      mkdir -p "$case_dir/pool/1/.fm-slot-owner"
      log="$COUNTFILE.get"
      install_blocking_get "$FAKEBIN_DIR"
      out=$(FM_FAKE_EXEC_GET=1 FM_FAKE_GET_LOG="$log" run_settle_spawn "$id")
      status=$?
      [ "$status" -ne 0 ] || fail "spawn accepted a slot whose claim is not a file (seed $seed)"$'\n'"$out"
      assert_contains "$out" "could not claim" "a lost slot claim did not refuse"$'\n'"$out"
      [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "a lost slot claim published metadata"
      assert_acquisition_reaped "$log"
    fi
  done
  pass "a finished spawn and a lost slot claim both reap treehouse get (seed $seed)"
}

test_timeout_prevents_a_queued_get_from_starting() {
  local rec id out status
  id=settle-queued-z9
  rec=$(make_primary_case settle-queued "$id" 100000)
  read_settle_record "$rec"
  cat > "$FAKEBIN_DIR/treehouse" <<'SH'
#!/usr/bin/env bash
touch "$FM_FAKE_GET_LOG.started"
SH
  out=$(FM_TREEHOUSE_GET_TIMEOUT=1 FM_FAKE_EXEC_GET=1 FM_FAKE_GET_QUEUE_DELAY=4 \
    FM_FAKE_GET_LOG="$COUNTFILE.get" run_settle_spawn "$id")
  status=$?
  [ "$status" -ne 0 ] || fail "spawn accepted a queued acquisition"
  /bin/sleep 5
  [ ! -e "$COUNTFILE.get.started" ] || fail "queued get began after the timeout refusal"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "queued acquisition published metadata"
  pass "a queued get cannot start after timeout"
}

test_failed_spawn_returns_lease_only_before_launch() {
  local rec id out status case_dir phase real_axi
  real_axi=$(command -v tasks-axi) || fail "lease rollback test requires tasks-axi"
  for phase in before after lease-failed; do
    id="settle-lease-$phase-z13"
    rec=$(make_settle_case "settle-lease-$phase" "$id" 0)
    read_settle_record "$rec"
    fm_test_fake_sleep_noop "$FAKEBIN_DIR"
    case_dir=${COUNTFILE%/*}
    mkdir -p "$case_dir/pool/1"
    git -C "$PROJ_DIR" worktree add --quiet --detach "$case_dir/pool/1/project" HEAD
    WT_DIR="$case_dir/pool/1/project"
    printf '{"worktrees":[{"name":"1","path":"%s","leased":false}]}\n' "$WT_DIR" \
      > "$case_dir/pool/treehouse-state.json"
    cat > "$FAKEBIN_DIR/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --root ]; then shift 2; fi
case "${1:-}" in
  get)
    printf '%s\n' "$$" > "$FM_FAKE_GET_LOG.pid"
    /bin/bash -c 'printf "%s\n" "$$" > "$FM_FAKE_GET_LOG.child"; exec /bin/sleep 30' &
    wait
    ;;
  status) printf '[{"name":"1","path":"%s"}]\n' "$FM_FAKE_PANE_PATH" ;;
  lease)
    touch "$FM_FAKE_GET_LOG.lease-attempted"
    [ "${FM_FAKE_LEASE_FAIL:-0}" != 1 ] || exit 1
    touch "$FM_FAKE_GET_LOG.leased"
    ;;
  return)
    touch "$FM_FAKE_GET_LOG.returned"
    rm -f "$FM_FAKE_GET_LOG.leased" "$FM_FAKE_WORKER_OUTPUT"
    ;;
esac
SH
    chmod +x "$FAKEBIN_DIR/treehouse"
    if [ "$phase" = after ]; then
      fm_test_tasks_toml "$HOME_DIR/.tasks.toml"
      printf '# Backlog\n\n## In flight\n\n## Queued\n\n## Done\n' > "$HOME_DIR/data/backlog.md"
      "$real_axi" add "$id" "lease rollback" --kind ship --file "$HOME_DIR/data/backlog.md" >/dev/null
      cat > "$FAKEBIN_DIR/tasks-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = start ]; then
  printf 'start\n' >> "$FM_FAKE_GET_LOG.commit-attempts"
  exit 1
fi
exec "$FM_FAKE_REAL_TASKS_AXI" "$@"
SH
      chmod +x "$FAKEBIN_DIR/tasks-axi"
    fi
    out=$(FM_FAKE_EXEC_GET=1 FM_FAKE_GET_LOG="$COUNTFILE.get" \
      FM_FAKE_WORKER_OUTPUT="$WT_DIR/worker-output" FM_FAKE_REAL_TASKS_AXI="$real_axi" \
      FM_FAKE_LEASE_FAIL="$([ "$phase" = lease-failed ] && printf 1 || printf 0)" \
      FM_FAKE_REENTER_FAIL="$([ "$phase" = before ] && printf 1 || printf 0)" \
      run_settle_spawn "$id")
    status=$?
    [ "$status" -ne 0 ] || fail "$phase-launch failure unexpectedly succeeded"$'\n'"$out"
    assert_acquisition_reaped "$COUNTFILE.get"
    [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "$phase-launch rollback retained metadata"$'\n'"$out"
    if [ "$phase" = before ]; then
      [ -e "$COUNTFILE.get.returned" ] || fail "pre-launch rollback did not return its lease"$'\n'"$out"
      [ ! -e "$COUNTFILE.get.leased" ] || fail "pre-launch rollback retained its lease"
      [ ! -e "$WT_DIR/worker-output" ] || fail "pre-launch refusal delivered the worker"
    elif [ "$phase" = after ]; then
      assert_contains "$out" "could not be moved to In flight" "failure did not reach backlog commit"
      [ "$(wc -l < "$COUNTFILE.get.commit-attempts")" -eq 2 ] || fail "did not exercise both commit attempts"
      [ -e "$COUNTFILE.get.leased" ] || fail "post-launch rollback released the worker's lease"
      [ ! -e "$COUNTFILE.get.returned" ] || fail "post-launch rollback returned the worker's worktree"
      [ "$(cat "$WT_DIR/worker-output")" = 'worker work' ] || fail "post-launch rollback destroyed worker output"
    else
      assert_contains "$out" "could not durably lease" "spawn did not report lease failure"
      assert_contains "$out" "pending acquisition stopped" "failed lease did not confirm get cancellation"
      [ -e "$COUNTFILE.get.lease-attempted" ] || fail "failed-lease case never attempted a lease"
      [ ! -e "$COUNTFILE.get.leased" ] || fail "failed lease was recorded as successful"
      [ ! -e "$COUNTFILE.get.returned" ] || fail "failed lease returned an unleased worktree"
      [ ! -e "$WT_DIR/worker-output" ] || fail "failed lease delivered the worker"
    fi
  done
  pass "failed leases reap get and failed spawns return leases only before launch"
}

test_failed_spawn_returns_lease_only_before_launch
test_slow_acquisition_survives_the_old_poll_limit
test_copied_gitdir_is_refused_before_refresh
test_timeout_stops_get_and_its_copy_process
test_timeout_prevents_a_queued_get_from_starting
test_finished_or_lost_claim_reaps_treehouse_get
test_canonical_slot_with_an_aliased_neighbor_is_refused
test_single_stale_first_read_is_not_accepted
test_already_settled_pane_costs_one_confirm_read
test_transient_primary_checkout_is_not_accepted
test_primary_checkout_that_never_settles_fails_at_the_deadline
test_unborn_head_project_is_refused_at_once

echo "# all fm-spawn-worktree-settle tests passed"
