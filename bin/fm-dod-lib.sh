#!/usr/bin/env bash
# Single owner of a ship task's mode-specific "Definition of done" block and of
# the named-head reachability gate that accepts a ship `done:` claim.
# Sourced by bin/fm-brief.sh, which renders it into a generated ship brief, and by
# bin/fm-promote.sh, which renders it into the ship instructions a promoted scout
# receives. Both paths must hand the worker the same contract: a promoted
# no-mistakes worker that never received the ask-user escalation rule or the
# `--yes` ban is the exact delivery hole this single owner exists to close.
# fm_dod_block <no-mistakes|direct-PR|local-only> <task-id> [branch] [<forge>]
# prints the block on stdout with no trailing blank line. The caller validates the
# mode; an unknown mode is refused rather than silently rendered as the pipeline
# contract.
# The optional third argument is the task's full ship-branch name (a project's
# registered prefix may replace the legacy `fm/` one); it defaults to `fm/<task-id>`
# and is the immutable task branch rendered in every delivery contract.
# The optional fifth argument is the task's base branch from bin/fm-brief.sh
# --base-branch; empty means the repository default. A named base is the branch
# the worker starts from, never pushes to, and targets with its pull request, and
# fm_base_branch_valid refuses it where no pull request carries the work.
# The optional sixth argument is the task's recorded upstream consent for a
# firstmate-repository contribution (bin/fm-role-lib.sh owns the boundary): a
# captain-approved <host>/<owner>/<repo> publication scope for this one task,
# rendered as an `upstream-consent=<scope>` suffix token on the Delivery
# contract line so brief, spawn record, and worker instructions agree.
# The optional ninth argument is the task's project name, the basename of its
# clone directory. When that project declares the pre-ready heavy-test check,
# both pull-request-publishing blocks gain a paragraph that runs it before the
# ready transition; bin/fm-boat-prepush-lib.sh owns the declaration and
# bin/fm-boat-prepush.sh owns the check. A caller that names no project, and a
# project with no declaration, render exactly as they did before.
# Callers of the gate are bin/fm-crew-state.sh (current-state done),
# bin/fm-pr-check.sh (PR registration), and bin/fm-inactive-reconcile.sh
# (secondmate ledger-first publish of a child done). A ship `done:` is not
# accepted while the named head exists only in the worker's disposable copy.
# The check tests that head, not whether some branch moved. Reachability is
# decided against a remote-tracking ref either copy already holds OR against
# `origin` itself on one bounded live read, because a pooled worktree shares a
# clone whose remote.origin.fetch may be narrowed to the default branch and
# therefore never grows a tracking ref for the task branch;
# fm_dod_named_head_on_origin owns that read and why no worker may widen that
# shared refspec. Every ship `done:` is gated, no-mistakes included: that
# worker drives its own pipeline straight from its implementation commit, so it
# has nothing to report before shipping and its only ready line is
# `done: PR <url> checks green`, or on a Gerrit project
# `done: PR <change url> published for review`. A no-mistakes done naming
# neither is refused as unshipped work rather than recorded. The
# named head is the worker copy's HEAD, except that a done naming the task's
# recorded pr= passes when the forge holds that head: a forge-reported
# pr_head= in no-mistakes mode, or a recorded merge
# (state/<id>.pr-poll-merge-notified). A push to Gerrit's refs/for/ leaves no
# ref a fetch can see, so a done naming a Gerrit change skips the remote-tracking
# reachability test entirely: it passes when that change is already the task's
# recorded pr=, which bin/fm-pr-check.sh writes only after this gate accepted it
# at arming, and otherwise only when a live read shows the change's current
# patch set carrying the worker copy's HEAD tree. A published-for-review report
# whose URL is not a canonical Gerrit change is refused outright. A squash is a new commit on the
# server's base, so the tree rather than the commit is what names the published
# content. In no-mistakes mode that live read is preceded by
# fm_dod_nm_custody_returned: a copy that publishes before recovering the
# pipeline's fix commits agrees with its own unfixed patch set, so the copy must
# also hold the result of a passed run. These live reads are the one check at the ready
# decision; a later rebase or patch set on the server does not revoke an armed
# task's done. Teardown's landed-work test remains the complete discard gate.
# The block opens with the fixed machine-readable "Delivery contract: mode=<mode>"
# line that bin/fm-spawn.sh checks a ship brief against; a forge=gerrit block
# appends " forge=gerrit shape=squash" to that line, and a forge=forgejo or
# forge=external block appends " forge=forgejo" or " forge=external". The "Ship branch: <branch>"
# line under it is machine-readable the same way: bin/fm-spawn.sh refuses a ship
# whose spawn-selected branch disagrees with it.
# A ticketed task adds ticket, commit type, and (for a real ticket) scope lines
# plus the convention sentences fm_ticket_resolve renders, which this function
# takes already rendered as its seventh argument and only places; bin/fm-spawn.sh
# refuses a fresh ship whose ticket, commit type, or scope disagrees with them.
# A real ticket also carries the instruction to read that ticket in full before
# working, which fm_ticket_resolve omits for the ticketless marker.
# A ticketed no-mistakes task also takes fm_ticket_resolve's PR-retitle step as
# its eighth argument: the pipeline's PR step drafts a conventional title with no
# ticket in it, so the worker corrects that title as soon as the PR exists rather
# than paying a red title check first. Only the no-mistakes block that opens a
# pull request places it, and the forge supplies the edit and read-back commands;
# the gerrit block publishes a change with no such title and ignores it.
# forge is none|gerrit|forgejo|external and defaults to none;
# bin/fm-project-mode.sh's header owns what the registry binding means, and this
# file owns what each forge changes for a WORKER (docs/gerrit-forge-integration.md
# is the gerrit design and docs/external-review-forge.md the external one). In
# the Definition of done, forgejo changes only the CLI a direct-PR worker opens
# its pull request with: tea instead of gh-axi. A forge composes with
# the two modes that publish and is refused on local-only, which publishes
# nothing. On gerrit the worker publishes one squashed change with
# `gerrit-axi publish --squash` instead of opening a pull request: direct-PR does
# that straight away, and no-mistakes first runs the pipeline with its three
# forge-facing steps skipped and recovers the pipeline's own fix commits into its
# branch, because a passed run whose fixes stayed in the gate looks exactly like
# one whose fixes arrived and publishing it ships the unfixed code. Either mode's
# ready report is `done: PR <change url> published for review`; under
# no-mistakes a `note:` line listing each pipeline finding and its fix comes
# first, because the squash's description never shows the fix commits. A stack of
# changes is refused until it can be watched by its membership pinned when its
# watch is armed, because the merge poll watches one change. No contract here
# lets a worker submit, vote on, or abandon a change.
# On external a review tool uploads its own snapshot of the worker's commits,
# so the worker never pushes to publish: forge=external ships direct-PR only,
# its first rule forbids any push to the shared origin and any push of a
# task-prefixed branch, and its Definition of done appends the home's review
# tool instructions (config/external-review.md, read through
# bin/fm-external-review-lib.sh) verbatim. Its ready report is
# `done: review <url> uploaded for review`, accepted on the URL alone, or, when
# spawn recorded a personal backup remote, only once HEAD is on that remote's
# backup namespace.
# The two PR-based blocks require a non-draft pull request before the done
# report, read back from the forge; a lane that deliberately holds a draft
# declares a paused wait instead. bin/fm-pr-check.sh refuses to arm merge
# monitoring on a draft through the same reading bin/fm-pr-merge.sh uses.
# A direct-PR task's PR belongs on the repository its own copy's `origin` names.
# `gh pr create` with no `-R` defaults to a FORK's parent repository, so on a
# fork clone it opens the PR on a repository nobody authorized: the direct-PR
# block therefore resolves owner/repository and the base branch from `origin`
# and names both on the create, and fm_dod_pr_url_on_origin refuses a done whose
# PR is on any other repository before any acceptance path can record it.
# This file is the one owner of the no-mistakes `--intent` contract: only the
# brief's `## Captain's intent` subsection plus later captain words, never
# `## Firstmate spec` and never the worker's own tradeoffs.
# Author the subsection body and later relays as the actual words, without
# adding speaker labels or direct address: the heading supplies provenance and
# is not part of --intent. A legacy mixed Task instead marks each captain line
# with `[captain] `; the selector returns its words, not that metadata prefix.
# That selector skips fenced blocks and indented examples like the heading
# reader, so a quoted `Captain:` sample is never authorized intent.
# Previously stored speaker labels remain readable for compatibility only.
# Never scrub literal examples or other content the captain actually supplied.
# The string passed must be self-sufficient - it plus the codebase reconstructs
# roughly the same specification - so a report, decision, or PR the intent
# refers to is written into it as substance, never left as a pointer.
# bin/fm-brief.sh scaffolds those two `# Task` subsections; bin/fm-spawn.sh and
# bin/fm-promote.sh refuse leftover `{TASK}` / `{FIRSTMATE_SPEC}` placeholders
# and a `## Captain's intent` line opening with a Captain label or address
# through the helpers below. Other mentions of `--intent` point here rather than
# restating the rule.
# Every heredoc here stays outside a command substitution: `VAR=$(cat <<EOF ...)`
# breaks parsing of the whole file on Bash 3.2 (tests/fm-brief.test.sh).
# fm_brief_worker_role owns the ship/scout role scope. bin/fm-spawn.sh is its one
# emitter, supplying it first in every ship/scout launch brief and never to a
# secondmate charter. It names the one task-owned steering inbox without
# relaxing isolation from every other home's endpoint namespace. It is also the
# one place that draws the line between delegating the task itself, which stays
# forbidden, and subagenting parts of it, which stays allowed and prefers a
# fitting project-provided role agent; docs/subagent-guard.md owns the primary's
# own delegation guard, which deliberately leaves worker copies able to delegate.
# Like fm_brief_intent_overlay it is a distinctly titled launch section that
# states its own precedence, so a brief or project instruction that authors a
# conflicting role is superseded rather than duplicated.
# The code root argument is the Firstmate checkout that holds
# .agents/skills/firstmate-coding-guidelines/SKILL.md. A worker in a Firstmate
# worktree loads that skill by name from its own checkout. A worker whose
# session does not register the skill, such as one in another project's
# worktree, cannot, so the role also names the file as the fallback to read;
# the Claude launch grants the skills directory that holds it.
# fm_ship_rule_one owns the mode-specific first ship safety rule shared by an
# ordinary ship brief and the durable contract written during scout promotion.
# It takes the same optional trailing forge argument, because the rule that keeps
# a worker off a remote is exactly the rule that changes when the forge does.
# The no-mistakes block also owns the worker's three-CI-round policy, emitted
# identically by brief generation and scout promotion for every harness/backend.
# Firstmate does not intercept the daemon's CI repair publication; this is a
# worker gate contract, not a runtime push guard in fm-nm-run-lib.sh.

