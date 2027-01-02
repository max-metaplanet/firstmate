#!/usr/bin/env bash
# fm-boat-run.sh - run one secret-free heavy command on Boat, then Upstash Box.
# Usage:
#   FM_HOME=/absolute/home fm-boat-run.sh run --worktree DIR --output DIR
#       [--input RELATIVE_FILE]... [--artifact RELATIVE_PATH]...
#       [--timeout SECONDS] [--swap-gib 0..4]
#       [--history-depth N | --history-input FILE]
#       [--type default|large|xlarge] [--reuse-only] [--boat-account KEY_FILE]
#       [--secret-file PATH]
#       [--upload-priority live-fix|push|preflight|other]
#       -- COMMAND [ARGS...]
#   FM_HOME=/absolute/home fm-boat-run.sh reap
#   FM_HOME=/absolute/home fm-boat-run.sh reserve --org ORG [--lock-timeout SECONDS]
#       (external start reservation; contract: fm-boat-reserve.sh --help)
#   FM_HOME=/absolute/home fm-boat-run.sh cleanup-task --task ID --generation SPAWN_GEN
#   FM_HOME=/absolute/home fm-boat-run.sh caller-origin --worktree DIR
#   FM_HOME=/absolute/home fm-boat-run.sh check-result --worktree DIR --result FILE --exit CODE
# Caller-origin emits the four-field JSON for no-mistakes --caller-origin-file.
# It requires the spawn producer's frozen FM_TASK_GENERATION. Capture before a
# new run; reattachments omit that flag. Check-result prints completed,
# unavailable or adapter-failure using this same ownership validator.
# Exact worker ownership comes from FM_TASK_ID, frozen FM_TASK_GENERATION,
# and this home's state/ID.meta,
# matching endpoint_task_id, ship/scout kind, spawn_gen and canonical worktree.
# Missing frozen launch context remains create-per-command for legacy callers.
# Explicit stale/foreign context fails closed. Pipeline children use the supported
# no-mistakes axi execution-origin lookup from NO_MISTAKES_EXECUTION_REF and
# NO_MISTAKES_EXECUTION_SOCKET. Protocol 1 must bind a running run's exact
# recorded execution checkout to namespace firstmate and the originating home's
# current task/source/generation. Ambient worker IDs cannot override that binding.
# Revalidate after locking; retained evidence uses this same validator.
# Each home/task
# serializes one durable Boat job slot across worker generations. Compatible
# idle leases reuse the same account, environment, type and swap configuration;
# a changed generation or request requires confirmed deletion before replacement.
# A repointed key file fails closed. Upstash always creates per command.
# Reuse checks remaining compute credit independently of new-start quotas.
# --reuse-only (also FM_BOAT_REUSE_ONLY=1) requires a current exact owned
# compatible idle lease; it forbids fresh Boat/Upstash allocation and replacement
# after reset or transfer failure. Existing ownership, TTL and cleanup guards apply.
# --boat-account KEY_FILE selects one existing config/boat-keys account by its
# absolute key-file path (tilde expansion is accepted), or the default key path
# when config/boat-keys is absent. Relative or unknown paths fail before allocation.
# Only that account may admit or reuse a VM. There is no other Boat account or
# Upstash fallback. A lease on a different account/provider refuses until exact
# cleanup-task confirms deletion. All configured keys still screen source input.
# Admission refusals retain their exit code with result kind=refused, which
# check-result classifies as adapter-failure, forbidding local fallback.
# Without this option, ordered account and provider fallback remain unchanged.
# A full minute/hour/day start window does not prevent an owned running lease.
# Each run removes the entire job workspace, uploads screened fresh source,
# and uses fresh HOME/TMPDIR directories. Linux child-subreaper adoption, process
# sessions and an inherited token terminate and reap owned descendants, including
# detached children that clear their environment.
# This is same-task reuse, not a pristine OS. Global packages, files outside the
# job directory and services that clear their process environment can persist.
# Leases expire after 1500 idle seconds, starting only after command completion.
# A per-lease local expiry process uses the same nonblocking lock and confirmed
# deletion owner as reap; it never deletes a locked active command. Host loss
# delays idle deletion until reap. A finite 7200-second provider TTL is the
# absolute lifetime backstop, never extended; calls reserve timeout+1080 seconds
# before reusing it. TTL alone is never evidence of deletion.
# Successful retained commands report cleanup=retained and lease={owner,state,id,
# idle_expires,hard_expires}; only state=idle on an exact owned Boat lease is valid.
# Cleanup=deleted remains actual confirmed deletion. Refused process cleanup
# never permits lease retention. A saved command exit reports kind=completed and
# remote_exit independently of process_cleanup, whose state is confirmed or
# refused. Signal refusals include operation, target PID or PGID, effective_uid
# and errno. A refusal returns adapter exit 74 and requires exact sandbox
# deletion; unconfirmed deletion returns 70. Missing command-result evidence
# remains execution-unknown, even if deletion succeeds. Known completion and
# unknown execution never permit duplicate execution.
# Outside reuse-only mode, failed pre-command preparation on a reused owned
# lease permits one replacement only after confirmed deletion, preserving exact
# origin for transfer failures. Unsupported reset fails before user execution
# and forces an ephemeral
# replacement. Boat then optional Upstash admission precedes the caller's
# permitted local fallback. Cleanup-task refuses active holders,
# records a generation-closing tombstone, and deletes only that exact lease.
# Reap preserves valid idle owned leases and recovers expired/abandoned records.
# Requires python3 and Boat CLI 1.0.85+ on PATH (FM_BOAT_BIN may name a binary).
# Optional Upstash fallback requires upstash-box==0.4.0 in that Python and
# ~/.config/upstash/box-api-key, readable only by its owner (mode 0600).
# Reproducible instance-local SDK setup (no global interpreter changes):
#   python3 -m venv "$FM_HOME/state/boat-offload/upstash-sdk-0.4.0"
#   "$FM_HOME/state/boat-offload/upstash-sdk-0.4.0/bin/python3" -m pip install \
#       --index-url https://pypi.org/simple upstash-box==0.4.0
# This entry point automatically uses that interpreter when installed, so
# existing worker commands need no changes. Otherwise it uses python3 on PATH.
# The key file's presence enables fallback after all eligible Boat accounts
# decline before create. Missing key preserves the original Boat refusal.
# Uses the declared free account only: small ephemeral boxes (2 CPU, 4 GB RAM,
# 10 GB disk), no agent, snapshots, keep-alive, paid sizes or plan changes.
# This is reduced capacity versus Boat default. Explicit large/xlarge or swap
# requests cannot fall back to Upstash small. Source archives over 100 MB
# also cannot use Upstash. Smaller archives travel in sequential 8 MiB files
# through the official SDK, then are reassembled before SHA256 verification.
# The service has rejected files below its documented 100 MB per-file limit.
# Each piece and reassembly use the remaining size-aware push budget.
# Account list and environment reads consume no sandbox compute. Nonempty
# account environments fail closed, never get cleared or logged. Published
# free limits are 10 concurrent boxes and 5 CPU core-hours/month. The SDK
# exposes no account plan/remaining-CPU endpoint; these are published defaults,
# not observed account headroom. The provider enforces account-wide limits.
# Under the existing admission lock, this home reserves 2*(TTL+180) CPU seconds
# before each Upstash create, up to 5 hours/UTC month. Confirmed create rejection
# refunds that reservation; early deletion and unknown outcomes do not.
# A run that could cross a UTC month boundary declines until the new month.
# That conservative local reservation is not measured provider usage and does
# not include other homes/clients. It never authorizes paid overage.
# Upstash creates once with TTL=timeout+900, records provider/key-path/name/id,
# and confirms deletion by a complete list; reap recovers only recorded names
# and labels. Unknown creates/execution never trigger another provider/local
# command, even after successful cleanup. Provider rejection HTTP 402/429
# means budget/capacity unavailable; 401/403 means credential unavailable.
# Other create failures are unknown allocations, retained for cleanup/reap.
# Explicit upload rejections (HTTP 400/401/402/403/404/413/415/422/429) return
# unavailable only after a known create and confirmed deletion, before the user
# command is submitted. Unknown upload responses, secret/screening refusals,
# unknown create/execution and unconfirmed deletion never gain this permission.
# Local fallback remains entirely the caller's policy after both remotes
# report unavailable. Result fields are unchanged, with additive provider,
# requested_type, actual_size and Upstash resources evidence.
# SDK reference: https://github.com/upstash/box/tree/main/packages/python-sdk
# Limits: https://upstash.com/pricing/box
# Ephemeral TTL maximum is 259200 seconds; this adapter uses at most 3600.
# Accounts: optional FM_HOME/config/boat-keys, one key-file path per line,
# followed by optional live_cap=N pending_cap=N daily_cap=N paid_daily_usd=N
# environment=NAME cleanup_confirmation=deletion|list types=TYPE[,TYPE...] and org=NAME fields.
# Example (paths only, never key values):
#   ~/.config/boat/api-key
#   /absolute/second-key live_cap=6 pending_cap=6 daily_cap=170 paid_daily_usd=5 environment=temp-max-dev cleanup_confirmation=list types=default,large,xlarge
# Caps are positive integers, defaulting to 2 live, 2 pending, 75 starts/UTC day.
# paid_daily_usd is an optional positive USD amount.
# Absent, a start whose nextStartDollars is not 0 stays refused.
# When set, a start with nextStartDollars greater than 0 is allowed when this
# account's recorded paid spend for the UTC day plus that price is at most N.
# That admission skips only the day-window remaining check.
# Minute and hour windows still apply.
# Paid spend is recorded per account per UTC day in the existing daily state file.
# fm-boat-reserve.sh grants charge that same file under the same admission lock.
# Crossing the cap refuses the start as "paid daily cap reached".
# Each start also records the Boat team's extra-start bill from boat limits
# (keepGoing.usedDollars, which counts every login on the team) in that file:
# team_baseline_usd is the bill at the UTC day's first start that could read
# keepGoing, team_usd is the bill since then (never below 0) plus this start's
# quoted price (Boat bills it after the start), and team_cap_usd is
# keepGoing.capDollars. A bill under half the baseline means a new billing month,
# and the baseline becomes 0; a smaller drop is a stale read and keeps it. These
# fields only inform: no cap or stop reads them, and a missing or unreadable
# keepGoing refuses nothing and keeps today's valid recorded team fields.
# types is a comma-separated list of permitted Boat machine types:
# default (4 CPU/8 GB), large (8 CPU/16 GB), xlarge (16 CPU/32 GB).
# Empty, unknown and duplicate types are refused. Absent types means only default.
# org is an optional unique label ([A-Za-z0-9][A-Za-z0-9._-]{0,63}) naming the
# account for fm-boat-reserve.sh --org; it changes no run behavior.
# environment is an optional nonempty Boat environment name passed to new;
# --no-env remains mandatory. The default leaves environment selection to Boat.
# cleanup_confirmation defaults to deletion (poll the deletion operation).
# Use list for keys that cannot read deletion status: poll a complete VM list
# until the recorded VM disappears, with a 120-second deadline.
# Paths must be absolute or start with ~; shell quoting, blank lines and # comments
# are supported. Relative/duplicate paths, unknown/duplicate fields, invalid caps,
# an invalid paid_daily_usd, and an empty or unreadable file are refused. No shell expansion is performed
# except leading ~. Without this file, only ~/.config/boat/api-key is used with
# the original 2 live, 2 pending and 75 daily local start caps.
# Tries accounts in order, skipping full/exhausted/unavailable accounts; returns
# 75 when all accounts lack capacity/budget, 69 if an unavailable account remains.
# Reads the selected key file afresh ONLY into each Boat child's environment.
# Does not forward the invoking environment, account environments, credentials,
# local .git metadata, dependency caches, or conventional secret files.
# Callers must supply secret-free source, extra inputs, command and artifacts;
# the general path filter is not a secret scanner.
# --secret-file PATH is the one exception: one job may receive exactly one
# Doppler service token, and only as a file. The value is never put in the
# command line, the uploaded source, any log or output file, or the job record.
# The job sees only the path, in FM_SECRET_FILE=/dev/shm/fm-secret/token.
# The file must be a regular file (not a symlink), owned by the current user,
# mode exactly 0600, at most 4096 bytes, outside the worktree, holding one
# Doppler service token (dp.st.<token>) with at most one trailing newline.
# Before any machine is created, the local doppler CLI must confirm the token
# is a service token scoped exactly to core/boat_proofs. The token goes to doppler
# only in DOPPLER_TOKEN, against an empty HOME and DOPPLER_CONFIG_DIR.
# The tool cannot check that the token is read-only or its max age. The person
# who creates it is responsible for both: it must be a core/boat_proofs service
# token made with --access read, created right before use, living at most 24
# hours, and revoked right after the day's last run.
# On the machine the token is written to a tmpfs at /dev/shm/fm-secret/token
# (mode 0600, directory 0700) over boat push, and removed before the machine is
# deleted. /dev/shm must be a tmpfs or the machine is deleted and the run fails.
# The machine is always deleted afterwards: it is never kept, never returned to
# a lease, and never snapshotted or stopped for resume. --secret-file with
# --reuse-only, or any path that keeps, leases, reuses, stops or snapshots a
# machine, is refused.
# The token must come from core/boat_proofs, a top-level Doppler environment
# that holds only the names the approved proof jobs read, each with a line
# saying which job needs it, mostly as references to core/dev_max.
# It also holds two dev Connect values, the Connect internal secret and the
# preview-protection bypass. core stg holds the same two values, so a leak
# reaches what staging uses too, not only dev. If the token leaks, those two
# values are rotated in dev, dev_max and stg, and the token is revoked.
# Never in it: SUPABASE_ACCESS_TOKEN, VERCEL_TOKEN, DEPOT_TOKEN, any GitHub or
# Doppler token, any database address that connects as postgres (DEV_DB_URL),
# or anything from production.
# What the token can really do: the core-dev service key reads and writes
# everything on that test database, including real files still there. So a job
# touches only rows it created itself, downloads no support file, and prints
# no value. Jobs make and revoke only their own throwaway partner keys.
# The job should load only the named secrets it needs, and the child must not
# inherit DOPPLER_TOKEN:
#   DOPPLER_TOKEN="$(cat "$FM_SECRET_FILE")" doppler run --only-secrets NAME_A,NAME_B --no-fallback -- env -u DOPPLER_TOKEN <command>
# Only the exact Doppler token is scrubbed from output. The five values the job
# loads are not scrubbed, and neither is anything inside a compressed file such
# as a zip, a trace or a .gz, so a job must never print, log or archive those
# values. Encoded forms of the token, such as base64, are not scrubbed.
# A SIGKILL of this process can leave $TMPDIR/fmb-secret.*/token (mode 0600)
# and, during an artifact download, $TMPDIR/fmb-artifacts.* (mode 0700) on this
# machine, and can leave the remote machine until reap runs or the Boat TTL
# (timeout+900 seconds) expires. SIGINT, SIGTERM and SIGHUP delete it.
# result.json records secret_file=true and secret_scope=core/boat_proofs, never the
# value. The local path may appear. Without --secret-file nothing changes.
# Narrow source exceptions: .npmrc, .claude/settings.json,
# .claude/settings.local.json, .claude/settings.example.json,
# .claude/commands/reimage-dev.md, and exactly
# .github/tools/jev/vendor/.claude/agents/security-compliance.md and
# .github/tools/jev/vendor/.claude/agents/release-engineer.md. Each exception
# is scanned as UTF-8 before upload; credential-looking auth/token/password/
# secret keys, credential-like bearer strings, private-key headers, credential URLs, common key
# prefixes and binary content keep the file excluded with a content-free warning.
# The bearer check permits case-insensitive prose "bearer decisions" and
# "bearer shares" when the noun is followed by whitespace or end of text,
# optionally preceded by one period, comma, semicolon or colon.
# .npmrc must also contain no auth/token text. The scanned bytes are the bytes
# archived. All other path exclusions remain; ordinary tracked vendor/ trees
# were already eligible and remain subject to the same secret-path filter.
# Source is HEAD's tracked file set plus staged additions, with current working-tree
# edits/deletions applied, plus individually named --input files (including ignored files if safe).
# No local history travels by default. Instead, after verified extraction and
# before the command, a 60-second remote step gives the source a disposable
# synthetic repository of exactly the extracted archive: an empty-tree commit
# as refs/remotes/origin/main, and one child commit holding every extracted file
# on branch fm-boat-test, with fixed Boat-test identity and dates, no remotes and
# a clean index. Every file therefore reads as changed against that base, which
# is no contract baseline. When git is absent from the remote image, the
# command runs without a repository. Other repository setup failures remain
# pre-execution setup errors (exit 74), never unavailable.
# --history-depth N (1..1000) opts into real ancestry at Git fetch depth N from
# each of HEAD and refs/remotes/origin/main, counting each tip as depth one.
# Both tips must exist locally.
# Only those two tips, their bounded commits/trees/blobs, shallow boundaries,
# and fresh Git metadata travel. A fresh fm-boat-ref-<SHA> branch retains main
# through ordinary cloning. No unrelated refs, stash, reflogs, hooks, host Git
# config or remotes travel.
# Current tracked edits/deletions still apply.
# A commit's bytes are its identity, so it cannot be withheld and its scan is
# the one that cannot afford a false positive: a commit, with its headers and
# message, refuses selected history when it is not UTF-8,
# contains binary content, a credential-key assignment using =, a screened
# bearer token, or an issued credential (private-key block or provider key).
# Command names such as secrets:scan and quoted example URLs remain prose.
# A blob is exempt from the content scan only when its exact bytes are already
# in the uploaded source archive, after every path, key-file and content rule
# above has decided what that archive carries. Every other blob, including
# HEAD's copy of a file the working tree edits, deletes, excludes or screens
# out, is screened with the full credential scanner and on a hit refuses history.
# An excluded or configured-key path, historical submodule, or screened blob
# refuses selected history locally before any provider call. No partial clone
# or promise of withheld objects is exported. Both fetched and exported object
# closure must pass Git fsck. Selected head and main must have a merge base;
# insufficient depth fails locally and requires more ancestry from the caller.
# upload/history-exclusions.json records refused object IDs, paths, commits and
# rule categories, never file contents. An empty objects list means no objects
# were excluded by screening; other input/ancestry errors can still refuse.
# Source preserves tracked relative symlinks whose targets resolve inside the
# screened archive, including implied directories and other admitted links.
# Symlink paths follow the source path filter, with .claude/skills additionally
# admitted as a link only. Target text must pass the UTF-8 credential scanner.
# Links to missing, unselected or filtered targets and cycles are skipped with
# one stderr notice per path. Resolution uses archive members, not host paths.
# History retains screened symlink target blobs in its Git pack.
# Submodules in uploaded source, absolute or escaping symlink targets, and
# symlink parent components are refused.
# Any selected-history screening refusal, missing origin/main, incomplete object
# closure, insufficient merge ancestry or other Git error fails locally before
# provider calls. Requested history never falls back to a synthetic snapshot.
# --history-input FILE instead selects pinned, complete, screened snapshots.
# Its JSON object has exactly these fields (schema is literal; SHAs are full
# lowercase object IDs for this checkout's object format):
#   {"schema":"fm-boat-history.v1","source":"/absolute/complete/repository",
#    "head":"HEAD_SHA","head_ref":"refs/heads/feature",
#    "refs":{"refs/remotes/origin/main":{"ref":"refs/heads/main","oid":"BASE_SHA"}},
#    "depth":2,"objects":[{"commit":"OLD_SHA","path":"file.txt","oid":"BLOB_SHA"}],
#    "templates":[".env.example"]}
# source is a canonical absolute local repository or HTTPS Git URL without
# userinfo, query, fragment or whitespace. Host Git may use its existing auth;
# no credential, URL, manifest or host Git config enters the remote repository.
# The manifest itself is never implicitly selected as a source file. Keep it
# outside the worktree when it is not intended as source.
# head must match this worktree's HEAD. head_ref and each refs entry name a
# source branch; received identities must match the pins, even if an older
# pinned commit remains available. refs must include refs/remotes/origin/main;
# up to 16 origin tracking refs are supported. depth retains the 1..1000 bound.
# Up to 64 exact commit/path/blob pins select historical snapshots at depth one,
# independent of their distance from HEAD. Fresh fm-boat-input-<SHA> branches
# retain these snapshots through a preflight's ordinary shallow clone.
# fm-boat-ref-<SHA> branches likewise retain the pinned base/ref tips, since a
# clone does not copy its source's remote-tracking refs. Whole
# selected trees travel because ordinary Git clones require their full closure;
# unrelated refs and intervening ancestry do not travel.
# Every selected commit and non-source blob passes the existing content screen.
# An excluded, screened, unavailable or unsupported object in ANY selected tree
# refuses the input before allocation, with no synthetic or local fallback.
# Select only required safe snapshots. A true secret must stay local.
# The reviewed root .env.example and apps/planetgear/.env.example paths are
# admitted in source and history after screening. Root values must be empty.
# PlanetGear additionally permits only its exact reviewed public defaults and
# two exact reviewed prose comments, owned by fm-boat-run.py's template tables.
# templates explicitly admits up to 64 additional .env.example or .env.template
# paths under otherwise permitted directories, with blank lines, screened
# comments and shell-style KEY= assignments with empty values (also '' or "").
# Unknown populated values, binary content, issued keys, private-key blocks,
# credential text in other comments, real env names and configured key paths
# remain refused. No test-file or .env-prefix blanket exception exists.
# A synthetic run without selected history excludes a refused template, records
# it in upload/history-exclusions.json and continues; selected history refuses.
# Template bytes and Git identities are preserved, never rewritten or redacted.
# Host history reads disable Git lazy fetch. A promisor checkout needing objects
# must name an explicit complete source; fetching hydrates only new output
# scratch. Each Git call has a 120-second deadline, does not prompt, and disables
# hooks and automatic maintenance. A changed/unavailable source is an input
# error, never provider-unavailable evidence and never permission to execute locally.
# result.json history_input records the manifest SHA256, source identity, pinned
# head/refs/objects, depth and template paths; source_sha256 binds the archive.
# This provides Git inputs for secret-free queue-preflight --no-fetch commands;
# authenticated guards still need their existing local path. It does not certify
# product guard parity or excuse missing inputs. Use sufficient ancestry for the
# selected tips' merge base. A shallow boundary cannot prove older ancestry.
# Logs name the excluded count and one path, never blob or commit content.
# Run from the worktree root remotely at /home/user/fm-job/source on either
# provider, preserving existing absolute command paths. Install remote
# dependencies explicitly in COMMAND; native local node_modules never travel.
# Upstash prepares writable /home/user and fm-job with root or passwordless
# sudo -n install. Failure to prepare them is a setup error, never unavailable.
# --timeout defaults to 1800, range 1..2700; ephemeral TTL is timeout+900
# (<=3600). Owned Boat leases use the absolute 7200-second TTL above.
# --type defaults to default and passes Boat's machine type names unchanged.
# Only accounts permitting that type are considered; no permitting account is
# invalid input (exit 2), with no create or silent downgrade.
# fm-boat-test-wrapper.sh forwards FM_BOAT_TYPE as this flag when set.
# --swap-gib defaults to 0; an explicit 1..4 adds that much remote swap using
# passwordless sudo on the disposable VM. It never changes the local host.
# Remote GNU timeout and a host deadline bound execution; output is captured
# in OUTPUT/command.log and printed on completion. The Boat CLI's own stderr,
# such as a warning, is never parsed as a result: it is printed to stderr and
# saved in OUTPUT/boat-cli.log. Any non-JSON line on the CLI's stdout leaves the
# outcome unknown (exit 74). Artifacts are copied under
# OUTPUT/artifacts even after command failure. Missing/unsafe artifacts fail.
# Boat copies the prepared source.tar.gz with native single-file scp, without
# Git directory selection or another tar stream. Exact size and SHA256 verification
# precedes extraction and execution. Transfer allows 90 seconds plus the archive
# size at 128 KiB/s, with a 300-second minimum and a 600-second maximum
# within the existing VM TTL margin.
# This deadline is independent of --timeout, which bounds the remote command.
# An scp timeout on a current owned Boat lease can proceed only when the same
# bounded verification confirms the complete archive before extraction.
# Fresh lease failures never allocate another sandbox; unknown user-command
# outcomes never retry. Recovery does not extend the transfer deadline or TTL.
# OUTPUT must be a new directory outside the source tree. result.json records
# kind, remote_exit, source_head, source_sha256, vm_id and cleanup state, plus
# history=synthetic|screened. Synthetic mode applies only without selected history.
# upload_bytes and push_timeout_seconds record the transfer budget.
# upload_recovered=true records successful archive verification after scp timeout.
# When the run ends, OUTPUT/upload/ is deleted except history-exclusions.json
# if the snapshot was HEAD with no tracked, staged, untracked --input,
# assume-unchanged or skip-worktree edits and HEAD is reachable from a
# remote-tracking ref. That ref is the local view and can be stale after a
# force-push or branch deletion; the commit stays in the local repository.
# Otherwise, or if that cannot be determined, upload/ is kept for seven days.
# A run that exits deletes only after result.json is written, and keeps
# upload/ if that write fails; a killed run's upload is deleted by the next
# sweep under the same rules. result.json records upload_kept and
# upload_reason (clean-pushed, uncommitted-edits, unpushed-commit or
# snapshot-unknown); source_sha256 and upload_bytes stay. A live run holds a
# lock on upload/.fm-boat-claim and indexes it in
# FM_HOME/state/boat-offload/uploads/; reap and each new run sweep an ended
# or killed run's upload only when its claim is unlocked and carries the
# indexed id, never via symlink. After seven days a kept upload is salvaged,
# never deleted whole: the claim names the commit, archive sha256 and shared
# Git directory, which outlives a removed worktree. Archive files that differ
# from source_head (edits, hidden edits, staged additions, --input files;
# a symlink is saved as a file holding its target, mode 120000) go to
# FM_HOME/state/boat-offload/salvaged/<id>/files/. Only the default branch
# (origin/HEAD's target, else origin/main or origin/master) counts as pushed:
# source_head and archived history tips it lacks go to commits.bundle
# (refs/fm-boat/source-head; restore with git fetch BUNDLE
# 'refs/fm-boat/*:refs/fm-boat/*' in a clone of the remote). MANIFEST.json
# lists each saved path with its mode, sha256 and reason, deleted (tracked
# files the archive lacks and would have carried), not_uploaded (tracked
# paths left out by design: credential names, skipped symlinks, key files,
# sparse-absent files; never apply these as deletions) and the bundle's refs
# and base. Saved files are re-hashed and the bundle verified and
# test-unbundled before the archive is deleted; upload/salvaged.json and the
# uploads/ index then name the salvage directory. Salvage files are created
# under umask 077 (files 600, directories 700) and hold only what the archive
# held: the archive leaves out credential and cache names and allowlisted
# files with credential-looking content, and names tracked ones it left out in
# not_uploaded. Screening goes by name, so a token inside an ordinary file, or
# an ignored file named with --input, is saved like any other change. A
# salvage older than 14 days is deleted, with its uploads/ index and any
# leftover archive, only when a newer salvage of the same worktree exists or
# the remote default branch as last fetched (the same branch that counts as
# pushed above) contains source_head and every bundled commit and its tree
# holds each saved file at the same mode and content and none of the deleted
# paths. Other remote-tracking refs never count, since they can outlive their
# branch, so a squash-merged PR's salvage waits for a newer salvage of its
# worktree. Any Git error counts as not covered, and a negative check is not
# repeated until that branch moves. Expiry runs at most hourly, under
# FM_HOME/state/boat-offload/salvage-expiry.lock, renaming a salvage to
# .ID.expiring before removing it. Every other old salvage stays and is
# listed with worktree and size in FM_HOME/state/boat-offload/salvage-old.json
# and, at most once a week, on stderr. An
# unreadable, unclassified or pre-salvage claim, snapshot-unknown, a missing
# commit, an archive that no longer matches its sha256, an unexpected archive
# member, a write or Git failure or less than 1 GiB free beyond the files,
# spool or twice the bundle keeps upload/ as it is; each sweep lists those in
# FM_HOME/state/boat-offload/salvage-held.json and on stderr and retries. A
# hold after the archive was read is retried no sooner than six hours later
# (retry_after in the index and report); an index another sweeper has
# locked keeps its previous report entry.
# The archive itself, OUTPUT/upload/source.tar.gz (about 100 MB for a large
# repository), does not wait for run end or the sweep. As soon as the machine
# confirms the upload's size and sha256, the run deletes its own archive by
# that exact path: a clean-pushed one outright, a kept one only after the
# salvage above has been made at once (usually a few KB, a few seconds), which
# marks its index salvaged so sweeps skip it. A run that fails or is stopped
# before that point does the same as it ends. A reuse-fallback replacement
# uploads the archive again before it is deleted. When the salvage cannot be
# made (for example snapshot-unknown, which the sweep also holds), the
# archive stays, with one stderr line saying why. A finished archive the run
# never classified stays the same way; a partial one is deleted. A failed
# delete prints one stderr line and is retried once, silently, at run end,
# after result.json is written and with signals ignored; the run's exit code
# and kind never depend on it. On an interrupt before the upload, that run-end
# step may build the salvage (seconds; Git calls are bounded at 120 s each)
# and a second interrupt does not cut it short. result.json records upload_archive: deleted, salvaged, kept,
# delete-failed or gone. Every other file in OUTPUT stays as before.
# Unavailable request errors name timeout, OS error or bad response and the exception class,
# without exception messages or output that could contain credentials.
# A remote exit code is returned unchanged; 124 is the remote command timeout.
# Adapter failures: 2 invalid input, 69 remote unavailable before execution,
# 73 upload gate unavailable or upload slot wait exhausted,
# 75 capacity/start budget exhausted, 74 transfer/transport/result failure,
# 70 cleanup unconfirmed, 128+signal interruption. A doppler scope-check failure
# exits 70 with kind=invalid and is not a reason to fall back to a local run.
# Local fallback is safe ONLY when result.json kind is unavailable; remote
# commands can also exit 69/75.
# FM_BOAT_DELTA=1 opts ordinary fresh core runs into heavy-run snapshot
# transfers. FM_BOAT_DELTA=other limits this to priority other. When unset,
# the runner reads one line from FM_HOME/config/boat-delta (1 or other).
# Remove that file to disable the home default. An explicit variable always
# wins, including empty or 0 for off. Missing, unreadable or invalid settings
# leave delta off. result.json records delta_setting (1, other or 0) and
# delta_setting_source (environment, file or default). The selected Boat
# account must still list the same ready snapshot under 48 hours old at
# creation. A delta is a compressed copy of the screened tar with matching
# Git blobs omitted. The adapter checks the restored tar SHA-256 and every
# extracted entry before removing the base and dependency caches. On a miss
# it reports why and uses the full upload under the same gate. On a delta timeout,
# cleanup failure or insufficient time, confirm deletion and retry once
# on a fresh machine.
# delta_failure_kind identifies the failed stage and delta_restart_reason
# explains any replacement. upload_bytes and source_sha256 describe
# the full local archive as before. result.json records upload_mode (full or
# delta), upload_gave_way, delta_bytes when selected and upload_fallback_reason
# on fallback. delta_inline_name_count counts members sent verbatim because
# heavy-run excludes their names from the base. Content refusals still use
# the untouched full archive.
# Upload slots: direct runs share heavy-run's gate (mp-ai tools/heavy-run/lib/gate.js).
# Ordinary runs reserve archive space, build outside the transfer line, then
# take a slot with the original priority and timestamp. They hash the screened
# tar stream again and rebuild on a changed tree or HEAD before admission.
# FM_BOAT_EARLY_SLOT=1, --secret-file and history options take the slot before
# building instead. Both paths wait before any sandbox exists, its
# TTL starts or Boat time is spent; that wait has no deadline of its own (the
# caller's timeout or a signal ends it) and prints "waiting for an upload slot
# before starting the sandbox", then "took an upload slot before starting the
# sandbox after waiting N s". The run keeps the slot through sandbox admission
# and straight on to the upload. If the time from the finished archive to the
# upload passes 60 seconds (task lease lock, admission, machine start), it
# gives the slot up ("gave up the upload slot and kept this run's place in
# line") and later rejoins under the same ticket name, so it sorts ahead of
# everyone who queued after it. The slot is released as soon as the upload
# ends, and before cleanup when the run fails; verification and the command
# hold none. The gate is
# HEAVY_RUN_UPLOAD_GATE_DIR, else ~/.local/state/heavy-run/upload-gate in the
# home of the account's passwd entry (inside Lima, the VM's own home, so the
# VM has its own gate and limit). HEAVY_RUN_UPLOAD_SLOTS sets the limit,
# default 3 here, also inside Lima (heavy-run's own default is 2, so set
# the same value for both). Any value other than 1..999, including 0,
# means 3 here, although 0 turns heavy-run's own gate off. Reap, reserve, cleanup-task,
# caller-origin and check-result never take a slot.
# At most 6 archives may be built or waiting to upload at once in one gate.
# A run checks this in the line, before it takes its first slot, counting the
# archives already built plus the earlier runs in the order below that are
# waiting to build. At 6 it prints "N archives waiting to upload; waiting
# before building", leaves the line so no upload waits behind it, and waits
# outside it with a "capped-TICKET" marker that keeps its place: no run later
# in the order builds before it, and it rejoins under the same ticket name.
# Nobody waits on this cap while holding a slot. Live fixes never wait for it.
# Each archive is an "archive-PID-RANDOM" marker in the gate folder, written
# before building and removed once the run is ready to transfer
# or its run ends.
# --upload-priority (or FM_BOAT_UPLOAD_PRIORITY) orders the line: live-fix,
# then push, then preflight, then other. Unset, a command naming
# boat-pre-push or affected-tests is push, queue-preflight is preflight, and
# anything else is other, matching heavy-run. Tickets use heavy-run's ranks:
# push 0, preflight 1, other 2. A live fix is rank 0 with its millisecond
# timestamp minus 10^12, so it sorts before every push and keeps arrival order.
# Every priority still waits for a free slot; none skips the limit.
# A held ticket reads "PID HELD_AT_MS START LABEL held", where HELD_AT_MS is
# when the slot was taken, START the process start time and LABEL the
# worktree basename. The holder touches it every 5 seconds and keeps
# HELD_AT_MS, so, as in heavy-run, a holder older than 20 minutes stops
# counting; a run that kept its slot from the archive build resets HELD_AT_MS
# once, when its upload starts. A ticket or marker whose PID is gone or now
# has another start time is deleted, so a SIGKILLed run frees its slot and
# its archive count.
# While a run holds a slot, FM_BOAT_UPLOAD_SLOT names its ticket. A nested run
# whose ancestor holds that live ticket uses the parent's slot instead of
# taking a second one. A waiting run prints its place in line and the holders'
# PID, label and priority to stderr at once and then every 30 seconds.
# Places 1-5 (and capped builds up to five back) poll every second, later
# places every 5 seconds, so with 6 or more slots a free one can wait up to
# 5 seconds. Start times are read with ps before the gate lock, not under it.
# A lock still taken after 45 seconds gets one more 45-second try that keeps
# the run's ticket fresh. A gate folder that cannot be created, read or
# written, a lock taken through both tries, or unreadable process start times
# stop the run before any upload
# with exit 73 and result.json kind=upload-gate-error. A slow sandbox start that gave up
# its slot or a failed delta can require another wait after admission.
# The deadline reserves transfer time, command timeout and 180 seconds of
# setup. At expiry a delta run gets the replacement described above.
# A full upload exits 73 with kind=upload-slot-timeout after deletion. check-result reports both as adapter-failure, so
# no caller falls back to local execution.
# result.json records upload_priority, upload_wait_seconds (every slot and
# archive wait in the run) and upload_wait_before_sandbox_seconds (the part of
# it spent before any sandbox was admitted).
# Never wrap this adapter in fm-build-lock.py: remote work consumes no local
# heavy slot. Only a deliberate local fallback goes through that wrapper.
# Budget guard: only explicitly permitted machine types, no snapshots. Pending reservations
# and local daily attempts are counted per account in this home; live VM count,
# included-cost eligibility and minute/hour/day starts use that account's key.
# Provider limits enforce account-wide races from other homes/clients.
# The home lock serializes admission/create; uncertain creates are never retried.
# While FM_HOME/state/boat-offload/STOP exists, fresh Boat admission refuses
# with "Boat stop marker present" (exit 75); owned idle lease reuse is unaffected.
# Start gate: the optional local FM_HOME/config/boat-start-gate holds one
# command line (blank lines and # comments aside) that starts with an absolute
# path. Without that file, run behaves as before: nothing below applies,
# FM_BOAT_URGENT is not read, and no start log is written. With it, every run,
# including one that will reuse an idle lease, asks that command first, before
# any slot, archive or admission. Only a --reuse-only run, which can never start
# a new machine, is not asked and writes no start log. The command gets this run's own arguments
# (run --worktree ... -- COMMAND), runs in the worktree in its own process
# group with no stdin and no GIT_* variables for at most
# FM_BOAT_START_GATE_TIMEOUT seconds (default 30), and also sees
# FM_BOAT_START_GATE_CALLER=fm-boat-run, FM_BOAT_UPLOAD_PRIORITY (the resolved
# priority) and FM_BOAT_STARTS. Its output is shown prefixed "start gate:".
# Exit 0 lets the run go on. Exit 3 refuses it: nothing starts and the run
# exits 2. A refused second start needs the reason the gate's message asks
# for; the heavy-run start gate asks for HEAVY_RUN_AGAIN='why' before the same
# command, and that variable reaches the gate unchanged. A refused run has
# already created --output, so run again with a new --output and the reason
# directly before fm-boat-run.sh. Any other exit, a
# timeout (which kills the gate's process group), a command that cannot run,
# or a setting that cannot be read is "not answering": the run waits, asking
# again every FM_BOAT_START_GATE_RETRY seconds (default 15) for up to
# FM_BOAT_START_GATE_WAIT seconds (default 600), printing how long is left,
# and then exits 2. A start named urgent with FM_BOAT_URGENT=live-fix or
# FM_BOAT_URGENT=security (other values exit 2), or with upload priority
# live-fix, does not wait for a gate that is not answering: it goes on, and
# one JSON line (at, worktree, output, urgent, problem) is appended to
# FM_HOME/state/boat-offload/start-gate-skipped.jsonl. An urgent start is
# still refused by exit 3, and an unknown FM_BOAT_URGENT value is refused
# before the gate is asked. Exit 2 is also the usage-error code: result.json
# start_gate tells them apart. It is absent without the setting and for usage
# errors found before the gate is asked; otherwise it is asking (the run was
# stopped while asking or waiting), allowed, skipped, refused or
# not-answering. Every refusal records kind=refused, which check-result
# reports as adapter-failure, so no caller falls back to local. A malformed
# setting (a relative path, or more than one command line) counts as one that
# cannot be read, so normal runs wait and then refuse until it is fixed. Asking
# the gate and writing the "allowed" line below happen under one lock,
# FM_HOME/state/boat-offload/start-gate.lock, so two runs never ask at once.
# Time spent waiting for that lock counts toward the wait; an urgent run waits
# for it at most the gate timeout and then treats the gate as not answering.
# The gate must not leave children holding its output: its answer counts only
# once its output closes, and anything it printed is lost when it does not.
# While the setting exists, FM_BOAT_STARTS (FM_HOME/state/boat-offload/
# starts.jsonl) gets JSON lines that share one run_id per run: "allowed" as
# soon as the gate lets the run go on (at, worktree, output, type,
# upload_priority, urgent, command_sha256), so a second start that asks while
# the first still waits for a slot already sees it; "started" (provider,
# vm_id) for each fresh VM admitted, including an Upstash fallback and a
# reuse-fallback replacement; and at the end "no-start" when no VM was
# created (a reused lease or a failure before create), or "create-uncertain"
# when a create began without a confirmed VM. The gate never replaces the paid
# daily cap, the STOP marker or admission caps.
# State owner: FM_HOME/state/boat-offload/{jobs/<uuid>|task-<hash>.json,daily*.json,*.lock,uploads/*.json,
# salvaged/<id>/,salvage-held.json}.
# The default key retains daily.json; other counters use a hash of the key path.
# Each job stores its account key-file path and cleanup confirmation mode,
# never its key value. Cleanup/reap
# uses that path even after config changes; legacy records use the default key.
# Keep key files available and do not repoint them until their jobs are deleted.
# Each job is recorded BEFORE create under a unique VM name. IDs and deletion
# operation IDs are persisted as learned. SIGINT/SIGTERM/SIGHUP run cleanup;
# SIGKILL/host loss leave records for reap, and TTL bounds running VM lifetime.
# TTL stops a VM; deletion still needs reap after host loss. Reap touches only
# recorded VMs, skips jobs whose process holds the job lock, and retains failed
# or ambiguous cleanup records. A lost create response is recovered by name
# from a complete --all listing; pagination/incomplete listing fails closed.
# Configured key files are also excluded from source and refused as extra inputs.
# Re-run reap after transient failures; never infer deletion from a stopped VM.
# CLI requests use a mode-700 /tmp/fmb.* HOME, removed in finally, so Boat's
# derived SSH socket path fits the Unix socket limit even in long home paths.
# No login,
# org selection, payment, account configuration or app credentials are changed.
set -euo pipefail
python=python3
if [[ ${FM_HOME:-} == /* && -x "$FM_HOME/state/boat-offload/upstash-sdk-0.4.0/bin/python3" ]]; then
  python="$FM_HOME/state/boat-offload/upstash-sdk-0.4.0/bin/python3"
fi
exec "$python" "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-boat-run.py" "$@"