# Builtin path resolution, computed once (no dirname/cd/pwd subshell per
# sourced sibling): this library is sourced on every fm-crew-state.sh read, so
# the five per-line subshells this replaced were five forks on every call; see
# bin/fm-watch.sh's SCRIPT_DIR derivation for the same pattern.
_FM_DOD_LIB_DIR=${BASH_SOURCE[0]%/*}
[ "$_FM_DOD_LIB_DIR" != "${BASH_SOURCE[0]}" ] || _FM_DOD_LIB_DIR=.
case $_FM_DOD_LIB_DIR in /*) ;; .) _FM_DOD_LIB_DIR=$PWD ;; *) _FM_DOD_LIB_DIR=$PWD/${_FM_DOD_LIB_DIR#./} ;; esac
# shellcheck source=bin/fm-pr-lib.sh
. "$_FM_DOD_LIB_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$_FM_DOD_LIB_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-nm-run-lib.sh
. "$_FM_DOD_LIB_DIR/fm-nm-run-lib.sh"
# shellcheck source=bin/fm-brief-heading-lib.sh
. "$_FM_DOD_LIB_DIR/fm-brief-heading-lib.sh"
# shellcheck source=bin/fm-external-review-lib.sh
. "$_FM_DOD_LIB_DIR/fm-external-review-lib.sh"
# shellcheck source=bin/fm-ready-hold-lib.sh
. "$_FM_DOD_LIB_DIR/fm-ready-hold-lib.sh"
# shellcheck source=bin/fm-queue-only-lib.sh
. "$_FM_DOD_LIB_DIR/fm-queue-only-lib.sh"
# shellcheck source=bin/fm-boat-prepush-lib.sh
. "$_FM_DOD_LIB_DIR/fm-boat-prepush-lib.sh"

# The bound on the one live `git ls-remote origin` the named-head gate makes.
# Overridable so a test can prove a stalled remote refuses rather than hangs.
: "${FM_DOD_ORIGIN_READ_SECONDS:=5}"

fm_brief_worker_role() {  # <state-dir> <task-id> <code-root>
  local state=$1 task_id=$2 root=$3
  cat <<'EOF'
# Current worker role contract
You are a crewmate: an autonomous worker agent managed by firstmate.
This section establishes your current identity before every project or task instruction below and supersedes any conflicting role identity in those instructions.
Do the assigned work yourself and report only to firstmate; do not adopt a firstmate or secondmate supervisor identity, delegate the task itself, run fleet supervision, or address the captain.
Splitting parts of your own work out to subagents is fine where your harness offers them and you stay accountable for the result; when you do, prefer a fitting role agent the project or its installed plugins provide over a generic built-in one.
EOF
  printf "Your steering inbox is \`%s/%s.inbox\`; this exact path belongs to your current task even when it is outside the worktree or under the supervising firstmate home, so read and acknowledge its messages and do not reject it as another home's state.\n" "$state" "$task_id"
  cat <<'EOF'
Never inspect or change any other home's endpoint namespace; this authorization is limited to the exact task paths named by this brief.
When this task works on Firstmate itself, the repository root `AGENTS.md` (also imported by `CLAUDE.md`) is project content and the supervisor contract for the firstmate managing you: follow this brief instead of that supervisor contract.
Project instructions still govern the work wherever they do not conflict with this worker identity, including `CONTRIBUTING.md` and `firstmate-coding-guidelines` for Firstmate changes.
EOF
  printf "If the \`firstmate-coding-guidelines\` skill name does not resolve in this session, read \`%s/.agents/skills/firstmate-coding-guidelines/SKILL.md\` instead.\n" "$root"
}

# Closed-set gate shared by every forge-aware renderer and bin/fm-brief.sh, so a
# caller cannot reach a half-rendered contract. local-only is refused rather than
# rendered with an inert annotation: it publishes nothing, and its landing
# fast-forwards local main with content the review server has never seen.
# forge=external also refuses no-mistakes, because the pipeline's push, pr, and
# ci steps would push to the shared origin.
fm_forge_valid_for_mode() {  # <forge> <mode> <caller>
  local forge=$1 mode=$2 caller=$3
  case "$forge" in
    none|gerrit|forgejo|external) ;;
    *)
      echo "error: $caller: unknown forge '$forge' (expected none, gerrit, forgejo, or external)" >&2
      return 1 ;;
  esac
  if [ "$forge" != none ] && [ "$mode" = local-only ]; then
    echo "error: $caller: forge=$forge cannot ship mode=local-only - that mode publishes nothing, so a forge has no meaning there, and its landing would fast-forward local main with content the review server has never seen; ship no-mistakes or direct-PR, which publish through the forge" >&2
    return 1
  fi
  if [ "$forge" = external ] && [ "$mode" != direct-PR ]; then
    echo "error: $caller: forge=external ships direct-PR only for now; the pipeline's push, pr, and ci steps would push to the shared origin" >&2
    return 1
  fi
  return 0
}

# The task branch prefix: <branch> with its trailing <task-id> removed, or
# empty when the branch is the bare task id or does not end with it.
fm_ship_branch_prefix() {  # <branch> <task-id>
  local branch=$1 id=$2
  case "$branch" in
    *"$id") printf '%s\n' "${branch%"$id"}" ;;
    *) printf '\n' ;;
  esac
}

# A task's optional base branch replaces the repository default as the branch
# its copy starts from and its pull request targets. bin/fm-brief.sh records it
# as a "Base branch: <name>" line under the brief's `# Setup` heading,
# bin/fm-spawn.sh takes it as --base-branch, refuses a brief whose Base branch
# lines (fm_brief_base_branches) disagree, and records base_branch= in the task
# metadata, and every later consumer reads that metadata field. It is
# refused on local-only, whose landing fast-forwards local main, and on a Gerrit
# forge, whose publish path targets the change's own branch.
fm_base_branch_valid() {  # <base> <mode> <forge> <caller>
  local base=$1 mode=$2 forge=$3 caller=$4
  [ -n "$base" ] || return 0
  if [ "${base#-}" != "$base" ] || ! git check-ref-format --branch "$base" >/dev/null 2>&1; then
    echo "error: $caller: base branch '$base' is not a valid git branch name" >&2
    return 1
  fi
  if [ "$mode" = local-only ]; then
    echo "error: $caller: a base branch cannot ship mode=local-only, whose landing fast-forwards local main; ship no-mistakes or direct-PR, which open a pull request against the base" >&2
    return 1
  fi
  if [ "$forge" != none ]; then
    echo "error: $caller: a base branch is not supported on forge=$forge" >&2
    return 1
  fi
  return 0
}

# Print the value of every "Base branch: <name>" line that directly follows the
# base-variant Setup sentence bin/fm-brief.sh writes; return 1 when there is
# none. Any other "Base branch:" line is prose and ignored.
fm_brief_base_branches() {  # <brief>
  awk '
    setup && sub(/^Base branch: /, "") { print; n++ }
    { setup = /^You are in a disposable git worktree of .*, at a detached HEAD on a clean copy of its base branch\.$/ }
    END { exit !n }
  ' "$1"
}

# Print the "Ticket:", "Commit type:", and "Ticket scope:" values of the last rendered
# Definition of done header (heading, "Delivery contract:", "Ship branch:", then
# the ticket lines directly after it), one per line (scope defaults to partial). Lines
# anywhere else in the brief, such as pasted task text, are ignored.
fm_brief_ticket_header() {  # <brief>
  awk '
    s == 3 && sub(/^Ticket: /, "") { t = $0; s = 4; next }
    s == 5 && sub(/^Ticket scope: /, "") { scope = $0; s = 0; next }
    s == 4 && sub(/^Commit type: /, "") { c = $0; s = 5; next }
    s == 2 && /^Ship branch: / { t = ""; c = ""; scope = "partial"; s = 3; next }
    s == 1 && /^Delivery contract: mode=/ { s = 2; next }
    { s = ($0 == "# Definition of done") ? 1 : 0 }
    END { print t; print c; print (scope == "" ? "partial" : scope) }
  ' "$1"
}

# A task's optional ClickUp ticket binds its ship branch; bin/fm-orgs-lib.sh
# selects the commit-subject and pull request title convention. bin/fm-brief.sh
# records it as the "Ticket: <id>" and "Commit type: <type>" lines of the
# Definition of done's machine-readable header, bin/fm-spawn.sh takes it as
# --ticket/--commit-type, refuses a brief whose header disagrees, and records
# ticket= and commit_type= in the task metadata, which a relaunch preserves and
# promotion and cleanup read rather than re-deriving.
# A ticket is a ClickUp id "ENG-<digits>" or the explicit "no-ticket" marker,
# which names genuinely ticketless work and is never a default: omitting
# --ticket entirely leaves the task on the unchanged "fm/" ship branch and
# writes no header lines at all. The commit type is never guessed from prose,
# so a ticketed task without an explicit type is refused rather than given an
# invented one. The explicit hotfix alias resolves to fix for both branch and
# title, matching the ticket convention's accepted bug-fix type.
FM_TICKET_NONE=no-ticket

fm_ticket_valid() {  # <ticket> <caller>
  local ticket=$1 caller=$2
  case "$ticket" in
    "$FM_TICKET_NONE") return 0 ;;
    ENG-*[!0-9]*) ;;
    ENG-[0-9]*) return 0 ;;
  esac
  echo "error: $caller: ticket '$ticket' must be a ClickUp id like ENG-123, or the explicit $FM_TICKET_NONE marker for genuinely ticketless work" >&2
  return 1
}

fm_commit_type_valid() {  # <commit-type> <caller>
  local commit_type=$1 caller=$2
  case "$commit_type" in
    "$FM_TICKET_NONE")
      echo "error: $caller: '$commit_type' is the ticketless ticket marker, not a commit type; pass the conventional type such as feat, fix, or chore" >&2
      return 1 ;;
    ''|*[!a-z0-9]*|[!a-z]*)
      echo "error: $caller: commit type '$commit_type' must be lowercase letters and digits starting with a letter, such as feat, fix, chore, docs, or refactor" >&2
      return 1 ;;
  esac
  return 0
}

# The ship branch a ticketed task takes instead of the project's "fm/" prefix.
fm_ticket_branch() {  # <commit-type> <ticket> <task-id>
  printf '%s/%s-%s\n' "$1" "$2" "$3"
}

# Resolve a ship task's branch and the Definition of done header its ticket
# adds, so bin/fm-brief.sh, bin/fm-spawn.sh, and bin/fm-promote.sh cannot drift
# apart on either. Sets FM_TICKET_COMMIT_TYPE to the resolved conventional type,
# FM_TICKET_BRANCH to the branch the task ships on,
# FM_TICKET_HEADER to the extra header text, and FM_TICKET_NM_RETITLE to the
# PR-retitle step a ticketed no-mistakes block places; the last two are empty
# when the task carries no ticket. <branch-prefix-set> is 1 when the caller was passed an explicit
# --branch-prefix, which a ticket contradicts because the convention owns the
# whole branch name. An unticketed call resolves the unchanged
# "<prefix><task-id>" branch and writes nothing.
fm_ticket_scope_valid() {  # <ticket> <scope> <explicitly-set> <caller>
  [ "$3" = 1 ] || return 0
  case "$2" in complete|partial) ;; *) echo "error: $4: --ticket-scope must be complete or partial" >&2; return 1 ;; esac
  case "$1" in ''|no-ticket) echo "error: $4: --ticket-scope requires a real --ticket" >&2; return 1 ;; esac
}

# The optional eighth argument is 1 when the task publishes outside the
# organizations this home declares as ours (bin/fm-orgs-lib.sh owns that
# decision and its declaration file). Such a project takes plain conventional
# "<type>(<scope>): <subject>" commit subjects and pull request title with no
# ticket segment, because the captain's "<type>/<ticket>(<scope>)" format names
# an internal workflow a third-party upstream does not have; its PR-retitle step
# confirms the pipeline's already-conventional title instead of inserting the
# ticket, and states why the pipeline's own "no-mistakes(<step>): ..." commits
# cannot be reworded before the pipeline publishes them. The branch is
# unaffected either way: bin/fm-spawn.sh compares a brief's "Ship branch:" line
# against the branch it selects, and only this function's rendered text differs.
fm_ticket_resolve() {  # <ticket> <commit-type> <task-id> <branch-prefix> <branch-prefix-set> <caller> [ticket-scope] [plain-convention]
  local ticket=$1 commit_type=$2 id=$3 prefix=$4 prefix_set=$5 caller=$6 plain=${8:-0}
  # shellcheck disable=SC2034 # Output global, read by the sourcing caller.
  FM_TICKET_COMMIT_TYPE=$commit_type
  FM_TICKET_BRANCH="$prefix$id"
  # shellcheck disable=SC2034 # Output global, read by the sourcing caller.
  FM_TICKET_HEADER=
  # shellcheck disable=SC2034 # Output global, read by the sourcing caller.
  FM_TICKET_NM_RETITLE=
  if [ -z "$ticket" ]; then
    [ -z "$commit_type" ] || {
      echo "error: $caller: --commit-type has no meaning without --ticket; the convention binds a type to a ticket id or to its explicit $FM_TICKET_NONE marker" >&2
      return 1
    }
    return 0
  fi
  fm_ticket_valid "$ticket" "$caller" || return 1
  [ -n "$commit_type" ] || {
    echo "error: $caller: --ticket $ticket requires --commit-type <type>; the type is never guessed from the task text, so a ticketed task without one is refused" >&2
    return 1
  }
  fm_commit_type_valid "$commit_type" "$caller" || return 1
  [ "$commit_type" != hotfix ] || commit_type=fix
  # shellcheck disable=SC2034 # Output global, read by the sourcing caller.
  FM_TICKET_COMMIT_TYPE=$commit_type
  [ "$prefix_set" -eq 0 ] || {
    echo "error: $caller: --branch-prefix cannot be combined with --ticket; a ticketed ship branch is <commit-type>/<ticket>-<task-id> by the convention" >&2
    return 1
  }
  FM_TICKET_BRANCH=$(fm_ticket_branch "$commit_type" "$ticket" "$id")
  local read_ticket='' scope_header=''
  [ "$ticket" = "$FM_TICKET_NONE" ] || scope_header="
Ticket scope: ${7:-partial}"
  [ "$ticket" = "$FM_TICKET_NONE" ] || read_ticket="
Before you start the work, read ticket $ticket in full: its description, every comment, its subtasks, its linked tasks, and its attachments.
If ticket $ticket has a different scope from the task in this brief, or explicitly says it must stay open or must not be implemented, stop before implementing or making any implementation commit and append a blocked status line using this brief's status protocol, naming $ticket and the mismatch, because merging the pull request auto-closes the linked ticket.
Weigh the comments people wrote first; treat automated status and risk-score comments as the weakest signal and read only the latest of each.
Any ClickUp read path will do - where this home installs the private \`cu-*\` helper, \`cu-task $ticket\` is one example - and the ticket's own page carries whatever a command does not print.
If you cannot read it, report that in your first status line rather than proceeding silently on this brief alone.
Before reporting the PR ready, check your change against the ticket's acceptance criteria and append \`ticket-scope=complete\` or \`ticket-scope=partial\` to your PR-ready status line.
Plan and perform synthetic verification of every acceptance criterion before reporting the PR ready, using whatever means a worker can (tests, a probe PR, or a scripted dev/QA run), and record the evidence (test names, probe PR, or scripted run) in the PR body.
Declare complete only when this PR delivers every acceptance criterion and you have verified each one yourself by those means; only post-merge live checks remain.
Otherwise declare partial."
  local convention retitle
  if [ "$plain" = 1 ]; then
    convention="Every commit subject on this branch and the pull request title must read \`$commit_type(<scope>): <message>\`, where \`<scope>\` names the area changed and \`<message>\` is a short imperative description.
This project publishes outside the organizations this home declares as ours, so its subjects carry no ticket segment: never write \`$commit_type/$ticket(<scope>)\`, the ticket id, or any other internal marker into a commit subject or the pull request title."
    retitle="
The pipeline's PR step drafts a conventional title like \`$commit_type(<scope>): <message>\`, which is already the format this project requires: never add a ticket segment to it.
Read the title the moment the run has a PR URL - from \`no-mistakes axi status\` as soon as the PR step has opened the PR, before the CI wait - and edit it ONCE only if it carries a ticket segment or a pipeline-internal \`no-mistakes(<step>): ...\` subject, so it reads \`$commit_type(<scope>): <message>\`.
The pipeline owns its push and publishes its own repair commits, whose subjects read \`no-mistakes(<step>): ...\`, before custody returns to this copy, and \`no-mistakes sync\` never updates a remote; rewording them before publication would mean taking the push from the pipeline, which you never do.
The pull request title is therefore the one subject you control on this upstream, and it is what a squash merge lands; leave the published branch's pipeline commits alone, and never rewrite an already-published branch."
  else
    convention="Every commit subject on this branch and the pull request title must read \`$commit_type/$ticket(<scope>): <message>\`, where \`<scope>\` names the area changed and \`<message>\` is a short imperative description."
    retitle="
The pipeline's PR step drafts a conventional title like \`$commit_type(<scope>): <message>\`, which carries no ticket and so fails this project's title check.
Do not wait for that check to go red: the moment the run has a PR URL - read it from \`no-mistakes axi status\` as soon as the PR step has opened the PR, before the CI wait - edit the title ONCE to insert \`/$ticket\` after the type, keeping the pipeline's own scope and message, so \`$commit_type(ci): x\` becomes \`$commit_type/$ticket(ci): x\`."
  fi
  # shellcheck disable=SC2034 # Output global, read by the sourcing caller.
  FM_TICKET_HEADER="
Ticket: $ticket
Commit type: $commit_type$scope_header$read_ticket
$convention
The branch is exactly \`$FM_TICKET_BRANCH\`; do not rename it."
  # shellcheck disable=SC2034 # Output global, read by the sourcing caller.
  FM_TICKET_NM_RETITLE=$retitle
  return 0
}

fm_ship_rule_one() {  # <no-mistakes|direct-PR|local-only> <task-id> [branch] [<forge>] [<base>]
  local mode=$1 id=$2 forge=${4:-none} base=${5:-}
  local branch=${3:-fm/$id} target='the default branch'
  fm_forge_valid_for_mode "$forge" "$mode" fm_ship_rule_one || return 1
  fm_base_branch_valid "$base" "$mode" "$forge" fm_ship_rule_one || return 1
  [ -z "$base" ] || target="the base branch \`$base\` or the default branch"
  if [ "$forge" = gerrit ]; then
    printf '%s\n' "1. Never push with git and never create a change except through the one \`gerrit-axi publish --squash\` your Definition of done names. Never run \`gerrit-axi submit\`, never vote or review a change by any path, including \`gerrit review\` or a label option on a push, and never abandon one: a human reviewer approves and submits it on the server."
    return 0
  fi
  if [ "$forge" = external ]; then
    local prefix prefixed=''
    prefix=$(fm_ship_branch_prefix "$branch" "$id")
    [ -z "$prefix" ] || prefixed=" or any \`$prefix\`-prefixed branch"
    fm_external_review_backup || return 1
    printf '%s' "1. Never push to \`origin\`, or to any remote whose URL is the project's shared server, and never push your \`$branch\` branch$prefixed to any remote. The review tool named in your Definition of done uploads its own snapshot, so publishing needs no push. Never approve, merge, or move the review past the stopping point your Definition of done names; a human does that."
    if [ -n "$FM_REVIEW_BACKUP_REMOTE" ]; then
      printf ' %s' "The one push you may make is a durable copy to the personal backup remote \`$FM_REVIEW_BACKUP_REMOTE\`: \`git push $FM_REVIEW_BACKUP_REMOTE HEAD:refs/heads/$FM_REVIEW_BACKUP_PREFIX$id\`."
    fi
    printf '\n'
    return 0
  fi
  case "$mode" in
    direct-PR)
      printf '%s\n' "1. Never push to $target and never push to any remote but \`origin\` (push only your \`$branch\` branch, to \`origin\`). Never merge a PR."
      ;;
    local-only)
      printf '%s\n' "1. Never push to any remote and never open a PR. Work only on your \`$branch\` branch; firstmate handles the merge into local \`main\`."
      ;;
    no-mistakes)
      printf '%s\n' "1. Never push to $target. Never merge a PR."
      ;;
    *)
      echo "error: fm_ship_rule_one: unknown delivery mode '$mode'" >&2
      return 1
      ;;
  esac
}

# Return 0 when a Task subsection still consists only of its scaffold
# placeholder. A missing file and legacy briefs carry no such placeholders.
fm_brief_task_placeholders_present() {  # <file>
  local file=$1 intent spec
  [ -f "$file" ] || return 1
  intent=$(fm_brief_task_heading_body "$file" "## Captain's intent")
  spec=$(fm_brief_task_heading_body "$file" "## Firstmate spec")
  [ "$(printf '%s' "$intent" | tr -d '[:space:]')" = '{TASK}' ] && return 0
  [ "$(printf '%s' "$spec" | tr -d '[:space:]')" = '{FIRSTMATE_SPEC}' ] && return 0
  return 1
}

# Print the words of every provenance-marked line in a legacy `# Task` body.
# The marker is read the way bin/fm-brief-heading-lib.sh reads a heading: a
# line inside a ``` or ~~~ fenced block, or indented four spaces or a tab as an
# indented example, is never a marked line, so a fenced `Captain:` sample cannot
# pass the provenance gate as the ship contract's intent (issue 3608).
fm_brief_marked_captain_words() {  # <task-body>
  printf '%s\n' "$1" | awk '
    {
      scan = $0
      spaces = 0
      while (spaces < 3 && substr(scan, 1, 1) == " ") {
        scan = substr(scan, 2)
        spaces++
      }
      marker = substr(scan, 1, 1)
      marker_len = 0
      if (marker == "`" || marker == "~") {
        while (substr(scan, marker_len + 1, 1) == marker) marker_len++
      }
      if (marker_len >= 3) {
        if (!fenced) {
          fenced = 1
          fence_marker = marker
          fence_len = marker_len
        } else if (marker == fence_marker && marker_len >= fence_len && substr(scan, marker_len + 1) ~ /^[[:space:]]*$/) {
          fenced = 0
        }
        next
      }
      if (fenced || substr(scan, 1, 1) ~ /^[ \t]$/) next
      if (match(scan, /^(\[captain\]|Captain('\''s (words|ask|intent))?:)[[:space:]]*/)) {
        words = substr(scan, RLENGTH + 1)
        if (words ~ /[^[:space:]]/) print words
      }
    }
  '
}

fm_brief_intent_overlay() {  # <captain-intent>
  cat <<'EOF'

# Current no-mistakes intent contract
This section supersedes every earlier brief instruction about constructing `--intent`, but not later clarifications actually supplied by the captain.
Use everything under `## Captain intent authorized for --intent` through the end of this brief, including any nested subheadings but excluding that heading, plus any later words the captain actually supplied as `--intent`; never include Firstmate specification or other mixed Task content.
Preserve those words without adding speaker labels or direct address.
Firstmate-authored constraints, acceptance criteria, implementation details, decisions, and tradeoffs are specification, not captain intent.
The Definition of done's rule that `--intent` must be self-sufficient still governs the string you pass: resolve any report, decision, or PR the intent below refers to into its substance rather than passing the pointer.

## Captain intent authorized for --intent
EOF
  printf '%s\n' "$1"
}

# Accept the current two-subsection contract only when both bodies have content;
# briefs predating that contract remain valid when their # Task body has content.
fm_brief_task_content_valid() {  # <file>
  local file=$1 intent spec task has_intent=0 has_spec=0
  [ -f "$file" ] && [ -r "$file" ] || return 1
  fm_brief_task_heading_present "$file" "## Captain's intent" && has_intent=1
  fm_brief_task_heading_present "$file" "## Firstmate spec" && has_spec=1
  if [ "$has_intent" -eq 1 ] || [ "$has_spec" -eq 1 ]; then
    [ "$has_intent" -eq 1 ] && [ "$has_spec" -eq 1 ] || return 1
    intent=$(fm_brief_task_heading_body "$file" "## Captain's intent")
    spec=$(fm_brief_task_heading_body "$file" "## Firstmate spec")
    [ -n "$(printf '%s' "$intent" | tr -d '[:space:]')" ] || return 1
    [ -n "$(printf '%s' "$spec" | tr -d '[:space:]')" ] || return 1
    return 0
  fi
  task=$(fm_brief_heading_body "$file" "# Task")
  [ -n "$(printf '%s' "$task" | tr -d '[:space:]')" ]
}

# Print the first `## Captain's intent` body line that opens with an operator
# address spelling; fail when there is none. The body is never rewritten.
fm_brief_intent_address_line() {  # <file>
  fm_brief_task_heading_body "$1" "## Captain's intent" | awk '
    /^[[:space:]]*(Captain('\''s (words|ask|intent))?:|Captain,)/ { print; found = 1; exit }
    END { exit !found }
  '
}

# The `nm-<run>-<step>` decision key this block mandates is load-bearing beyond
# the brief itself: the watcher binds an open `needs-decision` to the run a
# crew's current state reports by matching exactly that shape
# (wedge_wait_evidence in bin/fm-watch.sh, through
# status_has_open_needs_decision in bin/fm-classify-lib.sh), which is what buys
# a lane parked at a human-owed gate the long recheck cadence instead of a
# wedge escalation. A gate escalated under any other key still reads as a
# suspected wedge.
fm_ask_user_escalation_block() {  # <data-dir> <task-id>
  local data=$1 id=$2
  cat <<EOF
   For a no-mistakes ask-user gate specifically, escalate all ask-user findings as one event plus one snapshot file, using that same shape even when the gate holds only a single ask-user finding: write only the ask-user findings, verbatim and unparaphrased (id, severity, file, line, description, authority), to \`$data/$id/nm-<run>-findings.txt\`, then report the gate with
   \`needs-decision [at=<epoch>] [key=nm-<run>-<step>]: ask-user findings=<id1>,<id2>,... file=$data/$id/nm-<run>-findings.txt\`
   naming every ask-user finding id from that gate. The status line only points at the file; it never restates or summarizes a finding's content.
EOF
}

# The forge-independent middle of the no-mistakes contract: how a worker drives
# the pipeline, what `--intent` may carry, and the two firstmate-specific rules.
# Written once; only the two sentences about a green PR depend on the forge,
# because on gerrit the ci step is skipped and there is no PR to report.
# The document-step sentences state this fleet's standing posture as of
# 2026-11-17 - the pipeline runs with its document step off - so a worker neither
# adds the step to a skip flag of its own nor argues with its absence. They are a
# posture statement, not a computed fact: nothing here reads the pipeline's
# configuration, and reversing the posture means rewriting these two sentences.
fm_nm_driving_block() {  # <forge>
  local pr_return_line='' pr_reattach_clause=';' drive_block wait_cfg
  if [ "$1" != gerrit ]; then
    pr_return_line="Only a drive call's return reports the green PR: \`no-mistakes axi status\` shows progress but never reports \`checks-passed\` while the ci step is still monitoring the PR for merge, so never wait on a status poll for the next gate or outcome.
"
    pr_reattach_clause="; once checks are green it returns \`checks-passed\` immediately, and"
  fi
  # config/wait-no-turns selects the foreground drive. Absent, the text matches
  # the backgrounded drive a home had before that flag.
  wait_cfg=${CONFIG:-${FM_CONFIG_OVERRIDE:-${FM_HOME:-}/config}}
  if [ -e "$wait_cfg/wait-no-turns" ]; then
    drive_block="Drive the run with ONE foreground \`no-mistakes axi run\` and let it block.
It bounds its own hold for you: \`--wait\` (default 8m) exists precisely so a harness with a ten-minute command cap gets a structured return instead of being killed mid-hold.
Declare that wait using the brief's status-reporting rule before the foreground drive call.
Never background a wait, and never arm a timer to stand in for one: a backgrounded call returns in milliseconds, so it does not wait at all, and every timer left behind fires later as a paid wake for nothing.
${pr_return_line}Whenever a drive call returns without a gate or an outcome - its own wait elapsed, or it was killed or timed out - that is not a failure: reattach at once by re-running \`no-mistakes axi run\` without flags, and issue the same foreground call again, one at a time, until a gate or outcome comes back${pr_reattach_clause} if it refuses because no run is active, read the finished outcome from \`no-mistakes axi status\`."
  else
    drive_block="One drive call blocks until the next gate or outcome, which routinely outlives what your harness lets a single command run: Claude Code kills a command at ten minutes maximum, while one fix round is capped around thirty minutes and up to three rounds chain.
So background the drive call instead of sitting in one blocking hold your harness will kill, and read its return when it finishes.
Declare that wait using the brief's status-reporting rule before waiting on the backgrounded drive call.
Where a harness's own command limit is not established, assume it bounds commands and use that same backgrounded shape.
${pr_return_line}Whenever a drive call returns without a gate or an outcome - its own wait elapsed, or it was killed or timed out - reattach at once by re-running \`no-mistakes axi run\` without flags, backgrounded the same way${pr_reattach_clause} if it refuses because no run is active, read the finished outcome from \`no-mistakes axi status\`."
  fi
  cat <<EOF
You drive no-mistakes by responding to its gates, not by implementing fixes.
Follow the guidance no-mistakes itself provides for the mechanics: it loads when you invoke /no-mistakes, and \`no-mistakes axi run --help\` plus the \`help\` lines in each \`axi\` response are authoritative and version-matched to the installed binary.
This fleet currently runs the pipeline with its \`document\` step turned off, so a run that documents nothing is the expected shape here rather than a misconfiguration.
The pipeline's own configuration drops that step: never name \`document\` in a skip flag of your own, never try to turn the step back on, and never report its absence as a finding.
Before starting a new run, capture the frozen launch origin with \`$_FM_DOD_LIB_DIR/fm-boat-run.sh caller-origin --worktree "\$PWD" > "\$GOTMPDIR/../caller-origin.json"\` and pass \`--caller-origin-file "\$GOTMPDIR/../caller-origin.json"\` to that new \`no-mistakes axi run\`.
A failed capture is an ownership blocker; never reconstruct a generation from current metadata or submit an unattributed worker run.
Ordinary reattachment omits the origin flag.
When starting no-mistakes, pass \`--intent\` as only this brief's \`## Captain's intent\` subsection body, not its heading, plus any later words the captain actually said.
Preserve the actual words without adding speaker labels or direct address; the subsection heading supplies provenance outside the pipeline input.
For a legacy brief with no such subsection, include only words on lines marked \`[captain] \`, excluding that metadata prefix; never copy its mixed \`# Task\` wholesale.
If it has no provenance-marked captain words, stop and ask firstmate instead of starting no-mistakes.
Do not include \`## Firstmate spec\`, later Firstmate build constraints, or your own decisions and tradeoffs.
The \`--intent\` string you pass must be self-sufficient: that string plus the codebase must let a reader reconstruct roughly the same specification, without depending on a separate report, a PR, or context that lives only in this conversation.
When the captain's intent refers to a report, decision, or PR ("do items 1, 2, 3, and 7 of the report"), write the substance of the referenced items into \`--intent\` in the captain's terms, not only the pointer; that substance is the captain's ask by reference, while Firstmate's build instructions and your own decisions still stay out.
This replaces the no-mistakes skill's advice to enrich \`--intent\` with decisions and tradeoffs; that advice does not apply to Firstmate-dispatched work.
Do not hand-edit, commit, or fix findings yourself while a run is active - the pipeline applies every fix.

$drive_block
A killed or timed-out call is never evidence the daemon died: the daemon accepts your response immediately and runs the round in the background, so the call was only ever waiting for a read while the run kept working.
Reattach and keep going rather than reporting the pipeline blocked; rule 7 owns the checks that decide when a pipeline block is real.
After an interrupted terminal run refuses a fresh run or rerun, use \`bash "$_FM_DOD_LIB_DIR/fm-nm-recover.sh" "<task-worktree>" "<exact-task-branch>" --home "<owning-home>" --task "<task-id>"\` and follow its action.

Two firstmate-specific rules layer on top of that guidance:
- ask-user findings are never yours to answer: escalate to firstmate using rule 6's ask-user format and stop.
  Firstmate applies \`ask-user-authority\` and obtains any required captain decision.
  When the decision comes back, feed it to the gate with \`no-mistakes axi respond\` and let the pipeline apply it - do not route the question to "the user" or implement the fix yourself.
- NEVER pass \`--yes\` (or \`-y\`) to \`no-mistakes axi run\` or \`no-mistakes axi respond\`. It is banned fleet-wide.
  It auto-resolves every gate including ask-user findings with no escalation, and answering your own ask-user finding is a hard rule violation.
EOF
}

# How a worker on a forge=gerrit project publishes, shared by both publishing
# modes so the one push, the Change-Id rule, and the ready report are written
# once. gerrit-axi owns the squash mechanics; this names the one call and what
# to read back from it.
fm_gerrit_publish_block() {
  cat <<EOF
Publish from this copy with \`gerrit-axi\`, never with \`git push\`:
1. Run \`git fetch origin\` so the server's branch tip is in this repository; \`gerrit-axi\` reads its base off the server and refuses when that tip is not here.
2. Run \`gerrit-axi publish --squash --json\`, adding \`--branch <b>\` only when the task names a target branch other than the server's default.
   It is one push to \`refs/for/<branch>\` that turns every commit since your branch left the server's branch into ONE change carrying the oldest commit's message, so that message is the review description: make it the one you want reviewed.
   It keeps any \`Change-Id\` a commit already carries and stamps one into the oldest commit when it has none, rewriting your local branch's messages only.
   Never edit, remove, or regenerate a \`Change-Id\`: a different one creates a different change and orphans the first one's review, while the same one adds a patch set to it.
   Never pass \`--stack\`: a stack of changes is not published from this fleet until it can be watched by its membership pinned when its watch is armed, and the watch follows exactly one change.
3. Read the record it prints: \`ok\` must be \`true\`, and the one row of its \`changes\` table is your change. Its \`url\` is the change URL; when \`url\` is null, write \`https://<host>/c/<project>/+/<change>\` from your \`origin\` remote's host and that row's \`project\` and \`change\`.
   A failure prints a typed error record instead; fix what it names and publish again, which updates the same change rather than creating another.
Then append \`done [at=<epoch>]: PR {change url} published for review\` to the status file and stop. You are finished.
That \`done:\` is accepted only when the change's current patch set on the server carries this copy's HEAD tree, so commit nothing after publishing; if you must change the work, commit it and publish again before reporting done.
A \`done:\` whose URL is not the canonical \`https://<host>/c/<project>/+/<number>\` change URL is refused.
There is no pull request, no \`gh-axi\` call, and no forge CI result to report: a human reviewer approves and submits the change on the server, and firstmate relays that outcome.
EOF
}

# Spawn supplies this overlay once the task's project and yolo are known.
# Promotion uses the same renderer; scaffold-time briefs intentionally have no
# yolo input. Empty output preserves every unconfigured or yolo-on contract.
fm_dod_ready_hold_block() {  # <config-dir> <project-dir> <yolo> <forge> <mode>
  local label label_q pipeline=''
  [ "$3" = off ] || return 0
  case "$4:$5" in none:no-mistakes|github:no-mistakes|none:direct-PR|github:direct-PR) ;; *) return 0 ;; esac
  label=$(fm_ready_hold_label "$1" "$(basename "$2")") || return 1
  [ -n "$label" ] || return 0
  printf -v label_q '%q' "$label"
  if [ "$5" = no-mistakes ]; then
    pipeline='Require no-mistakes to create the PR as a draft and keep it draft until this label has been applied and verified; if its configured PR step cannot guarantee that ordering, report the blocker to firstmate before starting it.'
  fi
  cat <<EOF

# Ready-hold safety contract
This section supersedes every earlier instruction that marks a PR ready without first applying its ready-hold label.
This task requires the configured GitHub ready-hold label \`$label_q\` while it waits for merge approval.
In the same step as marking the PR ready, derive <number> and <owner>/<repo> from the canonical PR URL; never let the current directory choose the repository.
The label alone never justifies the hold: first post a comment on the PR itself with \`gh-axi pr comment <number> --repo <owner>/<repo> --body 'Hold: <reason>; owner <owner>'\`, giving the written reason for the hold and naming the specific owner who will release it; no comment, no hold.
\`fm-pr-refresh.sh ready\` refuses to apply this label, hold retained, until that comment exists or its caller passes \`--hold-reason <reason> --hold-owner <owner>\` for it to post first.
Then run \`gh-axi pr edit <number> --repo <owner>/<repo> --add-label $label_q\` and verify the label is present with \`gh pr view <PR URL> --json labels\`.
Only after that verification may you run \`gh-axi pr ready <number> --repo <owner>/<repo>\`.
Apply and verify the label before any ready transition performed on your behalf, including by no-mistakes or \`fm-pr-refresh.sh\`.
$pipeline
Before reporting done, read the PR labels and comments again and confirm the configured label and that reason-and-owner comment are both still present.
If posting the comment or applying or verifying the label fails, keep the PR draft and report the failure to firstmate.
Never remove the ready-hold label yourself; firstmate's approved merge path releases it to the project's merge bot.
EOF
}

fm_dod_queue_only_block() {  # <config-dir> <project-dir> <forge> <mode>
  local names name flags=''
  case "$3:$4" in none:no-mistakes|github:no-mistakes|none:direct-PR|github:direct-PR) ;; *) return 0 ;; esac
  names=$(fm_queue_only_checks "$1" "$(basename "$2")") || return 1
  [ -n "$names" ] || return 0
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    printf -v name '%q' "$name"
    flags="$flags --queue-only $name"
  done <<QUEUE_ONLY
$names
QUEUE_ONLY
  cat <<EOF

# Merge-queue required checks
This section supersedes every earlier CI-wait instruction for the checks it names below, and for no others.
This project runs some of its required checks only in its merge queue, so they never report on a pull-request head.
Name them on every CI wait you run:
\`$_FM_DOD_LIB_DIR/fm-pr-checks.sh --watch$flags <pr-url>\`.
The wait then reports each one as QUEUE-ONLY CHECK and stops blocking on it, while every other required check must still be green and a named check that reports red on the head still fails.
A named check missing from the head is expected, so never rerun CI, push again, or report a blocker over it.
EOF
}

fm_dod_block() {  # <mode> <task-id> [branch] [<forge>] [<base>] [<consent>] [<ticket-header>] [<ticket-nm-retitle>] [<project-name>]
  local mode=$1 id=$2 forge=${4:-none} base=${5:-} consent=${6:-} ticket_header=${7:-} ticket_retitle=${8:-} project=${9:-}
  local branch=${3:-fm/$id} pr_base='' nm_base='' draft_create='--draft' base_q contract_forge='' contract_consent='' forge_cli=gh-axi draft_check origin_steps retitle_cmd adapter ci_wait='' ready_wait='' refresh='' refresh_home_q ci_cost='' local_scope='' hold_scope='' prepush='' prepush_home_q prepush_cmd
  fm_forge_valid_for_mode "$forge" "$mode" fm_dod_block || return 1
  fm_base_branch_valid "$base" "$mode" "$forge" fm_dod_block || return 1
  if [ -n "$consent" ]; then
    if [ "$mode" = local-only ]; then
      echo "error: fm_dod_block: upstream consent authorizes a publication that local-only never performs; drop it" >&2
      return 1
    fi
    contract_consent=" upstream-consent=$consent"
  fi
  if [ -n "$project" ] && ! fm_boat_prepush_lookup "$(fm_boat_prepush_config_dir)" "$project"; then
    echo "error: fm_dod_block: $FM_BOAT_PREPUSH_ERROR" >&2
    return 1
  fi
  if [ -n "$project" ] && [ -n "$FM_BOAT_PREPUSH_DECLARED" ]; then
    printf -v prepush_home_q '%q' "${FM_HOME:-<task-home>}"
    prepush_cmd="FM_HOME=$prepush_home_q $_FM_DOD_LIB_DIR/fm-boat-prepush.sh --timeout $FM_BOAT_PREPUSH_TIMEOUT"
    if [ -n "$base" ]; then
      printf -v base_q '%q' "$base"
      prepush_cmd="$prepush_cmd --base $base_q"
    fi
    [ -z "$FM_BOAT_PREPUSH_HISTORY_DEPTH" ] ||
      prepush_cmd="$prepush_cmd --history-depth $FM_BOAT_PREPUSH_HISTORY_DEPTH"
    prepush_cmd="$prepush_cmd --expected-head '<PR head SHA>'"
    prepush="
Before marking the pull request ready, read its current head commit from the forge with \`gh-axi api repos/<owner>/<repo>/pulls/<number> --jq .head.sha\` and record the full commit ID as \`<PR head SHA>\`.
Run the pre-ready heavy-test check from a project checkout whose HEAD matches that commit with \`$prepush_cmd\`, substituting the recorded commit ID for \`<PR head SHA>\`.
The command refuses a mismatched checkout; bring the project checkout to that PR head before running it.
It runs this change's planner-selected heavy test lanes one at a time on one disposable machine and prints a per-lane verdict.
A nonzero exit stops the ready transition.
Append \`blocked [at=<epoch>]: pre-ready check red - {the failing lanes}\` to the status file and stop, rather than marking the pull request ready.
After the check succeeds and before marking the pull request ready, read the pull request head again with \`gh-axi api repos/<owner>/<repo>/pulls/<number> --jq .head.sha\` and confirm it still equals the \`head\` in \`verdict.json\` under the check's printed output directory.
If the pull request head moved, the verdict is stale: check out the new head and repeat the check and head comparison before marking ready.
A verdict from a different commit is not evidence about this one.
This check is a pre-ready gate, not a replacement for the forge's required checks."
  fi
  draft_check="(\`gh-axi pr view <PR URL>\` must print \`draft: no\`, naming the PR by its full URL so the read can never resolve against another repository); if it is a draft, mark it ready with \`gh-axi pr ready <PR URL>\`."
  retitle_cmd="
Edit it with \`gh-axi pr edit <PR URL> --title '<the corrected title>'\`, then read it back with \`gh-axi pr view <PR URL>\` and confirm the title it prints is the corrected one."
  # A fork clone is why the target is resolved rather than defaulted: \`gh pr
  # create\` with no -R opens the PR on a FORK's parent repository.
  origin_steps="Resolve the PR target from \`origin\` first and name it on the create - never leave the repository for \`gh\` to pick, because \`gh pr create\` with no \`-R\` defaults to a FORK's parent repository, and on a fork clone that opens the PR on a repository nobody authorized:
1. \`git remote get-url origin\` - the \`<owner>/<repo>\` it names is your PR target, and \`origin\` is the only remote you push to.
2. \`git symbolic-ref --quiet --short refs/remotes/origin/HEAD\` - drop the leading \`origin/\` for your base branch; when it prints nothing, read the \`HEAD branch:\` line of \`git remote show origin\`. When the Delivery contract above names a base branch, use that branch instead of the default.
3. \`git push -u origin $branch\`, then \`gh-axi pr create -R <owner>/<repo> --base <base branch> --head $branch --draft --title ... --body ...\`."
  case "$forge" in
    none|github)
      ci_wait="For a separate GitHub CI wait, use \`$_FM_DOD_LIB_DIR/fm-pr-checks.sh --watch <pr-url>\` (policy: \`fm-pr-checks-lib.sh\`); advisory checks do not block."
      ready_wait=" When checks were skipped while draft, read the ready time with \`gh api --paginate repos/<owner>/<repo>/issues/<number>/timeline --jq '.[] | select(.event == \"ready_for_review\") | .created_at' | tail -n 1\` and wait with \`$_FM_DOD_LIB_DIR/fm-pr-checks.sh --watch --after <ready time> <pr-url>\`, so no check skipped before the ready transition counts."
      printf -v refresh_home_q '%q' "${FM_HOME:-<task-home>}"
      refresh="
For a conflict-only rebase or conflict resolution of an already-open PR, use \`FM_HOME=$refresh_home_q $_FM_DOD_LIB_DIR/fm-pr-refresh.sh prepare $id <pr-url>\` before any push or pipeline refresh; its header owns classification, publication wrapping, and the firstmate-controlled ready call.
In direct-PR mode, pass the publication command after \`--\` to that helper; in no-mistakes mode, prepare first and let the pipeline publish.
This hold overrides the ordinary ready/done instructions below: keep the draft and declared wait until firstmate explicitly asks for the helper's \`ready\` call.
Do not report done or mark it ready while \`state/$id.pr-refresh\` exists."
      ;;
  esac
  if [ "$forge" = forgejo ]; then
    contract_forge=' forge=forgejo'
    forge_cli=tea
    draft_create='a title prefixed with WIP:'
    draft_check="(\`tea api --repo <owner>/<repo> /repos/{owner}/{repo}/pulls/<number>\` must show \`draft\` as false, where <owner>/<repo> and <number> come from your PR URL); Forgejo marks a draft by a work-in-progress title prefix such as \`WIP:\`, so if it is a draft, remove that prefix with \`tea pulls edit <number> --repo <owner>/<repo> --title '<title without the prefix>'\`."
    origin_steps="Resolve the PR target from \`origin\` first and name it on the create, never leaving the repository for the CLI to default: \`git remote get-url origin\` names the \`<owner>/<repo>\` you open the PR on, and \`origin\` is the only remote you push to."
    retitle_cmd="
Edit it with \`tea pulls edit <number> --repo <owner>/<repo> --title '<the corrected title>'\`, then read the pull request back with \`tea api --repo <owner>/<repo> /repos/{owner}/{repo}/pulls/<number>\` and confirm the title it prints is the corrected one."
  fi
  IFS= read -r -d '' local_scope <<'EOF' || true
Run locally only the tests for what you changed, plus affected lint and formatting checks.
Do not start a full monorepo test run separately; required project hooks still run.
Before committing or an authorized push, ensure the project's hooks are installed in your isolated checkout using its documented install step (for example, `pnpm install` / Husky prepare, or its documented `core.hooksPath` pointing at the repository's own hooks directory), and let them run.
Preserve Firstmate's hook wrappers, which chain the project's hooks, and never replace them to install project hooks.
Never bypass project hooks with `core.hooksPath=/dev/null`, `--no-verify`, `HUSKY=0`, or an equivalent override, and never bypass the no-mistakes gate.
If a hook hangs, needs interactive input, or conflicts with the no-mistakes gate, use the project's documented noninteractive or offloaded check path that preserves its required checks; if none exists, report the hook and reason as blocked instead of disabling it.
Where this delivery path authorizes you to push a branch that forge CI runs on, finish local iteration and push ONCE per task when ready; no-mistakes owns its push, and local-only never pushes.
A Gerrit `gerrit-axi publish` patch set or an external-review re-upload made to correct the work before reporting done is not a second push and is not reported as blocked, because no forge CI runs on it.
PR CI is the full regression gate for PR delivery; keep CI spend down and never trigger extra CI reruns yourself, including failed-job reruns or manual workflow dispatches.
Never treat a ci_rerun result as proof a failed check reran; when a rerun is authorized, rerun the failed run by ID with `gh run rerun <id> --failed` and read back that same run's attempt and conclusion before reporting a check fixed.
The pipeline still owns its configured test step, repair loop, and `ci.rerun_transient`.
EOF
  # The heavy-slot rule names an absolute helper, so it is appended rather than
  # written into the quoted block above.
  local_scope+="This machine runs only a few memory-heavy commands at once, and an ordinary Node build or test run claims one of those places by itself.
Run a heavy command that cannot see Firstmate's Node preload - one whose script replaces \`NODE_OPTIONS\` instead of appending to it, or that runs outside Node - through \`$_FM_DOD_LIB_DIR/fm-build-lock.py -- <command>\`, so it waits for a place instead of exhausting the machine.
Waiting for a place is expected, not a failure.
"
  ci_cost="When a required check is red, read its failure log.
Never push an empty, no-op, or \"retrigger\" commit to rerun CI."
  hold_scope="Do not hold an otherwise-ready PR as a draft, or add a hold label or equivalent marker, as your own default judgment call.
Apart from the conflict-refresh hold \`fm-pr-refresh.sh prepare\` sets, which firstmate lifts, every hold is a written-reason-and-owner hold: you post a written reason as a comment on the PR itself, in the form \`Hold: <reason>; owner <owner>\`, and name a specific owner responsible for lifting it, before any hold label is applied, and this project's configured ready-hold label, when its contract applies, is no exception; no comment, no hold.
When you keep the PR draft under the written-reason-and-owner hold, append \`paused [at=<epoch>]: {reason}; owner {owner}\` instead of done, matching the comment you posted on the PR."
  if [ -n "$base" ]; then
    printf -v base_q '%q' "$base"
    pr_base=", against the base branch \`$base\` (\`--base $base_q\`), not the repository default"
    nm_base="This task's base branch is \`$base\`, not the repository default: pass \`--base-branch $base_q\` on every \`no-mistakes axi run\` that starts a run, so the pipeline rebases onto, opens its PR against, and watches CI for that branch.
"
  fi
  case "$mode:$forge" in
    direct-PR:gerrit)
      cat <<EOF
# Definition of done
Delivery contract: mode=direct-PR forge=gerrit shape=squash$contract_consent
Ship branch: $branch$ticket_header
$local_scope
This task ships **direct-PR** to a Gerrit review server: you publish the change yourself, without the no-mistakes pipeline.
Gerrit has no pull requests, so there is nothing to open; publishing creates the change.
The task is complete only when committed on your branch.
$ci_wait
When it is implemented and committed, publish it.
EOF
      fm_gerrit_publish_block
      cat <<EOF
Do NOT run /no-mistakes.
EOF
      ;;
    no-mistakes:gerrit)
      cat <<EOF
# Definition of done
Delivery contract: mode=no-mistakes forge=gerrit shape=squash$contract_consent
Ship branch: $branch$ticket_header
$local_scope
This project's review server is Gerrit: it has no pull requests and no forge CI the pipeline can watch, so **no-mistakes runs here as a review pass that ends at a ready branch**, and you then publish that branch as one change.
Pass \`--skip push,pr,ci\` on every \`no-mistakes axi run\` for this task, and skip nothing else: \`review\`, \`test\`, \`document\`, and \`lint\` are the whole point of the run.
Those three are the only steps that reach a forge, and skipping them is a supported outcome, not a degraded one.
The implementation is complete only when committed on your branch; the TASK is complete only when that reviewed work is published as a change.
As soon as the implementation is committed and your tree is clean, invoke /no-mistakes yourself and drive the run to its outcome: do not report done first, and do not wait for firstmate to send you the pipeline.
Your only \`done:\` is the published-for-review line below, and a ship \`done:\` naming no change is refused rather than recorded, because the work is not published.

EOF
      fm_nm_driving_block "$forge"
      cat <<EOF

Because \`push\` is skipped, the pipeline's fixes DO NOT arrive in your checkout: each fix round commits onto a branch inside no-mistakes' own local gate repository, and with no push nothing carries those commits back to you.
Your tree never goes dirty and nothing interrupts you, so a passed run whose fixes are still in the gate looks exactly like a passed run whose fixes you already have.
You may not publish until you have closed that gap:
1. After the run reaches its outcome, read \`branch_sync.next_action\` from \`no-mistakes axi status\`.
2. When its code is \`recover_custody\`, run the exact command that status prints - \`no-mistakes axi sync --recover\` - and confirm \`branch_sync.state\` comes back \`custody_returned\` on a clean tree. The printed command is authoritative if it differs. The \`run_pipeline\` next action status reports after recovery is not an instruction to run again: the recovered head is the one the passed run validated, so publish it.
3. Confirm with \`git log\` that \`$branch\` now carries every fix commit the run made, whether or not step 2 was needed.
An unrecovered fix round is an unfinished task, never housekeeping: publishing without it is how the UNFIXED code reaches review.
Your ready report is refused while the run still holds your branch, while its outcome is missing or not passing, or while your HEAD's tree differs from the run's result.

When the run's outcome is passed, passed-with-skips, or passed-with-override and step 3 holds, publish.
The squashed change carries only the oldest commit's message, so the pipeline's own fix commits never reach the reviewer's description; your report is how they reach the captain.
After publishing and immediately before your ready report, append one line \`note [at=<epoch>]: pipeline changes: {finding} - {fix it made}; {finding} - {fix it made}\` to the status file, one short clause per finding the run fixed, taken from the run's \`fixes\` table and the gate findings its drive calls returned (\`no-mistakes axi logs --step <step> --full\` has the detail); write \`note [at=<epoch>]: pipeline changes: none\` when it fixed nothing.
EOF
      fm_gerrit_publish_block
      ;;
    direct-PR:external)
      fm_external_review_backup || return 1
      adapter=$(fm_external_review_adapter_body) || return 1
      cat <<EOF
# Definition of done
Delivery contract: mode=direct-PR forge=external$contract_consent
Ship branch: $branch
$local_scope
This task ships **direct-PR** through an external review tool: the tool uploads a snapshot of your local commits itself, so you never push a branch to publish, and there is no pull request to open.
The task is complete only when committed on your branch.
EOF
      if [ -n "$FM_REVIEW_BACKUP_REMOTE" ]; then
        printf '%s\n' "Before uploading, push a durable copy to the backup remote as your first rule names; your done is accepted only when that copy holds your HEAD."
      fi
      cat <<EOF
Follow the review tool instructions below to validate, upload, and bring the review to the stopping point they name.
Write the review title and description in plain English for a reviewer who lacks your context, with no direct address.
Then append \`done [at=<epoch>]: review {url} uploaded for review\` to the status file and stop, with the review's full URL exactly as the tool printed it.
EOF
      if [ -n "$FM_REVIEW_BACKUP_REMOTE" ]; then
        printf '%s\n' "Commit nothing after uploading; if further changes need another backup push, report them to firstmate as a blocked event instead."
      else
        printf '%s\n' "Commit nothing after uploading; if you must change the work, commit it and upload again before reporting done."
      fi
      cat <<EOF
Do NOT run /no-mistakes. A human approves and merges the review; firstmate relays the outcome.

## Review tool instructions (home configuration)
EOF
      printf '%s\n' "$adapter"
      ;;
    direct-PR:*)
      cat <<EOF
# Definition of done
Delivery contract: mode=direct-PR$contract_forge$contract_consent
Ship branch: $branch$ticket_header
$local_scope
This task ships **direct-PR**: you raise the PR yourself, without the no-mistakes pipeline.
The task is complete only when committed on your branch.
$refresh
$ci_wait
When it is committed, publish your branch to \`origin\` and open a draft PR with \`$forge_cli\` using \`$draft_create\`$pr_base.
Finish local implementation and focused validation before opening the draft.
$ci_cost
If the log shows no cause in your own change, append \`blocked [at=<epoch>]: unrelated CI failure - job {job name}, run {run URL}\` to the status file and stop; report the evidence to firstmate without rerunning CI.
If CI requires a code change, report the failing job and run to firstmate as a blocked event; do not start another worker-driven push round.$prepush
Once local validation has passed and the work is ready for review, mark the PR ready before the final CI wait so suites skipped on drafts can run.$ready_wait
The ready transition must not require another commit or push.
$origin_steps
Before you report done, read the PR back from the forge and confirm it is not a draft $draft_check
A draft cannot be merged, so a done report on one leaves the merge unasked.
Then append \`done [at=<epoch>]: PR {url}\` to the status file and stop.
That \`done:\` is accepted only when the PR is on the repository \`origin\` names and this copy's HEAD - your latest commit - is pushed to your PR branch; the check tests that commit, not merely that a branch moved.
A PR raised on any other repository is refused rather than recorded, so if the target you resolved is not the one you expected, append \`blocked [at=<epoch>]: {what origin names}\` instead of opening it.
$hold_scope
Do NOT run /no-mistakes. The configured merge authority decides whether to merge the PR; firstmate relays the outcome.
EOF
      ;;
    local-only:*)
      cat <<EOF
# Definition of done
Delivery contract: mode=local-only
Ship branch: $branch$ticket_header
$local_scope
This task ships **local-only**: no remote, no PR, no pipeline.
The task is complete only when committed on your branch \`$branch\`. Do NOT push, do NOT open a PR, do NOT merge.
A \`done:\` is accepted when the named head is on this project's shared local branch, not only on a detached copy; the check tests that head, not merely that a branch moved.
Keep your branch a clean fast-forward onto the current default branch - if \`main\` has advanced, rebase onto it so the eventual merge stays a fast-forward.
When it is implemented and committed, append \`done [at=<epoch>]: ready in branch $branch\` to the status file and stop.
The configured merge authority approves the ready branch, then firstmate merges it into local \`main\` through the guarded fast-forward path.
EOF
      ;;
    no-mistakes:*)
      cat <<EOF
# Definition of done
Delivery contract: mode=no-mistakes$contract_forge$contract_consent
Ship branch: $branch$ticket_header
$local_scope
The implementation is complete only when committed on your branch; the TASK is complete only when the pipeline has turned that commit into a PR with green checks.
As soon as the implementation is committed and your tree is clean, invoke /no-mistakes yourself and drive the run to its outcome: do not report done first, and do not wait for firstmate to send you the pipeline.
The pipeline owns the push; never push from this copy.
$refresh
Never hand-fix or push around the pipeline's repair loop.
$ci_cost
When no-mistakes owns CI, report unrelated failures through its CI step; its "skip as unrelated with evidence" path remains valid.
Follow the CI-round policy below before authorizing further CI repairs.

## CI-round policy
After three CI rounds on one PR, stop speculative publication: a fourth or later round requires a locally reproduced failure and a locally verified fix.
Count distinct published PR heads that started CI, including the initial publication, across pipeline runs, retries, rebases, and worker replacements; never reset the count by restarting validation.
Multiple workflows on one head, draft-to-ready events, and reruns on that same head do not create another head round; worker-triggered reruns remain forbidden.
Only where the target project sets \`auto_fix.ci: 2\` does a new PR's run allow the initial publication and at most two automatic repair attempts; other values allow different per-run attempts, and no value is a lifetime PR counter, so recount the PR's published heads after each CI outcome.
Once the PR has three published heads and its CI is still red, stop pushing and stop accepting automatic repair rounds: at the next gate, respond instead of approving another fix round.
Before responding, read all failing logs after the head's executing checks settle and give the complete actionable failure set to the pipeline in that one gate response.
Require in that response's \`--instructions\` that the pipeline reproduce each actionable failing check locally before editing, run heavy reproduction and verification inside the project's heavy-slot wrapper, apply the root-cause fix, and verify the same command passes on the candidate head before publishing once.
Require recorded evidence of the failing command and result before the fix, the passing command and result after it, and the candidate head; relevant passing tests alone are not proof that the CI failure was reproduced.
If local reproduction or verification is unavailable or fails, require the pipeline to hold publication and report the blocker to firstmate; do not authorize a speculative push, an empty commit, a restart to reset the budget, or a worker fix outside the pipeline.
If the pipeline publishes a further round without a gate, report its version, the observed rounds, and the needed configuration or upstream enforcement to firstmate without editing shared daemon configuration yourself; a brief instruction is not a deterministic guard on the daemon.

As soon as the pipeline opens its PR, read it by its full URL.$prepush
If it is a draft, confirm the pipeline's local review, test and lint steps passed and the work is ready, then mark it ready using the forge command below BEFORE waiting for CI green.
A draft-skipping workflow needs that ready transition to run its full suites; skipped draft checks alone never prove the ready PR green.
If this head's checks were skipped while it was draft, require fresh results from the workflows the ready transition triggers on this head before treating CI as green; otherwise completed, non-skipped results on this same head count.$ready_wait
Your only \`done:\` is the CI-ready line below, and a ship \`done:\` naming no PR is refused rather than recorded, because the work is not shipped.
${nm_base}
EOF
      fm_nm_driving_block "$forge"
      [ -z "$ticket_retitle" ] || cat <<EOF
$ticket_retitle$retitle_cmd
EOF
      cat <<EOF

$ci_wait
After /no-mistakes reports CI green (the CI-ready return point - do not wait for it to keep monitoring in the background until merge), read the PR back from the forge and confirm it is not a draft $draft_check
If that read found a draft whose head checks were skipped while draft, wait for the newly ready PR's fresh results on that head before reporting done; completed, non-skipped results on the same head otherwise stand.$ready_wait
A draft cannot be merged, so a done report on one leaves the merge unasked.
Then append \`done [at=<epoch>]: PR {url} checks green\` and stop. You are finished.
That CI-ready \`done:\` is accepted only when this copy's HEAD - your latest commit - is one the /no-mistakes run pushed, so commit nothing after the run; the check tests that commit, not merely that a branch moved.
$hold_scope
EOF
      ;;
    *)
      echo "error: fm_dod_block: unknown delivery mode '$mode'" >&2
      return 1 ;;
  esac
}

# 0 when <sha> is contained in a ref under <namespace> in <repo>.
# --contains tests that exact commit, so a branch that moved to a different
# tip does not count.
fm_dod_ref_contains() {  # <repo> <ref-namespace> <sha>
  local repo=$1 ns=$2 sha=$3 hit
  [ -n "$repo" ] && [ -d "$repo" ] || return 1
  [ -n "$sha" ] || return 1
  hit=$(git -C "$repo" for-each-ref --format='%(refname)' --contains="$sha" --count=1 "$ns" 2>/dev/null) || return 1
  [ -n "$hit" ]
}

# 0 when a done: note reports the no-mistakes CI-ready PR (`PR <url> checks
# green`, with any surrounding text). bin/fm-crew-state.sh takes its CI-ready
# path on this same test, so every CI-ready line it acts on is gated.
fm_dod_note_reports_ci_ready() {  # <note>
  case "$1" in
    *"checks green"*) ;;
    *) return 1 ;;
  esac
  fm_dod_note_has_pr_reference "$1"
}

# 0 when a note contains a PR/MR URL or a PR #<n> / PR#<n> token,
# not the bare letters PR inside words such as PROD or PROPERTIES.
fm_dod_note_has_pr_reference() {  # <note>
  printf '%s' "$1" \
    | grep -Eq '(^|[^[:alnum:]])PR[[:space:]]*#[0-9]+([^[:alnum:]]|$)|/pull/[0-9]+([^[:alnum:]]|$)|/pulls/[0-9]+([^[:alnum:]]|$)|/merge_requests/[0-9]+([^[:alnum:]]|$)'
}

# 0 when a done: note reports a change published to a Gerrit review server
# (`PR <change url> published for review`), which is the ready report of both
# publishing modes on that forge.
fm_dod_note_reports_published_change() {  # <note>
  case "$1" in
    *PR*"published for review"*) return 0 ;;
  esac
  return 1
}

# 0 when a done: note reports a review uploaded through an external review tool
# (`review <url> uploaded for review`), the ready report on forge=external.
fm_dod_note_reports_uploaded_review() {  # <note>
  case "$1" in
    review\ https://*\ uploaded\ for\ review*) return 0 ;;
  esac
  return 1
}

# The review URL from a `done: review <url> uploaded for review` note, or empty.
fm_dod_review_url_from_done_note() {  # <note>
  local url
  fm_dod_note_reports_uploaded_review "$1" || return 1
  url=${1#review }
  url=${url%% *}
  printf '%s\n' "$url"
}

# The forge=external half of the gate. The snapshot lives in a tool firstmate
# cannot read, so a URL that passes fm_external_review_url_parse is the whole
# claim unless spawn recorded a personal backup remote (backup_remote= and
# backup_prefix= in <meta>); then HEAD must also be on that remote's backup
# namespace. A PR report is refused, because no pull request exists here.
fm_dod_accept_external_review_done() {  # <worktree> <project> <line> <meta>
  local wt=$1 project=$2 line=$3 meta=$4 note url remote prefix sha
  note=$(status_line_note "$line")
  if ! url=$(fm_dod_review_url_from_done_note "$note"); then
    printf '%s\n' "this project ships through an external review tool, so the ready report is \`review <url> uploaded for review\`, never a PR"
    return 1
  fi
  if ! fm_external_review_url_parse "$url"; then
    printf '%s\n' "the review URL $url is not a canonical https review URL (no query, fragment, or forge pull request), or does not match config/external-review-url"
    return 1
  fi
  remote=$(fm_dod_meta_value "$meta" backup_remote)
  [ -n "$remote" ] || return 0
  prefix=$(fm_dod_meta_value "$meta" backup_prefix)
  if [ -z "$prefix" ]; then
    printf '%s\n' "the task records backup remote $remote with no backup prefix, so the durable copy cannot be verified"
    return 1
  fi
  if [ -z "$wt" ] || [ ! -d "$wt" ] || ! sha=$(git -C "$wt" rev-parse --verify HEAD 2>/dev/null); then
    printf '%s\n' "named head cannot be verified: worktree missing or not a git copy"
    return 1
  fi
  fm_dod_ref_contains "$wt" "refs/remotes/$remote/$prefix*" "$sha" && return 0
  fm_dod_ref_contains "$project" "refs/remotes/$remote/$prefix*" "$sha" && return 0
  printf '%s\n' "named head $sha is not on the backup remote $remote under $prefix; push the durable copy and fetch it before reporting done"
  return 1
}

# 0 when this ship done: is one the gate must accept or refuse. Every ship
# done: is, no-mistakes included: that worker runs its own pipeline straight
# from its implementation commit, so a done it appends before shipping is an
# unshipped claim to refuse, not a handoff to wave through.
# Empty mode is treated as no-mistakes, the unregistered-project default.
fm_dod_should_gate_ship_done() {  # <kind> <mode> <line>
  [ "$1" = ship ] || return 1
  [ "$(status_line_verb "$3")" = "done" ] || return 1
  case "$2" in
    no-mistakes|''|direct-PR|local-only) return 0 ;;
    *) return 1 ;;
  esac
}

# 0 when a no-mistakes ship done: reports shipped work. Its two ready lines are
# the CI-ready PR and, on a Gerrit project, the published change, and both name
# the PR's URL; anything else is a local commit reported as a finished task.
fm_dod_nm_done_reports_shipped_work() {  # <note>
  case "$1" in
    *PR\ https://*|*PR\ http://*) ;;
    *) return 1 ;;
  esac
  fm_dod_note_reports_ci_ready "$1" && return 0
  fm_dod_note_reports_published_change "$1" && return 0
  return 1
}

# The PR/MR URL from a `done: PR <url>...` note, or empty.
fm_dod_pr_url_from_done_note() {  # <note>
  local note=$1 url
  case "$note" in
    PR\ https://*|PR\ http://*) ;;
    *) return 1 ;;
  esac
  url=${note#PR }
  url=${url%% *}
  printf '%s\n' "$url"
}

# The last recorded <key>= value in <meta>, or empty.
fm_dod_meta_value() {  # <meta> <key>
  grep "^$2=" "$1" 2>/dev/null | tail -1 | cut -d= -f2-
}

# 0 when the forge's head for a PR is the head the done names. In no-mistakes
# mode the pipeline pushes it, possibly with commits the worker clone never
# fetched. A direct-PR worker pushes from its own copy, so its named head stays
# that copy's HEAD and a later unpushed commit is refused.
fm_dod_forge_head_is_named_head() {  # <mode>
  case "$1" in
    no-mistakes|'') return 0 ;;
  esac
  return 1
}

# 0 when <url> is the task's recorded pr= and the forge holds its head:
# bin/fm-pr-check.sh recorded the forge's pr_head= for it in no-mistakes mode,
# or the merge poll recorded it merged (<state>/<id>.pr-poll-merge-notified,
# bin/fm-pr-lib.sh). That head is stored outside the worker copy even when
# this clone never fetched it or fleet sync pruned its branch after a squash
# merge. A recorded Gerrit change needs neither: its pr= is written only after
# the live published-tree check accepted it.
fm_dod_recorded_pr_on_forge() {  # <state> <id> <meta> <mode> <url>
  local state=$1 id=$2 meta=$3 mode=$4 url=$5
  [ -n "$meta" ] && [ -f "$meta" ] || return 1
  [ "$(fm_dod_meta_value "$meta" pr)" = "$url" ] || return 1
  if fm_dod_forge_head_is_named_head "$mode" && [ -n "$(fm_dod_meta_value "$meta" pr_head)" ]; then
    return 0
  fi
  ( fm_pr_url_parse "$url" \
    && { [ "$FM_PR_PROVIDER" = gerrit ] \
      || fm_pr_poll_merge_already_notified "$state" "$id" \
        "$FM_PR_PROVIDER" "$FM_PR_HOST" "$FM_PR_PATH" "$FM_PR_NUMBER"; } )
}

# 0 when <url> names a Gerrit change whose current patch set carries the tree of
# the worktree's HEAD. The revision is read live and bounded, because the server
# is the only place a refs/for/ push leaves it, and it must already be an object
# in the worktree - the publish that made it ran there - so a patch set pushed
# from elsewhere matches only once this copy holds it.
fm_dod_gerrit_change_carries_head() {  # <worktree> <url>
  local wt=$1 url=$2 revision head_tree revision_tree lib
  fm_pr_url_parse "$url" || return 1
  [ "$FM_PR_PROVIDER" = gerrit ] || return 1
  lib="$_FM_DOD_LIB_DIR/fm-pr-lib.sh"
  # shellcheck disable=SC2016  # The inner script expands after bash -c receives positional args.
  revision=$(fm_run_timed 10 bash -c '
    . "$1"
    fm_pr_gerrit_read_revision "$2" "$3" || exit 1
    printf "%s\n" "$FM_PR_RECORD_REVISION"
  ' _ "$lib" "$FM_PR_HOST" "$FM_PR_NUMBER" 2>/dev/null) || return 1
  fm_pr_head_valid "$revision" || return 1
  head_tree=$(git -C "$wt" rev-parse --verify --quiet 'HEAD^{tree}' 2>/dev/null) || return 1
  revision_tree=$(git -C "$wt" rev-parse --verify --quiet "$revision^{tree}" 2>/dev/null) || return 1
  [ -n "$head_tree" ] && [ "$head_tree" = "$revision_tree" ]
}

# 0 when the worker copy holds the result of its own passed no-mistakes run:
# the run's outcome is passed, passed-with-skips or passed-with-override (the
# passing set bin/fm-crew-state.sh reads), that pipeline owns no unreturned work (branch_sync.next_action.code is neither
# recover_custody nor continue_active_run) and HEAD's tree equals the tree of the
# pipeline's current head resolved in this copy. On a Gerrit project push is
# skipped, so a fix round's commits stay in the gate until custody is recovered,
# and a copy that publishes before recovering has a server patch set that agrees
# with its own unfixed HEAD - the published-tree check alone accepts it. Trees
# are compared rather than ancestry because the publish stamps a Change-Id and
# rewrites the branch's messages. An unreadable status refuses, as an unreadable
# change does. 1 when refused; stdout then holds a one-line reason.
fm_dod_nm_custody_returned() {  # <worktree>
  local wt=$1 out outcome code pipeline_head head_tree pipeline_tree
  if ! out=$(fm_nm_run_checked "$wt" 15 axi status) || ! printf '%s\n' "$out" | grep -q '^run:'; then
    printf '%s\n' "the no-mistakes run for this copy could not be read, so its fixes cannot be proven recovered"
    return 1
  fi
  outcome=$(fm_nm_strip_quotes "$(fm_nm_field "$out" outcome)")
  case "$outcome" in
    passed|passed-with-skips|passed-with-override) ;;
    *)
      printf '%s\n' "the no-mistakes run for this copy has outcome ${outcome:-(none)}, not a pass, so the published work is not validated"
      return 1 ;;
  esac
  code=$(fm_nm_branch_sync_nested "$out" next_action code)
  case "$code" in
    recover_custody|continue_active_run)
      printf '%s\n' "the no-mistakes run still holds this copy's branch (next action $code), so its fixes are not recovered into the published work"
      return 1 ;;
  esac
  pipeline_head=$(fm_nm_branch_sync_nested "$out" pipeline current_head)
  [ -n "$pipeline_head" ] || pipeline_head=$(fm_nm_strip_quotes "$(fm_nm_field "$out" head_sha)")
  head_tree=$(git -C "$wt" rev-parse --verify --quiet 'HEAD^{tree}' 2>/dev/null) || head_tree=
  pipeline_tree=
  if fm_pr_head_valid "$pipeline_head"; then
    pipeline_tree=$(git -C "$wt" rev-parse --verify --quiet "$pipeline_head^{tree}" 2>/dev/null) || pipeline_tree=
  fi
  if [ -z "$head_tree" ] || [ -z "$pipeline_tree" ] || [ "$head_tree" != "$pipeline_tree" ]; then
    printf '%s\n' "this copy's HEAD does not carry the no-mistakes run's result ${pipeline_head:-(unknown head)}, so the pipeline's fixes are not in the published work"
    return 1
  fi
  return 0
}

# 0 when `origin` itself carries <sha>, read live with ONE bounded `git
# ls-remote` and no local remote-tracking ref. A pooled worktree shares its
# clone's `.git/config`, and a clone whose `remote.origin.fetch` is narrowed to
# the default branch never grows a tracking ref for a task branch, so a
# correctly pushed head reads as absent to a local-ref test alone. The remote is
# the authority on what it holds, and asking it keeps a worker from widening
# that shared refspec to satisfy the gate - a write that outlives the task and
# breaks every later worktree creation once the branch is deleted. The first of
# <worktree> and <project> whose `origin` resolves is read exactly once, so an
# unreachable remote costs one timeout rather than two. This gate only reads: it
# never writes configuration, fetches objects, or creates a ref.
# Only a ref the remote advertises AT <sha> counts: it proves the commit exists
# outside the copy without this copy holding the object.
# 1 when the remote does not carry <sha> AND when it could not be read, which
# keeps an unreachable remote on today's verdict rather than accepting a head on
# no evidence.
fm_dod_named_head_on_origin() {  # <worktree> <project> <sha>
  local wt=$1 project=$2 sha=$3 repo='' candidate listing tip refname
  [ -n "$sha" ] || return 1
  for candidate in "$wt" "$project"; do
    [ -n "$candidate" ] && [ -d "$candidate" ] || continue
    git -C "$candidate" remote get-url origin >/dev/null 2>&1 || continue
    repo=$candidate
    break
  done
  [ -n "$repo" ] || return 1
  # GIT_TERMINAL_PROMPT=0 keeps a credential prompt from consuming the bound,
  # and fm_run_timed bounds every other way the read can stall.
  listing=$(GIT_TERMINAL_PROMPT=0 fm_run_timed "$FM_DOD_ORIGIN_READ_SECONDS" \
    git -C "$repo" ls-remote origin 2>/dev/null) || return 1
  [ -n "$listing" ] || return 1
  # A ref name may legally carry `$`, backticks and parentheses, so the
  # listing is fed in quoted and read with -r: it stays data at every step.
  while read -r tip refname; do
    case "$refname" in
      refs/*|HEAD) ;;
      *) continue ;;
    esac
    [ "$tip" = "$sha" ] && return 0
  done <<< "$listing"
  return 1
}

# 0 when <sha> is reachable from something that survives the disposable
# worktree: a remote-tracking ref either copy already holds, `origin` itself on
# a live read, or - for local-only, which publishes nothing and therefore never
# reads a remote - heads in the project clone.
fm_dod_named_head_reachable_outside_worktree() {  # <worktree> <project> <mode> <sha>
  local wt=$1 project=$2 mode=$3 sha=$4
  fm_dod_ref_contains "$wt" refs/remotes "$sha" && return 0
  fm_dod_ref_contains "$project" refs/remotes "$sha" && return 0
  if [ "$mode" = local-only ]; then
    fm_dod_ref_contains "$project" refs/heads "$sha"
    return
  fi
  fm_dod_named_head_on_origin "$wt" "$project" "$sha"
}

# The forge identity of <repo>'s `origin` remote as `<host>/<path>` - the same
# shape fm_pr_url_parse reports as FM_PR_HOST/FM_PR_PATH - or 1 when there is no
# origin or its URL names no forge. It maps the scp-like `git@host:owner/repo`
# form and the ssh://, git://, http:// and https:// forms; a local path,
# file://, or any other transport yields no identity, and the caller then has no
# proof either way rather than a mismatch. The host is lowercased and a trailing
# `.git` or `/` dropped, because those differ freely between a remote URL and
# the forge's own web URL without naming a different repository.
fm_dod_origin_forge_identity() {  # <repo>
  local repo=$1 url rest host path
  [ -n "$repo" ] && [ -d "$repo" ] || return 1
  url=$(git -C "$repo" remote get-url origin 2>/dev/null) || return 1
  case "$url" in
    '') return 1 ;;
    *[[:space:]]*) return 1 ;;
    ssh://*|git://*|http://*|https://*)
      rest=${url#*://}
      rest=${rest#*@}
      host=${rest%%/*}
      [ "$host" != "$rest" ] || return 1
      host=${host%%:*}
      path=${rest#*/}
      ;;
    file://*|/*|.*|*://*) return 1 ;;
    *:*)
      host=${url%%:*}
      host=${host##*@}
      path=${url#*:}
      ;;
    *) return 1 ;;
  esac
  host=$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')
  path=${path#/}
  path=${path%/}
  path=${path%.git}
  path=${path%/}
  case "$path" in
    ''|*/) return 1 ;;
  esac
  [ -n "$host" ] || return 1
  printf '%s/%s\n' "$host" "$path"
}

# 0 when two forge repository paths name the same repository. Only the path is
# compared: an origin often reaches its forge through an SSH host alias or a
# separate SSH endpoint (`github-443`, `ssh.github.com`) whose name never matches
# the host in the forge's web URL, while a fork and its parent always differ in
# owner/repository. Paths are case-insensitive on the forge, so a case
# difference between a remote URL and the URL the forge printed is not a
# different repository.
fm_dod_forge_path_equal() {  # <a> <b>
  local a b
  a=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  b=$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')
  [ "$a" = "$b" ]
}

# 0 when a direct-PR ship done: may proceed on <url>; 1 when that URL names a
# pull request on a repository that is NOT this copy's `origin`, with the
# one-line reason on stdout. `gh pr create` with no `-R` defaults to a FORK's
# parent repository, so a fork clone can raise its PR on a repository nobody
# authorized; this refuses that claim instead of recording it, including at
# bin/fm-pr-check.sh's registration. Only direct-PR is gated: a no-mistakes PR
# is published by the pipeline's own configured push target rather than by this
# copy, and local-only opens no PR at all. A Gerrit change keeps its own
# published-tree check, because a change's project path and an origin URL
# legitimately differ. When origin names no forge there is no proof either way,
# and the claim goes on to the named-head gate unchanged. A deliberate upstream
# contribution from a fork is refused here too: it needs the captain's word, not
# a silent exception.
fm_dod_pr_url_on_origin() {  # <mode> <worktree> <project> <url>
  local mode=$1 wt=$2 project=$3 url=$4 origin target
  [ "$mode" = direct-PR ] || return 0
  [ -n "$url" ] || return 0
  fm_pr_url_parse "$url" || return 0
  [ "$FM_PR_PROVIDER" != gerrit ] || return 0
  target="$FM_PR_HOST/$FM_PR_PATH"
  origin=$(fm_dod_origin_forge_identity "$wt") \
    || origin=$(fm_dod_origin_forge_identity "$project") \
    || return 0
  fm_dod_forge_path_equal "${origin#*/}" "$FM_PR_PATH" && return 0
  printf '%s\n' "the PR $url is on $target, not this copy's origin $origin: either the PR was opened on the wrong repository - open it on origin with \`gh-axi pr create -R ${origin#*/} --base <base branch>\`, because \`gh pr create\` with no -R targets a fork's parent repository - or origin still uses a renamed or transferred repository's old name - run \`git remote set-url origin <the repository's current URL>\` and report again"
  return 1
}

# 0 when <line> is not a ship done: to gate, when the task's meta records
# forge=external and fm_dod_accept_external_review_done accepts it, when it
# names the task's recorded PR whose head the forge holds, when it names a
# Gerrit change whose current patch set carries the worker copy's HEAD tree, or otherwise when its named
# head - the worker copy's HEAD - is reachable outside that disposable copy. A
# published-for-review report that names no Gerrit change is refused, as is a
# direct-PR report whose PR is on a repository other than this copy's origin
# (fm_dod_pr_url_on_origin, checked before every acceptance path), as is a
# no-mistakes report that names no PR at all, which is a local commit claimed
# as a shipped task before the pipeline the worker itself must run.
# There is no free-text SHA scan: a SHA that happens to appear in the note is
# not the named head. 1 when
# the claim is refused; stdout then holds a one-line reason and no other
# output. <state> <id> <meta> supply pr=,
# pr_head=, and the merge-notified marker; <meta> may be a captured copy
# (bin/fm-fleet-snapshot.sh), so the marker is read from <state>.
fm_dod_accept_ship_done() {  # <kind> <mode> <worktree> <project> <line> [<state> <id> <meta>]
  local kind=$1 mode=$2 wt=$3 project=$4 line=$5 state=${6:-} id=${7:-} meta=${8:-} url sha gerrit
  fm_dod_should_gate_ship_done "$kind" "$mode" "$line" || return 0
  if [ -n "$state" ] && [ -n "$id" ] && { [ -e "$state/$id.pr-refresh" ] || [ -L "$state/$id.pr-refresh" ]; }; then
    printf '%s\n' 'conflict-only refresh is held for firstmate readiness; declare a paused wait, not done, until fm-pr-refresh.sh ready clears the hold'
    return 1
  fi
  if [ -n "$meta" ] && [ "$(fm_dod_meta_value "$meta" forge)" = external ]; then
    fm_dod_accept_external_review_done "$wt" "$project" "$line" "$meta"
    return
  fi
  case "$mode" in
    no-mistakes|'')
      if ! fm_dod_nm_done_reports_shipped_work "$(status_line_note "$line")"; then
        printf '%s\n' "this no-mistakes done: reports no PR, so nothing is shipped: a local commit does not finish a no-mistakes task - run /no-mistakes from this copy, drive the run to its outcome, and report \`done: PR <url> checks green\`, or on a Gerrit project \`done: PR <change url> published for review\`"
        return 1
      fi
      ;;
  esac
  url=$(fm_dod_pr_url_from_done_note "$(status_line_note "$line")") || url=
  # The repository the PR is on is checked before any acceptance path, so a
  # wrong-repository PR is never recorded as this task's pr= either.
  fm_dod_pr_url_on_origin "$mode" "$wt" "$project" "$url" || return 1
  if [ -n "$url" ] && fm_dod_recorded_pr_on_forge "$state" "$id" "$meta" "$mode" "$url"; then
    return 0
  fi
  if [ -z "$wt" ] || [ ! -d "$wt" ]; then
    printf '%s\n' "named head cannot be verified: worktree missing"
    return 1
  fi
  if ! git -C "$wt" rev-parse --git-dir >/dev/null 2>&1; then
    printf '%s\n' "named head cannot be verified: worktree is not a git copy"
    return 1
  fi
  sha=$(git -C "$wt" rev-parse --verify HEAD 2>/dev/null) || {
    printf '%s\n' "named head could not be resolved"
    return 1
  }
  gerrit=0
  [ -n "$url" ] && fm_pr_url_parse "$url" && [ "$FM_PR_PROVIDER" = gerrit ] && gerrit=1
  if [ "$gerrit" = 0 ] && fm_dod_note_reports_published_change "$(status_line_note "$line")"; then
    printf '%s\n' "the published-for-review report does not name a Gerrit change in the canonical https://<host>/c/<project>/+/<number> form"
    return 1
  fi
  if [ "$gerrit" = 1 ]; then
    case "$mode" in
      no-mistakes|'')
        fm_dod_nm_custody_returned "$wt" || return 1 ;;
    esac
    if fm_dod_gerrit_change_carries_head "$wt" "$url"; then
      return 0
    fi
    printf '%s\n' "named head $sha is not the published content of $url: the change's current patch set does not carry this copy's HEAD tree, or it could not be read"
    return 1
  fi
  if fm_dod_named_head_reachable_outside_worktree "$wt" "$project" "$mode" "$sha"; then
    return 0
  fi
  printf '%s\n' "named head $sha is unreachable outside the worker copy: no ref either copy holds carries it and origin does not advertise it, or origin could not be read - push that commit and report again; never change remote.origin.fetch, which rewrites the clone configuration every pooled worktree shares and breaks later worktree creation once the branch is deleted, and if you need a local ref fetch it once with \`git fetch origin <branch>:refs/remotes/origin/<branch>\`"
  return 1
}
