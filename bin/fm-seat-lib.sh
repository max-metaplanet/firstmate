# shellcheck shell=bash
# Shared Claude, Codex and Grok seat resolution, used by the seat command, spawn
# and dispatch resolver.
# Usage: . bin/fm-seat-lib.sh   (after FM_ROOT, FM_HOME, and CONFIG are set, and
#        after bin/fm-timeout-lib.sh, which bounds every quota read, and
#        bin/fm-quota-axi-lib.sh, which owns the quota row join)
#
# A "seat" is one vendor account, reached through the config directory that
# vendor's CLI reads. For Claude that is the profile directory named by
# CLAUDE_CONFIG_DIR: Claude Code derives that profile's Keychain service name
# from the directory path itself, so two seats never share a credential store
# and a worker pointed at a seat that was never logged in fails with "Not
# logged in" rather than silently spending the default account. For Codex and
# Grok it is the vendor home named by CODEX_HOME or GROK_HOME, which holds that
# account's own auth.json; the provider section below owns the difference.
# docs/claude-seats.md owns the operator procedure and the login steps; this
# library owns only the resolution rules the spawn path and the seat command
# must agree on.
#
# The contract that makes a switch safe is that it changes only what the NEXT
# claude worker gets. A live worker keeps the profile it launched with, because
# that profile is recorded in its own task record at spawn time and every later
# launch for that task reads the RECORD unless relaunch explicitly names
# --seat. Separate profiles can hold separate history, so changing the recorded
# seat is a deliberate relaunch input rather than an automatic side effect.
#
# Twelve settings, all optional, all gitignored, and all inherited by LOCAL
# secondmate homes but never by a remote route
# (FM_MACHINE_LOCAL_INHERITABLE_CONFIG in bin/fm-config-inherit-lib.sh):
#   config/claude-seat            active seat NAME for new claude workers
#   config/claude-seats-root      where seat profile directories live
#   config/claude-seat-threshold  percent LEFT on the ACTIVE seat that trips an
#                                 automatic switch
#   config/claude-seat-destination-min
#                                 percent LEFT a seat must exceed to be a switch
#                                 DESTINATION
#   config/claude-seat-extra-usage
#                                 what to do when no seat has headroom: `stop`
#                                 or `allow <usd>`
#   config/claude-seat-auto-exclude
#                                 seat names, one per line, held out of
#                                 AUTOMATIC rotation while `switch <name>` still
#                                 reaches them
#   config/claude-seat-floor      percent LEFT at or below which a seat is
#                                 RESTED out of automatic rotation
#   config/claude-seat-floor-readd
#                                 percent LEFT both windows must regain
#   config/claude-seat-floor-dwell
#                                 seconds a seat must rest before it may wake
#   config/claude-seat-session-share
#                                 assumed percent of a WEEK one session costs
#   config/claude-seat-resting    which seats the floor is resting, written only
#                                 by the watch
#   config/claude-seat-no-session-window
#                                 seat names, one per line, whose PLAN has no
#                                 five-hour window at all
# Every percentage counts percent LEFT, the same direction the quota viewer
# reports, so no setting has to be inverted against another, except
# claude-seat-session-share, which is a share of a week and says so where it is
# defined. All of them are off when absent; see the automatic-mode and
# quota-floor sections at the foot of this file.
# A local home declines them all for itself with config/claude-seat-local, so it
# can spend a separate account; bin/fm-config-inherit-lib.sh owns that decline.
# docs/configuration.md "Claude seats" owns their schema.

# FM_SEAT_PROVIDER selects claude (the default), codex or grok for a scoped
# call. Every provider uses config/<provider>-seat* and ~/.<provider>-seats.
# Codex and Grok homes may be registered as directory symlinks; authentication
# is never copied, and aliases of one auth.json are one credential identity.
#
# A Grok seat is one Grok Build account, reached through the config home named
# by GROK_HOME and defaulting to ~/.grok. quota-axi reads Grok per config home
# and reports one account per home, so the home IS the account selector: a read
# that does not name it reports the ambient seat whichever seat was asked about.
# That is why every Grok quota read here goes through fm_seat_env_name.
fm_seat_provider() {
  case "${FM_SEAT_PROVIDER:-claude}" in
    claude|codex|grok) printf '%s\n' "${FM_SEAT_PROVIDER:-claude}" ;;
    *) printf 'error: unsupported seat provider: %s\n' "$FM_SEAT_PROVIDER" >&2; return 1 ;;
  esac
}

fm_seat_env_name() {
  case "$(fm_seat_provider)" in
    claude) printf 'CLAUDE_CONFIG_DIR\n' ;;
    codex) printf 'CODEX_HOME\n' ;;
    grok) printf 'GROK_HOME\n' ;;
    *) return 1 ;;
  esac
}

# fm_seat_provider_label [provider]
# The vendor's name as every firstmate surface prints it. One owner, so a
# refusal, a rotation line and a board heading can never spell a vendor three
# ways; an unknown provider prints as it came rather than being mislabelled.
fm_seat_provider_label() {
  case "${1:-${FM_SEAT_PROVIDER:-claude}}" in
    claude) printf 'Claude\n' ;;
    codex) printf 'Codex\n' ;;
    grok) printf 'Grok\n' ;;
    *) printf '%s\n' "${1:-${FM_SEAT_PROVIDER:-claude}}" ;;
  esac
}

# fm_seat_vendor_harness <harness>
# True when a worker on this harness launches on a managed seat, so the spawn
# path resolves, validates, records and prefixes its account. The one owner of
# that question: the seat resolution, the depletion gate, the launch-routing
# gate and the launch prefix must agree about it, and a harness this does not
# name reaches no seat code at all.
fm_seat_vendor_harness() {
  case "${1-}" in
    claude|codex|grok) return 0 ;;
    *) return 1 ;;
  esac
}

# fm_seat_home_provider
# True for a provider whose seat IS a vendor config home holding auth.json,
# rather than Claude's path-keyed credential store. Codex and Grok both select
# an account by home, so the guards that insist a named seat resolves to an
# existing home with auth.json apply to both and to nothing else.
fm_seat_home_provider() {
  case "${1:-${FM_SEAT_PROVIDER:-claude}}" in
    codex|grok) return 0 ;;
    *) return 1 ;;
  esac
}

# fm_seat_grok_home [profile-dir]
# The Grok config home a read or launch must name: the seat's own directory, or
# the ambient home when no seat is selected. It is always a concrete path, so
# the quota cache key and the bounded transport name the same home and an empty
# GROK_HOME can never reach the vendor as "set but empty". Directory aliases are
# left as they are, exactly as a Codex directory alias is: every write traverses
# the same parent, and resolving them would report a seat under a name it is not
# registered as.
fm_seat_grok_home() {
  printf '%s\n' "${1:-${GROK_HOME:-${HOME:-}/.grok}}"
}

# fm_seat_codex_home <profile-dir>
# A file-level auth.json alias must launch and log in through its authoritative
# owner's home, so a vendor writer cannot replace the alias with a second login.
# This also selects that home's session/config state. Directory aliases remain
# safe because every write already traverses the same parent directory.
# Empty preserves the ambient home unless its auth.json is itself an alias.
fm_seat_codex_home() {
  python3 - "${1-}" "${CODEX_HOME:-${HOME:-}/.codex}" <<'PYCODEXHOME'
import os, sys
profile, ambient = sys.argv[1:]
auth = os.path.join(profile or ambient, "auth.json")
if not os.path.islink(auth):
    print(profile)
    raise SystemExit(0)
try:
    target = os.path.realpath(auth)
    if os.path.basename(target) != "auth.json" or not os.path.isfile(target):
        raise ValueError("auth alias must target an existing auth.json")
    owner = os.path.dirname(target)
    if not os.path.isdir(owner):
        raise ValueError("authentication owner home is missing")
    print(owner)
except (OSError, ValueError) as error:
    print("error: cannot resolve Codex authentication owner: " + str(error), file=sys.stderr)
    raise SystemExit(1)
PYCODEXHOME
}

# fm_seat_codex_api_key <profile-dir>
# True when this Codex home's auth.json says auth_mode is apikey. That home is
# already authenticated with an API key, so renewal, quota, and rotation must
# not treat a missing OAuth token as an invalid login. Any other mode, a missing
# file, or an unreadable file is not this case.
fm_seat_codex_api_key() {
  local dir=${1-}
  [ "${FM_SEAT_PROVIDER:-claude}" = codex ] || return 1
  [ -n "$dir" ] && [ -f "$dir/auth.json" ] || return 1
  jq -e '.auth_mode == "apikey"' "$dir/auth.json" >/dev/null 2>&1
}

# fm_seat_credential_identity <profile-dir>
# Compare credential stores without opening credentials. Codex follows both
# directory and auth.json symlinks, so an alias cannot masquerade as fresh quota.
# Claude keeps its path identity because that determines its Keychain service.
fm_seat_credential_identity() {
  python3 "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-seat-lock.py" identity \
    --provider "${FM_SEAT_PROVIDER:-claude}" --profile "${1-}"
}

fm_seat_login_command() {
  local dir=${1-} provider
  provider=$(fm_seat_provider) || return 1
  if [ "$provider" = codex ]; then
    [ -n "$dir" ] || dir="${HOME:-}/.codex"
    dir=$(fm_seat_codex_home "$dir") || return 1
    printf 'CODEX_HOME=%q codex login\n' "$dir"
  elif [ "$provider" = grok ]; then
    printf 'GROK_HOME=%q grok login\n' "$(fm_seat_grok_home "$dir")"
  elif [ -n "$dir" ]; then
    printf 'env -u CLAUDE_SECURESTORAGE_CONFIG_DIR CLAUDE_CONFIG_DIR=%q claude\n' "$dir"
  else
    printf 'env -u CLAUDE_SECURESTORAGE_CONFIG_DIR -u CLAUDE_CONFIG_DIR claude\n'
  fi
}

# The reserved seat name for "the default login", which is the ambient profile
# Claude Code uses with no CLAUDE_CONFIG_DIR set. It is never a directory under
# the seats root, and switching to it clears config/claude-seat.
FM_SEAT_DEFAULT_NAME=default

# The fm_seat_logged_in verdict for a seat whose session is intact but whose
# access token has lapsed and can still be renewed. It is a fourth exit status
# rather than a widened 0 so that every caller has to say what it does with a
# seat that is usable for a launch but has no readable quota.
FM_SEAT_LOGIN_EXPIRED_RENEWABLE=3

# fm_seat_root
# Absolute directory holding one subdirectory per named seat. Seats live outside
# the firstmate home on purpose: the account owner logs into a seat once and
# every home on the machine, primary and secondmate alike, reaches the same
# profile. A home that wants its own set overrides the root.
fm_seat_root() {
  local root=
  if [ -f "$CONFIG/${FM_SEAT_PROVIDER:-claude}-seats-root" ]; then
    root=$(sed -n '1p' "$CONFIG/${FM_SEAT_PROVIDER:-claude}-seats-root" 2>/dev/null | tr -d '[:space:]')
  fi
  [ -n "$root" ] || root="${HOME:-}/.${FM_SEAT_PROVIDER:-claude}-seats"
  printf '%s\n' "$root"
}

# fm_seat_name_valid <name>
# Seat names become a single path component under the seats root, so they are
# restricted to a conservative set rather than sanitized after the fact.
fm_seat_name_valid() {
  local name=${1-}
  local LC_ALL=C
  [ -n "$name" ] || return 1
  [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || return 1
  case "$name" in
    . | .. | *..*) return 1 ;;
  esac
  return 0
}

# fm_seat_dir <name>
# Absolute profile directory for a seat name. The default seat has no directory
# of its own, so it prints nothing and returns 1: callers treat that as "no
# CLAUDE_CONFIG_DIR", which is exactly the ambient default.
fm_seat_dir() {
  local name=${1-} root
  [ "$name" != "$FM_SEAT_DEFAULT_NAME" ] || return 1
  fm_seat_name_valid "$name" || return 1
  root=$(fm_seat_root)
  case "$root" in
    /*) ;;
    *) return 1 ;;
  esac
  printf '%s/%s\n' "$root" "$name"
}

# fm_seat_require_profile_dir <name> <profile-dir>
# Launch validation shared by named-seat resolution and recorded-seat relaunch.
# Empty is the ambient default; constructing a path for `seat add` stays separate.
fm_seat_require_profile_dir() {
  local name=$1 dir=$2
  [ -z "$dir" ] || [ -d "$dir" ] || {
    echo "error: seat '$name' has no profile directory at $dir" >&2
    return 1
  }
}

# fm_seat_active [config-dir]
# The configured active seat NAME, or the default seat name when unset. An
# unreadable or malformed value is reported as the default rather than guessed
# at, because the default is the one seat that always exists.
#
# The optional argument reads ANOTHER home's setting through this same
# resolution, which is how the primary reports the seat a local secondmate home
# that declined inherited seats is actually on. It defaults to this home's own
# config dir, so every existing caller is unchanged.
fm_seat_active() {
  local config_dir=${1:-$CONFIG} name=
  if [ -f "$config_dir/${FM_SEAT_PROVIDER:-claude}-seat" ]; then
    name=$(sed -n '1p' "$config_dir/${FM_SEAT_PROVIDER:-claude}-seat" 2>/dev/null | tr -d '[:space:]')
  fi
  if [ -z "$name" ] || ! fm_seat_name_valid "$name"; then
    printf '%s\n' "$FM_SEAT_DEFAULT_NAME"
    return 0
  fi
  printf '%s\n' "$name"
}

# fm_seat_config_dir <name>
# The CLAUDE_CONFIG_DIR a claude worker launched on seat <name> gets, or empty
# for the ambient default. Resolution order, most specific first:
#   1. the named seat's profile directory, when <name> is not the default seat
#   2. firstmate's OWN ambient CLAUDE_CONFIG_DIR, which predates seats and is
#      how a home running under a non-default profile already hands that same
#      store to its workers. A lead moved by bin/fm-lead-restart.sh runs on
#      its destination seat, so that restart carries the ambient it started
#      from in FM_AMBIENT_CLAUDE_CONFIG_DIR, which wins when set
#   3. empty - the single-store default, which adds no launch prefix at all
# Named profile directories must exist; a missing one never falls back to the
# ambient profile. The login probe and threshold read use this resolution too.
fm_seat_config_dir() {
  local name=${1-} dir
  if fm_seat_home_provider && [ "$name" != "$FM_SEAT_DEFAULT_NAME" ]; then
    fm_seat_name_valid "$name" ||
      { echo "error: invalid $(fm_seat_provider_label) seat name: $name" >&2; return 1; }
  fi
  if [ "$name" != "$FM_SEAT_DEFAULT_NAME" ]; then
    if dir=$(fm_seat_dir "$name"); then
      fm_seat_require_profile_dir "$name" "$dir" || return 1
      if [ "${FM_SEAT_PROVIDER:-claude}" = codex ]; then
        fm_seat_codex_home "$dir"
      else
        printf '%s\n' "$dir"
      fi
      return $?
    fi
    ! fm_seat_home_provider || return 1
  fi
  case "$(fm_seat_provider)" in
    codex) fm_seat_codex_home "${CODEX_HOME:-}" ;;
    grok) fm_seat_grok_home ;;
    *) printf '%s\n' "${FM_AMBIENT_CLAUDE_CONFIG_DIR-${CLAUDE_CONFIG_DIR:-}}" ;;
  esac
}

# fm_seat_relaunch_destination <name> -> profile directory (ambient for default)
# Validate an explicit relaunch destination before the running worker stops.
# Like switch without --force, a renewable login is usable, a proven signed-out
# seat refuses, and an unreadable login refuses rather than guessing.
fm_seat_relaunch_destination() {
  local name=$1 dir rc
  if [ "$name" != "$FM_SEAT_DEFAULT_NAME" ]; then
    fm_seat_name_valid "$name" || { echo "error: invalid seat name: $name" >&2; return 1; }
    dir=$(fm_seat_dir "$name") || return 1
    fm_seat_require_profile_dir "$name" "$dir" || return 1
  fi
  dir=$(fm_seat_config_dir "$name") || return 1
  if fm_seat_logged_in "$dir"; then
    rc=0
  else
    rc=$?
  fi
  case "$rc" in
    0|"$FM_SEAT_LOGIN_EXPIRED_RENEWABLE") ;;
    1) echo "error: seat '$name' is not logged in; sign in before relaunching" >&2; return 1 ;;
    *) echo "error: could not confirm seat '$name' is logged in; relaunch refused" >&2; return 1 ;;
  esac
  if fm_seat_resting "$name"; then
    echo "warning: seat '$name' is resting below the quota floor; relaunching there explicitly" >&2
  fi
  printf '%s\n' "$dir"
}

# fm_seat_name_of_profile <profile-dir>
# The inverse of fm_seat_config_dir: the seat NAME a profile directory belongs
# to. The empty profile is the ambient default seat, which is a real answer; a
# profile outside the seats root has no seat name and is reported by its own
# path, so a home running on an unmanaged profile still reads honestly rather
# than being labelled with a seat it is not on.
fm_seat_name_of_profile() {
  local profile=${1-} name
  [ -n "$profile" ] || { printf '%s\n' "$FM_SEAT_DEFAULT_NAME"; return 0; }
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    [ "$(fm_seat_config_dir "$name")" = "$profile" ] || continue
    printf '%s\n' "$name"
    return 0
  done < <(fm_seat_list)
  printf '%s\n' "$profile"
}

# config/<provider>-seat-spare-leader is opt-in: exactly "on" enables it.
# Absent, off, or an unreadable value leaves selection unchanged.
fm_seat_spare_leader_enabled() {
  [ "$(cat "$CONFIG/${FM_SEAT_PROVIDER:-claude}-seat-spare-leader" 2>/dev/null)" = on ]
}

# Resolve the live primary's recorded profile, never the caller's environment.
# Local secondmates follow their durable parent binding; remote homes and homes
# declining seat inheritance use their own record. No record means no preference.
# Callers need fm-session-lock-lib.sh; this reads only its pid-bound runtime data.
fm_seat_spared_leader() (
  fm_seat_spare_leader_enabled || return 1
  local state=${STATE:-${FM_HOME:-}/state} home provider profile name identity candidate depth=0
  home=${state%/state}
  # shellcheck source=bin/fm-secondmate-parent-lib.sh
  . "${BASH_SOURCE[0]%/*}/fm-secondmate-parent-lib.sh"
  while [ -e "$home/.fm-secondmate-home" ] &&
    [ ! -e "$home/config/${FM_SEAT_PROVIDER:-claude}-seat-local" ] &&
    [ ! -L "$home/config/${FM_SEAT_PROVIDER:-claude}-seat-local" ]; do
    fm_secondmate_parent_record_parse "$home/.fm-secondmate-parent" || return 1
    [ "$FM_SECONDMATE_PARENT_ROUTE" = local ] || break
    home=$FM_SECONDMATE_PARENT_HOME
    state=$home/state
    depth=$((depth + 1))
    [ "$depth" -lt 16 ] || return 1
  done
  provider=$(fm_session_lock_runtime_field "$state" harness) || provider=claude
  [ "$provider" = "${FM_SEAT_PROVIDER:-claude}" ] || return 1
  profile=$(fm_session_lock_runtime_field "$state" profile) || return 1
  if [ "$provider" = codex ]; then
    identity=$(fm_seat_credential_identity "$profile") || return 1
    while IFS= read -r name; do
      candidate=$(fm_seat_config_dir "$name") || continue
      [ "$(fm_seat_credential_identity "$candidate")" = "$identity" ] || continue
      printf '%s\n' "$name"
      return 0
    done < <(fm_seat_list)
  fi
  name=$(fm_seat_name_of_profile "$profile")
  fm_seat_name_valid "$name" || return 1
  printf '%s\n' "$name"
)

# Compare resolved profiles too: Codex aliases and a default worker profile may
# name the leader's credential store without using its first listed seat name.
fm_seat_matches_spared() {
  local name=$1 spared=$2 profile leader identity
  [ -n "$spared" ] || return 1
  [ "$name" != "$spared" ] || return 0
  profile=$(fm_seat_config_dir "$name") || return 1
  leader=$(fm_seat_config_dir "$spared") || return 1
  identity=$(fm_seat_credential_identity "$profile") || return 1
  [ "$identity" = "$(fm_seat_credential_identity "$leader")" ]
}

# Shared display owner for status and the seat board.
fm_seat_spare_leader_status() {
  local name
  if ! fm_seat_spare_leader_enabled; then
    printf 'spare leader: off\n'
  elif name=$(fm_seat_spared_leader); then
    printf 'spare leader: on - sparing %s (%s); last eligible choice\n' "$name" "${FM_SEAT_PROVIDER:-claude}"
  else
    printf 'spare leader: on - leader seat undetermined for %s; preference inactive\n' "${FM_SEAT_PROVIDER:-claude}"
  fi
}

# fm_seat_spawn_config_dir
# The CLAUDE_CONFIG_DIR a NEW claude worker should launch with: the active
# seat's, resolved by fm_seat_config_dir. A fresh spawn or resolver uses this;
# a relaunch reads the task's recorded value.
fm_seat_spawn_config_dir() {
  local name profile raw provider label
  provider=$(fm_seat_provider) || return 1
  label=$(fm_seat_provider_label "$provider")
  name=$(fm_seat_active)
  if fm_seat_home_provider "$provider" && [ -f "$CONFIG/$provider-seat" ]; then
    raw=$(sed -n '1p' "$CONFIG/$provider-seat")
    raw=${raw#"${raw%%[![:space:]]*}"}
    raw=${raw%"${raw##*[![:space:]]}"}
    if [ -z "$raw" ] || ! fm_seat_name_valid "$raw"; then
      echo "error: configured $label seat is malformed; no fallback is allowed" >&2; return 1
    fi
  fi
  profile=$(fm_seat_config_dir "$name") || return 1
  if fm_seat_home_provider "$provider" && [ "$name" != "$FM_SEAT_DEFAULT_NAME" ]; then
    [ -d "$profile" ] && [ -f "$profile/auth.json" ] || {
      echo "error: $label seat '$name' is missing its home or auth.json; no fallback is allowed" >&2; return 1;
    }
  fi
  printf '%s\n' "$profile"
}

# fm_seat_pipeline_selection
# Read the next managed pipeline launch's seat without probing quota. An
# explicit NM_CLAUDE_CONFIG_DIR wins only when it names an existing managed
# seat, so an arbitrary path cannot bypass its exclusion or resting record.
# The default seat resolves to the profile a worker spawned now would get: the
# lead's recorded ambient (bin/fm-lock.sh), never the caller's own environment,
# so a daemon, a status reader and the lead all agree. An unrecorded ambient
# (no live lead, or a record written before the field existed) reports
# profileRecorded false; the launch then uses its wrapper's installed default
# profile. This JSON is also the display owner.
# blockedReason is null when the selection passes the directory/exclusion/rest
# guards; the extra-usage gate is applied separately at launch, on this profile.
# Callers source bin/fm-session-lock-lib.sh for the runtime record.
fm_seat_pipeline_selection() {
  [ "${FM_SEAT_PROVIDER:-claude}" = claude ] || { echo "error: pipeline seats support Claude only" >&2; return 1; }
  local name profile override=false recorded=true reason='' raw
  name=$(fm_seat_active)
  if [ -f "$CONFIG/${FM_SEAT_PROVIDER:-claude}-seat" ]; then
    raw=$(sed -n '1p' "$CONFIG/${FM_SEAT_PROVIDER:-claude}-seat" | tr -d '[:space:]')
    [ -z "$raw" ] || fm_seat_name_valid "$raw" || reason='configured seat is malformed'
  fi
  if [ -n "${NM_CLAUDE_CONFIG_DIR:-}" ]; then
    override=true
    profile=$NM_CLAUDE_CONFIG_DIR
    name=$(fm_seat_name_of_profile "$profile")
    # The inverse returns the path itself for an unmanaged profile. Refuse
    # aliases too: a second spelling must not hide a managed seat's hold.
    if ! fm_seat_name_valid "$name" || [ "$name" = "$FM_SEAT_DEFAULT_NAME" ]; then
      reason='NM_CLAUDE_CONFIG_DIR must name a seat directory under the seats root'
    fi
  elif [ "$name" != "$FM_SEAT_DEFAULT_NAME" ]; then
    profile=$(fm_seat_config_dir "$name")
  elif ! profile=$(fm_session_lock_runtime_field "$STATE" ambient); then
    profile=''
    recorded=false
  fi
  if [ -z "$reason" ]; then
    if [ "$name" != "$FM_SEAT_DEFAULT_NAME" ] && [ ! -d "$profile" ]; then
      reason='seat profile directory is missing; no fallback is allowed'
    elif fm_seat_auto_excluded "$name"; then
      reason='seat is manually excluded'
    elif fm_seat_resting "$name"; then
      reason='seat is resting below the quota floor'
    fi
  fi
  jq -cn --arg seat "$name" --arg profile "$profile" --arg reason "$reason" \
    --argjson override "$override" --argjson recorded "$recorded" \
    '{seat: $seat, profile: $profile, override: $override, profileRecorded: $recorded,
      blockedReason: (if $reason == "" then null else $reason end)}'
}

# fm_seat_pipeline_live
# JSON array of still-running managed pipeline launches. A kernel start stamp
# accompanies each PID, so PID reuse never turns an old launch into a live one.
# Launch records contain no prompts, arguments, credentials, or account tokens.
# Reading status/board never edits these records; the launch helper owns them.
fm_seat_pipeline_live() {
  local record pid started actual
  {
    for record in "$STATE/claude-pipeline"/*.json; do
      [ -f "$record" ] || continue
      pid=$(jq -r '.pid // empty' "$record" 2>/dev/null) || continue
      case "$pid" in ''|*[!0-9]*) continue ;; esac
      started=$(jq -r '.started // empty' "$record" 2>/dev/null) || continue
      [ -n "$started" ] || continue
      actual=$(LC_ALL=C ps -p "$pid" -o lstart= 2>/dev/null) || continue
      [ "$actual" = "$started" ] || continue
      cat "$record"
    done
  } | jq -s .
}

# fm_seat_pipeline_report
# Read-only display of the managed wrapper's next selection and its live launch
# records.
fm_seat_pipeline_report() {
  fm_seat_pipeline_selection | jq -c --argjson live "$(fm_seat_pipeline_live)" '. + {liveAgents: $live}'
}

# fm_seat_list
# Every seat name that has a profile directory under the root, one per line, in
# a stable order. The set is read from the filesystem on every call, so nothing
# assumes which seats exist.
#
# The default seat is not listed here: it has no directory, and callers that
# present it add it themselves. A directory literally NAMED "default" is skipped
# for the same reason - that name is reserved for the ambient login, so such a
# directory can never be selected, and listing it would show a seat that every
# switch then refuses.
fm_seat_list() {
  local root entry name
  root=$(fm_seat_root)
  [ -d "$root" ] || return 0
  for entry in "$root"/*; do
    [ -d "$entry" ] || continue
    name=${entry##*/}
    [ "$name" != "$FM_SEAT_DEFAULT_NAME" ] || continue
    fm_seat_name_valid "$name" || continue
    printf '%s\n' "$name"
  done
}

# fm_seat_provider_in_use
# True when FM_SEAT_PROVIDER has a named seat, any config/<provider>-seat*
# setting, or an existing ambient home. The board and scheduled renewal show and
# renew a provider's default seat only then, so a Claude-only home never reads Codex.
fm_seat_provider_in_use() {
  local provider home
  provider=$(fm_seat_provider) || return 1
  [ -z "$(fm_seat_list)" ] || return 0
  compgen -G "$CONFIG/$provider-seat*" >/dev/null && return 0
  home=$(fm_seat_config_dir "$FM_SEAT_DEFAULT_NAME") || return 0
  [ -d "${home:-${HOME:-}/.$provider}" ]
}

# fm_seat_logged_in [config-dir]
# Exit 0 when the profile holds usable credentials, 3 when its session is
# signed in but its access token has lapsed and can still be renewed, 1 when it
# plainly holds no login, and 2 when the probe could not reach a verdict.
#
# The probe is `quota-axi --provider <vendor>`, run with the profile's own
# config-home variable, and for Claude and Codex a logged-in profile is the one
# that reports an oauth source. It deliberately does NOT use --profile-only for
# Claude: that flag reads only a credential FILE and never the Keychain, and on
# macOS a logged-in profile keeps its credentials in the Keychain, so
# --profile-only reports "credentials missing" for a perfectly good seat.
# --no-credential-refresh keeps the read from delegating a token renewal to the
# vendor CLI.
#
# Grok reports no oauth source at all. Measured against quota-axi 0.1.69 on
# 2026-11-06, a signed-in Grok home reports source `web` with
# state.authStatus `usable`, and an empty home reports source `unavailable`
# with authStatus `unusable` and every attempt skipped for
# credentials_missing - which is already the proven-empty shape the last test
# below reads. So Grok's positive verdict keys on that published authStatus
# rather than on a source name, and its negative verdict needs no new branch.
# docs/verification/claude-seats.md records the measurement.
#
# FM_SEAT_LOGIN_EXPIRED_RENEWABLE (3) is a USABLE seat, not a degraded one. A
# Claude access token lives eight hours from its last refresh, so a seat that
# nothing has launched on since yesterday reads this way for most of the window
# it spends as a rotation candidate. The session behind it is intact: launching
# a claude worker there makes Claude Code perform the refresh exchange against
# its own stored refresh token and rewrite the store. A refresh token is
# single-use: a second refresher racing an owning session can present a spent
# token. Every quota/probe read here stays non-renewing; fm-seat-renew-lib.sh
# projects renewal state; fm-seat-renew.py owns the locked owner preflight.
fm_seat_logged_in() {
  local dir=${1-} out
  # An API-key Codex home has no OAuth session to probe. fm_seat_codex_api_key
  # owns that distinction; quota-axi would report the absent OAuth token as
  # credentials_invalid and every caller would demand codex login.
  if [ "${FM_SEAT_PROVIDER:-claude}" = codex ] && fm_seat_codex_api_key "${dir:-${HOME:-}/.codex}"; then
    return 0
  fi
  command -v quota-axi >/dev/null 2>&1 || return 2
  command -v jq >/dev/null 2>&1 || return 2
  # quota-axi exits non-zero when the provider is unavailable but still prints
  # the report that SAYS so, and that report is exactly the "not logged in"
  # verdict this probe needs. So the exit status is deliberately ignored and the
  # decision comes from the document; only unreadable or invalid output is
  # undecided.
  out=$(fm_seat_quota_read "$dir") || return 2
  [ -n "$out" ] || return 2
  printf '%s\n' "$out" | jq -e . >/dev/null 2>&1 || return 2
  printf '%s\n' "$out" | jq -e --arg provider "${FM_SEAT_PROVIDER:-claude}" "$FM_QUOTA_ROW_JQ"'
    quota_row(.; $provider; (if $provider == "codex" then "codex-home" else "" end)) // empty
    | .state.authStatus == "credentials_invalid"
  ' >/dev/null 2>&1 && return 1
  printf '%s\n' "$out" | jq -e --arg provider "${FM_SEAT_PROVIDER:-claude}" "$FM_QUOTA_ROW_JQ"'
    quota_row(.; $provider; (if $provider == "codex" then "codex-home" else "" end)) // empty
    | if $provider == "grok"
      then .source != "unavailable" and ((.state.authStatus // "") == "usable")
      else .source == "oauth" and ((.state.authStatus // "") != "credentials_invalid")
      end
  ' >/dev/null 2>&1 && return 0
  # Soft expiry, read from the one field quota-axi publishes for it. Its own
  # type declares the contract this relies on: "Machine-readable local auth
  # usability, distinct from quota freshness. Callers must not infer logout from
  # provider status alone when this is set." The surrounding error text is NOT
  # that signal - the same state was measured reporting both "Claude access
  # token expired" and "Claude credential expired", depending on whether the
  # quota endpoint rate limited the read first - so this matches the field and
  # never the message.
  printf '%s\n' "$out" | jq -e --arg provider "${FM_SEAT_PROVIDER:-claude}" "$FM_QUOTA_ROW_JQ"'
    quota_row(.; $provider; (if $provider == "codex" then "codex-home" else "" end)) // empty
    | .state.authStatus == "expired_refreshable"
  ' >/dev/null 2>&1 && return "$FM_SEAT_LOGIN_EXPIRED_RENEWABLE"
  # Tell a clean "not logged in" apart from a probe that could not decide, so a
  # switch refuses on the first and reports uncertainty on the second. Only a
  # report where every credential source was actually consulted and came back
  # empty proves the profile holds no login.
  #
  # `keychain_unreachable` is NOT such a report: it says the store could not be
  # read, not that it is empty. Measured read-only against the installed
  # quota-axi on macOS, a profile that was never logged into and a profile that
  # IS signed in but whose one-time Keychain approval has not been granted yet
  # produce the same shape - every source skipped, the keychain unreachable. So
  # that shape cannot distinguish them and must stay undecided; treating it as
  # proof of absence would refuse a correctly signed-in seat with no way
  # through, exactly the state an owner is in moments after logging a seat in.
  # A signed-in seat whose quota endpoint is rate limited is also "unavailable",
  # and stays undecided for the same reason: its keychain attempt got past the
  # lookup and failed afterwards.
  #
  # An undecided read (2) is what `switch --force` may cross, and crossing it is
  # safe: a forced switch to a genuinely empty seat stops the next worker on its
  # first message with "Not logged in" rather than spending another account.
  # A proven-empty read (1) is never crossable. It is reached only when every
  # credential source was inspected and found missing or invalid: a file-backed
  # store with no profile, or a Keychain item Claude Code emptied in place after
  # Anthropic rejected its refresh token, which reads as `credentials_invalid`.
  # A 401 from the usage endpoint is deliberately NOT accepted as that proof,
  # even though quota-axi reports it as `auth_required`: quota-axi raises that
  # status for any 401, including one against a locally valid credential whose
  # refresh token a launch would still try. Such a read has a `failed` attempt,
  # because a credential was presented and rejected, so it stays undecided.
  printf '%s\n' "$out" | jq -e --arg provider "${FM_SEAT_PROVIDER:-claude}" "$FM_QUOTA_ROW_JQ"'
    quota_row(.; $provider; (if $provider == "codex" then "codex-home" else "" end)) // empty
    | .source == "unavailable"
      and ((.attempts // []) | length > 0
        and all(.status == "skipped"
          and (.error == "credentials_missing" or .error == "credentials_invalid")))
  ' >/dev/null 2>&1 && return 1
  return 2
}

# fm_seat_account [config-dir]
# The account email a profile is logged in as, when the probe can read one.
# Identity only; no token or credential content is ever read or printed.
fm_seat_account() {
  local dir=${1-} out
  command -v quota-axi >/dev/null 2>&1 || return 1
  command -v jq >/dev/null 2>&1 || return 1
  out=$(fm_seat_quota_read "$dir") || return 1
  [ -n "$out" ] || return 1
  printf '%s\n' "$out" | jq -er --arg provider "${FM_SEAT_PROVIDER:-claude}" "$FM_QUOTA_ROW_JQ"'
    quota_row(.; $provider; (if $provider == "codex" then "codex-home" else "" end)) // empty
    | .account.email // empty
  ' 2>/dev/null
}

# fm_seat_threshold
# The percent LEFT on the ACTIVE seat that trips an automatic switch, or empty
# when unset. Empty means no automatic switching at all: there is deliberately
# no default that would move accounts on a home that never asked for it.
# fm_seat_percent_file, in the automatic-mode section below, owns the parse.
fm_seat_threshold() {
  fm_seat_percent_file "$CONFIG/${FM_SEAT_PROVIDER:-claude}-seat-threshold"
}

# --- automatic mode -----------------------------------------------------------
# Readers and predicates for the three settings the file header lists: the
# TRIGGER on the active seat, the DESTINATION HEADROOM a candidate must exceed,
# and the EXTRA-USAGE POLICY for when neither can be satisfied.

# fm_seat_percent_file <path>
# The shared reader for a one-line percent setting: prints a percentage strictly
# above 0 and at most 100, or returns 1 for absent, empty, or malformed. A
# malformed value is never rounded into a usable number, because a setting that
# silently became something else is worse than one that reads as unset.
fm_seat_percent_file() {
  local path=${1-} v=
  [ -f "$path" ] || return 1
  v=$(sed -n '1p' "$path" 2>/dev/null | tr -d '[:space:]')
  [ -n "$v" ] || return 1
  local LC_ALL=C
  [[ "$v" =~ ^[0-9]+(\.[0-9]+)?$ ]] || return 1
  jq -en --arg v "$v" '($v | tonumber) > 0 and ($v | tonumber) <= 100' >/dev/null 2>&1 || return 1
  printf '%s\n' "$v"
}

# fm_seat_destination_min
# The minimum percent LEFT a seat must have to be a switch DESTINATION, or
# empty when unset. Unset means the rotation gate is login-only, exactly as it
# was before this setting existed: any logged-in seat qualifies and no
# candidate's quota is read at all.
fm_seat_destination_min() {
  fm_seat_percent_file "$CONFIG/${FM_SEAT_PROVIDER:-claude}-seat-destination-min"
}

# fm_seat_extra_usage_policy
# The policy for when no seat has headroom, as one line: `stop`, or
# `allow <usd>`. Returns 1 when unset, which means no dispatch hold of any kind
# - the fleet keeps launching Claude workers exactly as it does today.
#
# `stop` holds NEW Claude dispatch rather than starting workers that would run
# on paid extra usage. `allow <usd>` keeps dispatching while the seat's recorded
# extra-usage spend is below that dollar figure and holds once it is not.
fm_seat_extra_usage_policy() {
  [ "${FM_SEAT_PROVIDER:-claude}" = claude ] || return 1
  local path="$CONFIG/${FM_SEAT_PROVIDER:-claude}-seat-extra-usage" v='' amount=''
  [ -f "$path" ] || return 1
  v=$(sed -n '1p' "$path" 2>/dev/null)
  v=${v#"${v%%[![:space:]]*}"}
  v=${v%"${v##*[![:space:]]}"}
  [ -n "$v" ] || return 1
  local LC_ALL=C
  case "$v" in
    stop)
      printf 'stop\n'
      return 0
      ;;
    allow\ *)
      amount=${v#allow }
      amount=${amount#"${amount%%[![:space:]]*}"}
      [[ "$amount" =~ ^[0-9]+(\.[0-9]+)?$ ]] || return 1
      printf 'allow %s\n' "$amount"
      return 0
      ;;
  esac
  return 1
}

# fm_seat_name_list_file <path>
# Every seat name a one-name-per-line setting records, whitespace-trimmed, in
# the order the file records them, with blank lines dropped. Absent, empty, or
# whitespace-only prints nothing. The shared reader for every such file, so two
# of them can never disagree about what a line means.
#
# Lines are compared as plain strings and never validated here. A line that
# names no seat simply matches nothing, so a hand-edited file can hold a stale
# or misspelled name without either reaching a seat it did not name or
# suppressing the entries beside it.
fm_seat_name_list_file() {
  local path=${1-} line
  [ -f "$path" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    [ -n "$line" ] || continue
    printf '%s\n' "$line"
  done < "$path"
}

# fm_seat_auto_exclude_list
# Every seat name held out of AUTOMATIC rotation. Absent, empty, or
# whitespace-only means nothing is excluded, which is the fleet-wide default.
fm_seat_auto_exclude_list() {
  fm_seat_name_list_file "$CONFIG/${FM_SEAT_PROVIDER:-claude}-seat-auto-exclude"
}

# fm_seat_auto_excluded <name>
# True when <name> is held out of automatic rotation. This is the one owner of
# that question, so the candidate filter, the listing, and the status report can
# never disagree about which seats an automatic switch may land on.
#
# It is deliberately NOT consulted by `switch <name>`: the exclusion withholds a
# seat from the automatic paths only, and naming it explicitly stays a valid
# manual choice (docs/claude-seats.md).
fm_seat_auto_excluded() {
  local name=${1-} excluded identity
  [ -n "$name" ] || return 1
  identity=''
  if fm_seat_home_provider; then
    identity=$(fm_seat_credential_identity "$(fm_seat_config_dir "$name")") || return 1
  fi
  while IFS= read -r excluded; do
    [ "$excluded" = "$name" ] && return 0
    if [ -n "$identity" ] && fm_seat_name_valid "$excluded" &&
      [ "$identity" = "$(fm_seat_credential_identity "$(fm_seat_config_dir "$excluded")")" ]; then
      return 0
    fi
  done < <(fm_seat_auto_exclude_list)
  return 1
}

# --- plans with no five-hour window ------------------------------------------
# config/<provider>-seat-no-session-window names the seats whose PLAN carries no
# five-hour window at all, one per line, in the operator's own hand. It is the
# single declaration of that fact: nothing here infers it from a reading, and no
# seat name is built into the code.
#
# Such a plan is bounded by its weekly window alone, so a five-hour figure in
# that seat's report is not a bound on it. Rather than teaching every gate,
# trigger, ranking and report to skip that figure for some seats, the
# declaration is applied once where a seat's report is read: the evidence
# cache's live read (bin/fm-seat-quota-cache.py) removes the five-hour window
# and restamps the account-level percentage from the WEEK's own reported figure
# before anything judges, caches or falls back on that report. Every policy
# downstream then reads a report in which that seat simply has no five-hour
# window, which is what its plan says.

# fm_seat_no_session_window_any
# True when the declaration names at least one seat. The paths that change
# SHAPE for a declared seat - which qualifying candidate a rotation prefers -
# ask this first, so a home that declares none reads exactly as many quotas and
# reaches exactly the same answers as before the declaration existed.
fm_seat_no_session_window_any() {
  [ -n "$(fm_seat_no_session_window_list | sed -n '1p')" ]
}

# fm_seat_no_session_window_list
# Every seat name declared to have no five-hour window.
fm_seat_no_session_window_list() {
  fm_seat_name_list_file "$CONFIG/${FM_SEAT_PROVIDER:-claude}-seat-no-session-window"
}

# fm_seat_no_session_window <name>
# True when <name>'s plan is declared to carry no five-hour window. The one
# owner of that question, so the quota read, the launch hold, the quota floor's
# wake test, the rotation preference and every report agree about which seats
# only their week bounds.
fm_seat_no_session_window() {
  local name=${1-} declared
  [ -n "$name" ] || return 1
  while IFS= read -r declared; do
    [ "$declared" = "$name" ] && return 0
  done < <(fm_seat_no_session_window_list)
  return 1
}

# The rewrite that applies the declaration to one seat's report. `drop_session`
# takes a provider ROW and returns it with no five-hour window and with every
# account-level figure restamped from the week. fm_seat_drop_session_report below
# is the one caller, and the evidence cache's live read and leader selection's
# reads are its only callers, so the quota read, the dispatch gate, the cache's
# own success and fallback tests and the leader cannot drift apart about which
# windows bound a declared seat.
#
# Nothing is invented. The substituted percentage is the weekly window's own
# reported `percentRemaining`, and when the report carries no weekly percentage
# there is nothing to substitute, so the figures are left exactly as they came
# and the seat reads as it did before. An `exhausted_now` runway is cleared only
# while the week itself reports room, because a declared seat's week is the only
# window that can exhaust it. So is a runway whose own `limitingWindowId` names a
# dropped window, together with the seconds and instant projected from that
# window; a runway that names the week, or names no window, is left as it came.
# shellcheck disable=SC2016  # jq program text, not shell expansion
FM_SEAT_NO_SESSION_JQ='
  def session_window: .id == "five_hour" or .id == "session" or .windowSeconds == 18000;
  def weekly_window: .id == "seven_day" or .id == "weekly" or .windowSeconds == 604800;
  def drop_session:
    ((.windows // []) | map(select(weekly_window)) | first) as $week
    | ((.windows // []) | map(select(session_window) | .id)) as $dropped
    | .windows = ((.windows // []) | map(select(session_window | not)))
    | if ($week.percentRemaining | type) == "number" and ($week.id | type) == "string" then
        ($week.percentRemaining) as $left
        | .quotaSemantics.effectiveAvailability =
            ((.quotaSemantics.effectiveAvailability // []) | map(
              if .scope == "all_models" or .scope == "all_products" then
                (if .status == "known" then
                   .effectivePercentRemaining = $left
                   | .limitingWindowIds = [$week.id]
                 else . end)
                | (if (.boundedBy | type) == "array" then
                     .boundedBy = ((.boundedBy - $dropped) | if length == 0 then [$week.id] else . end)
                   else . end)
                | ((.runway.limitingWindowId // null) as $limit
                   | ($limit != null and ($dropped | index([$limit])) != null) as $session_runway
                   | if (((.runway.status // "") == "exhausted_now") or $session_runway) and $left > 0
                     then .runway.status = (if .status == "known" then "through_reset" else "unknown" end)
                       | (if $session_runway
                          then .runway |= del(.usableRunwaySeconds, .projectedExhaustedAt, .limitingWindowId)
                          else . end)
                     else . end)
              else . end))
      else . end;
'

# fm_seat_profile_plan <profile-dir>
# The plan the declaration gives the seat this profile belongs to:
# `no-session-window` for a declared seat and `standard` for every other one.
# The evidence cache is told this with every read, because it keys, rewrites
# and judges a report by it and cannot read this home's config itself.
fm_seat_profile_plan() {
  if fm_seat_no_session_window_any &&
    fm_seat_no_session_window "$(fm_seat_name_of_profile "${1-}")"; then
    printf 'no-session-window\n'
  else
    printf 'standard\n'
  fi
}

# fm_seat_drop_session_report <quota-json>
# The report with the active provider's row rewritten as a plan with no
# five-hour window. Returns 1 when the report does not parse, which the cache
# treats exactly like a live read that did not parse.
fm_seat_drop_session_report() {
  local lane=''
  [ "${FM_SEAT_PROVIDER:-claude}" != codex ] || lane=codex-home
  printf '%s\n' "${1-}" | jq -c --arg provider "${FM_SEAT_PROVIDER:-claude}" \
    --arg lane "$lane" "$FM_QUOTA_ROW_JQ$FM_SEAT_NO_SESSION_JQ"'
    quota_row(.; $provider; $lane) as $row
    | if ($row // null) == null then . else
        .providers = (.providers | map(
          if .provider == $provider and ((.accountKey // "") == ($row.accountKey // ""))
          then drop_session else . end))
      end
  '
}

# THE RECORDED QUOTA TOOL DIRECTORY, state/.quota-tool-dir.
# quota-axi can be installed where only a login shell reaches it - a per-shell
# version-manager directory is the common case - and a long-lived daemon's own
# PATH then carries no quota-axi at all. The launch such a daemon starts can
# therefore read no quota and holds every time, while the same seat reads fine
# from a shell. So every firstmate process that is about to read quota and CAN
# find the tool records where, and a launch that cannot find it reads quota
# through that directory, checked rather than trusted.
#
# The record is deliberately not bound to the session lock. Writing it only
# when a lead acquires its lock leaves a home upgraded mid-session with no
# record at all until the lead restarts, which is exactly the hold this exists
# to prevent. These three functions own the record; nothing else writes it.

# fm_seat_quota_tool_dir
# The PHYSICAL directory this shell's PATH finds quota-axi in, or 1 when it
# finds none. The physical directory is what matters: a version manager's
# per-shell directory is a symlink into whichever installation that shell
# selected, and the installations on one machine need not all carry the tool,
# so a launch that followed the symlink can end up pointed at an installation
# with no quota-axi in it at all.
fm_seat_quota_tool_dir() {
  local tool dir
  tool=$(command -v quota-axi 2>/dev/null) || return 1
  case "$tool" in */*) ;; *) return 1 ;; esac
  dir=$(CDPATH='' cd -- "${tool%/*}" 2>/dev/null && pwd -P) || return 1
  [ -x "$dir/quota-axi" ] || return 1
  printf '%s\n' "$dir"
}

# fm_seat_quota_tool_record
# Record this shell's quota tool directory for the launches that cannot find
# the tool themselves. A shell that cannot find it either records nothing and
# leaves any existing record alone, because a blind process knows no better
# location than the one already recorded. Never fails a caller: the record is
# an aid to a later launch, not a precondition of this read.
#
# FM_SEAT_QUOTA_TOOL_RECORDED set in a shell stops it and the subshells it
# starts from recording. Reads run in command substitutions, so setting it here
# lasts only for that one read; a process that must never record, such as the
# pipeline launch, sets it before its first read.
fm_seat_quota_tool_record() {
  local dir tmp path
  [ -n "${STATE:-}" ] || return 0
  [ -z "${FM_SEAT_QUOTA_TOOL_RECORDED:-}" ] || return 0
  FM_SEAT_QUOTA_TOOL_RECORDED=1
  dir=$(fm_seat_quota_tool_dir) || return 0
  path="$STATE/.quota-tool-dir"
  [ "$dir" != "$(cat "$path" 2>/dev/null)" ] || return 0
  mkdir -p "$STATE" 2>/dev/null || return 0
  tmp=$(umask 077; mktemp "$STATE/.quota-tool-dir.XXXXXX" 2>/dev/null) || return 0
  printf '%s\n' "$dir" > "$tmp" 2>/dev/null || { rm -f -- "$tmp"; return 0; }
  mv -f -- "$tmp" "$path" 2>/dev/null || rm -f -- "$tmp"
  return 0
}

# fm_seat_quota_tool_recorded <state>
# The recorded directory, or 1 when no record names one that holds an
# executable quota-axi now. The record is checked on every read rather than
# trusted, so a node version the installation moved out from under, a pruned
# directory, or a hand-edited record names no tool instead of a broken one.
fm_seat_quota_tool_recorded() {
  local state=${1-} dir
  [ -n "$state" ] || return 1
  dir=$(head -n 1 "$state/.quota-tool-dir" 2>/dev/null) || return 1
  case "$dir" in /*) ;; *) return 1 ;; esac
  [ -x "$dir/quota-axi" ] || return 1
  printf '%s\n' "$dir"
}

# fm_seat_read_bound
# Seconds one quota read may take: 10, or less when FM_SEAT_READ_DEADLINE (an
# epoch second) is set and closer than that. Returns 1 when the deadline leaves
# no whole second, so the read is not made at all. bin/fm-seat.sh auto sets the
# deadline from the watcher's per-check budget, so every read one pass makes,
# including those of a switch it runs as a child, fits inside that budget.
fm_seat_read_bound() {
  local bound=10 deadline=${FM_SEAT_READ_DEADLINE:-} left
  case "$deadline" in
    '') ;;
    *[!0-9]*) return 1 ;;
    *)
      left=$((deadline - $(date +%s)))
      [ "$left" -ge "$bound" ] || bound=$left
      ;;
  esac
  [ "$bound" -ge 1 ] || return 1
  printf '%s\n' "$bound"
}

# fm_seat_memo_key <config-dir>
# A filesystem-safe name for one profile's memo entry, so two seats never share
# one and no profile path can escape the memo directory. The AMBIENT profile is
# the empty string and gets a name of its own rather than an empty one, which
# would name the memo directory itself; every other key is prefixed, so no
# profile path can ever sanitize into that name.
fm_seat_memo_key() {
  local dir=${1-}
  [ -n "$dir" ] || { printf '%s-ambient' "${FM_SEAT_PROVIDER:-claude}"; return 0; }
  printf '%s-profile-%s' "${FM_SEAT_PROVIDER:-claude}" "$(printf '%s' "$dir" | tr -c 'A-Za-z0-9_-' '_')"
}

# fm_seat_quota_read <config-dir>
# Shared fresh quota evidence for every seat probe and quota read, printed
# with the unchanged producer schema. A failed cache or bounded live read
# returns 1, which every caller treats as no verdict.
#
# The exit status of quota-axi is otherwise deliberately ignored: an unavailable
# provider still prints the report that says so, and that report is what
# decides.
#
# THE PER-PASS MEMO. With FM_SEAT_READ_MEMO_DIR set, the first read of a profile
# is stored there and every later read of the SAME profile in that pass reuses
# it, including the reads a `switch` run as a child makes, because the variable
# is exported. One automatic pass therefore makes at most one quota call per
# seat however many questions it asks about it. A read that gave no verdict is
# memoed as such, so a seat whose store is slow or unreachable cannot spend the
# pass's whole budget twice. Only a watch pass or a single short command sets
# the memo - a switch asks one profile both whether it is logged in and whether
# it has quota - and no long-lived caller does; the shared profile cache below
# additionally coalesces fresh reads across processes and honors endpoint
# backoff.
fm_seat_quota_read() {
  local dir=${1-} bound out memo='' provider
  provider=$(fm_seat_provider) || return 1
  fm_seat_quota_tool_record
  # The profile the cache keys and the transport reads must be the same one, so
  # resolve a home provider's ambient default here rather than inside either of
  # them.
  if [ "$provider" = codex ]; then
    dir=${dir:-${HOME:-}/.codex}
  elif [ "$provider" = grok ]; then
    dir=$(fm_seat_grok_home "$dir")
  fi
  if [ -n "${FM_SEAT_READ_MEMO_DIR:-}" ] && [ -d "${FM_SEAT_READ_MEMO_DIR:-}" ]; then
    memo="$FM_SEAT_READ_MEMO_DIR/$(fm_seat_memo_key "$dir")"
    [ ! -f "$memo.fail" ] || return 1
    if [ -f "$memo" ]; then
      cat "$memo"
      return 0
    fi
  fi
  bound=$(fm_seat_read_bound) || return 1
  out=$(python3 "${BASH_SOURCE[0]%/*}/fm-seat-quota-cache.py" "$dir" "$bound" 0 raw "$provider" \
    "$(fm_seat_profile_plan "$dir")") || return 1
  out=$(printf '%s\n' "$out" | jq -ce '.report // empty') || {
    [ -z "$memo" ] || : > "$memo.fail" 2>/dev/null || true
    return 1
  }
  [ -z "$memo" ] || printf '%s\n' "$out" > "$memo" 2>/dev/null || true
  printf '%s\n' "$out"
}

# Uncached transport, called only by the cache's locked refresh. Keep the
# no-credential-refresh boundary and bounded quota-axi invocation here.
fm_seat_quota_live() {
  local dir=${1-} bound out rc provider env_name
  local -a profile_args=()
  command -v quota-axi >/dev/null 2>&1 || return 1
  provider=$(fm_seat_provider) || return 1
  env_name=$(fm_seat_env_name) || return 1
  if [ "$provider" = codex ]; then
    dir=${dir:-${HOME:-}/.codex}
    profile_args=(--profile-only)
  elif [ "$provider" = grok ]; then
    # Grok takes no --profile-only: quota-axi 0.1.69 accepts that flag only
    # with CLAUDE_CONFIG_DIR or CODEX_HOME and exits 5 without a report here.
    # GROK_HOME alone selects the account, which is what makes a per-seat read
    # per-seat; measured 2026-11-06 and recorded in
    # docs/verification/claude-seats.md.
    dir=$(fm_seat_grok_home "$dir")
  fi
  bound=$(fm_seat_read_bound) || return 1
  out=$(fm_run_timed "$bound" env "$env_name=$dir" \
    quota-axi --provider "$provider" "${profile_args[@]+"${profile_args[@]}"}" \
    --no-credential-refresh --full --json 2>/dev/null </dev/null)
  rc=$?
  fm_timed_out "$rc" && return 1
  printf '%s\n' "$out"
}

# fm_seat_quota_json <config-dir>
# One fm_seat_quota_read of a seat's own profile, in the producer's own schema.
# Returns 1 when the read could not be made, ran out of time, or did not parse,
# which every caller must treat as "no verdict" rather than as any particular
# number. A seat declared to have no five-hour window comes back without that
# window (fm_seat_drop_session_report); every other seat comes back byte for
# byte as the producer wrote it.
fm_seat_quota_json() {
  local dir=${1-} out
  command -v jq >/dev/null 2>&1 || return 1
  out=$(fm_seat_quota_read "$dir") || return 1
  [ -n "$out" ] || return 1
  printf '%s\n' "$out" | jq -e . >/dev/null 2>&1 || return 1
  printf '%s\n' "$out"
}

# fm_seat_remaining_from <quota-json>
# The tightest percent LEFT across a seat's ACCOUNT-level scopes
# (all_models/all_products), read through the same quota_effective the dispatch
# chooser uses, so there is one owner of which windows bound a worker with no
# specific model. A model- or product-only window does not count: it constrains
# only workers on that model.
#
# An exhausted runway prints 0, because a seat with no runway left has no
# headroom whatever its percentage says. Anything else unreadable returns 1, so
# an ambiguous quota can never be mistaken for a number.
fm_seat_remaining_from() {
  local out=${1-} remaining
  [ -n "$out" ] || return 1
  remaining=$(printf '%s\n' "$out" | jq -r --arg provider "${FM_SEAT_PROVIDER:-claude}" "$FM_QUOTA_ROW_JQ"'
    quota_effective(quota_row(.; $provider; (if $provider == "codex" then "codex-home" else "" end)); "default")
    | if (.runway.status // "") == "exhausted_now" then "0"
      elif .status == "known" and (.effectivePercentRemaining | type) == "number"
      then (.effectivePercentRemaining | tostring)
      else "error"
      end
  ' 2>/dev/null) || return 1
  [ -n "$remaining" ] && [ "$remaining" != error ] || return 1
  printf '%s\n' "$remaining"
}

# fm_seat_remaining <config-dir>
# Percent LEFT for one seat's profile, or 1 when the quota gave no verdict.
fm_seat_remaining() {
  local out
  out=$(fm_seat_quota_json "${1-}") || return 1
  fm_seat_remaining_from "$out"
}

# fm_seat_extra_spent_from <quota-json>
# Dollars already spent on paid extra usage for this seat, read from the
# `extra_usage` window quota-axi reports (kind `credits`, carrying spentUsd and
# limitUsd). Returns 1 when the account returns no such window or its spend is
# not a number; a seat with no extra-usage window has no observable spend, which
# is not the same as a spend of zero and must not be reported as one.
fm_seat_extra_spent_from() {
  local out=${1-} spent
  [ -n "$out" ] || return 1
  spent=$(printf '%s\n' "$out" | jq -r --arg provider "${FM_SEAT_PROVIDER:-claude}" "$FM_QUOTA_ROW_JQ"'
    quota_row(.; $provider; (if $provider == "codex" then "codex-home" else "" end)) as $row
    | if ($row // null) == null then "error" else
        (($row.windows // []) | map(select(.id == "extra_usage")) | first) as $w
        | if ($w // null) == null or ($w.spentUsd | type) != "number"
          then "error" else ($w.spentUsd | tostring) end
      end
  ' 2>/dev/null) || return 1
  [ -n "$spent" ] && [ "$spent" != error ] || return 1
  printf '%s\n' "$spent"
}

# fm_seat_extra_limit_from <quota-json>
# The account's own extra-usage ceiling in dollars, for reporting only. The
# firstmate-side cap is a separate, smaller figure this fleet enforces itself.
fm_seat_extra_limit_from() {
  local out=${1-} limit
  [ -n "$out" ] || return 1
  limit=$(printf '%s\n' "$out" | jq -r --arg provider "${FM_SEAT_PROVIDER:-claude}" "$FM_QUOTA_ROW_JQ"'
    quota_row(.; $provider; (if $provider == "codex" then "codex-home" else "" end)) as $row
    | if ($row // null) == null then "error" else
        (($row.windows // []) | map(select(.id == "extra_usage")) | first) as $w
        | if ($w // null) == null or ($w.limitUsd | type) != "number"
          then "error" else ($w.limitUsd | tostring) end
      end
  ' 2>/dev/null) || return 1
  [ -n "$limit" ] && [ "$limit" != error ] || return 1
  printf '%s\n' "$limit"
}

# fm_seat_in_extra_usage_from <quota-json>
# Exit 0 when this seat is drawing on paid extra usage right now: its plan quota
# reads as gone AND the account reports extra-usage spend above zero. Both halves
# are required, because an account can carry historical extra-usage spend from an
# earlier window while its current plan quota is perfectly healthy.
fm_seat_in_extra_usage_from() {
  local out=${1-} remaining spent
  remaining=$(fm_seat_remaining_from "$out") || return 1
  jq -en --arg r "$remaining" '($r | tonumber) <= 0' >/dev/null 2>&1 || return 1
  spent=$(fm_seat_extra_spent_from "$out") || return 1
  jq -en --arg s "$spent" '($s | tonumber) > 0' >/dev/null 2>&1
}

# --- quota floor --------------------------------------------------------------
# The floor takes a seat OUT of automatic rotation when one of its account-level
# windows reads at or below it - the seat is "resting" - and brings it back only
# when a fresh reading proves it recovered. It is a separate record from
# config/claude-seat-auto-exclude on purpose: that file holds the operator's
# standing choice and is never lifted automatically, while this one is written
# only by the watch. docs/claude-seats.md owns the operator procedure and
# docs/configuration.md "Claude seats" owns the five files.
#
#   config/claude-seat-floor        percent LEFT at or below which a seat rests
#   config/claude-seat-floor-readd  percent LEFT both windows must regain
#   config/claude-seat-floor-dwell  seconds a seat must rest before it may wake
#   config/claude-seat-session-share  assumed percent of a WEEK one whole
#                                   session window costs, until it is measured
#   config/claude-seat-resting      the record of which seats are resting

# The assumed share of a week one whole session costs, used until the share has
# been measured on that account twice. Measured co-movement on the live plan
# bounded one session at 15-19% of a week, so 20 is the conservative side of it.
FM_SEAT_SESSION_SHARE_DEFAULT=20
# Seconds a seat must have been resting before any reading may wake it. Two
# watch sweeps at the default FM_CHECK_INTERVAL, so one odd reading cannot
# round-trip a seat inside a single cycle.
FM_SEAT_FLOOR_DWELL_DEFAULT=600
# The allowance applied wherever a LOCAL epoch is compared against a resetsAt
# the service stamped. The service's own clock is not exposed, so skew cannot be
# measured and a fixed margin is the honest substitute for measuring it.
# shellcheck disable=SC2034 # read by bin/fm-seat.sh's floor pass, not here.
FM_SEAT_RESET_MARGIN=300
# The two account-level windows the floor reads, in the id vocabulary quota-axi
# itself publishes. Model- and product-scoped windows and extra_usage are never
# floor inputs: they constrain a different thing from the plan quota a rotation
# destination needs.
FM_SEAT_SESSION_WINDOW=five_hour
FM_SEAT_WEEK_WINDOW=seven_day

# fm_seat_seconds_file <path>
# The reader for a one-line whole-second setting: prints the number, or returns
# 1 for absent, empty, or malformed, so a setting that silently became something
# else reads as unset rather than as some other duration. Zero is a real value -
# for the rest time it means no minimum rest - and is deliberately not folded
# into "unset", which would silently restore the default instead.
fm_seat_seconds_file() {
  local path=${1-} v=
  [ -f "$path" ] || return 1
  v=$(sed -n '1p' "$path" 2>/dev/null | tr -d '[:space:]')
  [ -n "$v" ] || return 1
  local LC_ALL=C
  [[ "$v" =~ ^[0-9]+$ ]] || return 1
  printf '%s\n' "$v"
}

# fm_seat_floor
# The percent LEFT at or below which a seat is taken out of automatic rotation,
# or empty when unset. Absent is off: no seat is ever rested, no extra quota is
# read, and every automatic path behaves exactly as it did before the floor
# existed.
fm_seat_floor() {
  [ "${FM_SEAT_PROVIDER:-claude}" = claude ] || return 1
  fm_seat_percent_file "$CONFIG/${FM_SEAT_PROVIDER:-claude}-seat-floor"
}

# fm_seat_floor_readd
# The percent LEFT BOTH windows must regain before a resting seat may wake.
# Configured explicitly, or derived as min(100, max(3 x floor, floor + 10)) so a
# floor on its own already carries hysteresis: 15 for a floor of 5. A configured
# level at or below the floor - say the floor was raised after it was set - is
# ignored for the derived one, because waking a seat the next reading rests
# again would flap it every rest period. Returns 1 when no floor is configured,
# because there is then nothing to come back from.
fm_seat_floor_readd() {
  local floor readd
  floor=$(fm_seat_floor) || return 1
  if readd=$(fm_seat_percent_file "$CONFIG/${FM_SEAT_PROVIDER:-claude}-seat-floor-readd") &&
    jq -en --arg r "$readd" --arg f "$floor" '($r | tonumber) > ($f | tonumber)' >/dev/null 2>&1; then
    printf '%s\n' "$readd"
    return 0
  fi
  jq -rn --arg f "$floor" \
    '[100, ([(($f | tonumber) * 3), (($f | tonumber) + 10)] | max)] | min | tostring' 2>/dev/null
}

# fm_seat_floor_dwell
# Seconds a seat must have been resting before any reading may wake it.
fm_seat_floor_dwell() {
  local v
  v=$(fm_seat_seconds_file "$CONFIG/${FM_SEAT_PROVIDER:-claude}-seat-floor-dwell") || v=$FM_SEAT_FLOOR_DWELL_DEFAULT
  printf '%s\n' "$v"
}

# fm_seat_session_share_setting
# The ASSUMED share of a week one whole session costs, as configured or as the
# built-in default. It is used until the share has been measured on an account,
# and it is the one percentage here that does not count percent left.
fm_seat_session_share_setting() {
  local v
  v=$(fm_seat_percent_file "$CONFIG/${FM_SEAT_PROVIDER:-claude}-seat-session-share") || v=$FM_SEAT_SESSION_SHARE_DEFAULT
  printf '%s\n' "$v"
}

# fm_seat_iso_to_epoch <timestamp>
# Epoch seconds for one quota-axi reset time, or 1 for any shape this cannot
# read, so a malformed time is refused rather than read as "now". quota-axi
# stamps them as 2026-10-08T01:00:00.339725+00:00, so the fractional second is
# dropped and the offset is applied arithmetically; a bare Z is accepted too.
#
# The parse lives here rather than reusing bin/fm-classify-lib.sh's reader
# because nothing on the seat path - this library, the spawn gate, or the seat
# board - sources that library, and pulling it in for one date shape would cost
# every one of them the whole wake classifier.
fm_seat_iso_to_epoch() {
  local ts=${1-} sign='' offset='' hh mm base
  [ -n "$ts" ] || return 1
  local LC_ALL=C
  # Take the zone designator off first, then drop any fractional second, so the
  # remaining text is one shape whichever way the service stamped it.
  case "$ts" in
    *Z) ts=${ts%Z} ;;
    *+[0-9][0-9]:[0-9][0-9]) sign=+; offset=${ts##*+}; ts=${ts%+*} ;;
    *-[0-9][0-9]:[0-9][0-9]) sign=-; offset=${ts##*-}; ts=${ts%-*} ;;
    *) return 1 ;;
  esac
  ts=${ts%%.*}
  case "$ts" in
    [0-9][0-9][0-9][0-9]-[0-1][0-9]-[0-3][0-9]T[0-2][0-9]:[0-5][0-9]) ts="$ts:00" ;;
    [0-9][0-9][0-9][0-9]-[0-1][0-9]-[0-3][0-9]T[0-2][0-9]:[0-5][0-9]:[0-5][0-9]) ;;
    *) return 1 ;;
  esac
  base=$(date -u -j -f '%Y-%m-%dT%H:%M:%S' "$ts" +%s 2>/dev/null) \
    || base=$(date -u -d "${ts}Z" +%s 2>/dev/null) \
    || return 1
  if [ -n "$offset" ]; then
    hh=${offset%%:*}
    mm=${offset##*:}
    # An offset says how far the stamped wall clock runs AHEAD of UTC, so
    # reading it as UTC overshoots by exactly that much; the correction inverts.
    if [ "$sign" = + ]; then
      base=$((base - (10#$hh * 3600 + 10#$mm * 60)))
    else
      base=$((base + (10#$hh * 3600 + 10#$mm * 60)))
    fi
  fi
  printf '%s\n' "$base"
}

# fm_seat_windows_from <quota-json>
# The two account-level windows the floor reads, one row each, as
# `id<TAB>percentRemaining<TAB>resetsAt<TAB>windowSeconds<TAB>reservePercentPoints`.
# A window the report does not carry prints no row at all, and an absent field
# prints empty, so a caller can tell "not reported" from a number. This is the
# one owner of that extraction, so the watch and the board can never disagree
# about which windows the floor is about.
#
# The fifth field is quota-axi's OWN `pace.reservePercentPoints` for that
# window: the percentage points left over once the rest of the window is
# projected to burn at the pace already measured. It is carried here rather
# than recomputed so the seat-choice policy uses the vendor's projection
# instead of a burn model of firstmate's own invention.
fm_seat_windows_from() {
  local out=${1-}
  [ -n "$out" ] || return 1
  printf '%s\n' "$out" | jq -r --arg provider "${FM_SEAT_PROVIDER:-claude}" "$FM_QUOTA_ROW_JQ"'
    quota_row(.; $provider; (if $provider == "codex" then "codex-home" else "" end)) as $row
    | if ($row // null) == null then empty else
        ($row.windows // [])[]
        | (if $provider == "codex" then
             if .windowSeconds == 604800 or .id == "weekly" then .id = "seven_day"
             elif .windowSeconds == 18000 or .id == "session" then .id = "five_hour"
             else . end
           else . end)
        | select(.id == "five_hour" or .id == "seven_day")
        | [ .id,
            ((.percentRemaining // "") | tostring),
            (.resetsAt // ""),
            ((.windowSeconds // "") | tostring),
            ((.pace.reservePercentPoints // "") | tostring) ]
        | @tsv
      end
  ' 2>/dev/null
}

# fm_seat_window_field <windows-text> <window-id> <column>
# One field of one fm_seat_windows_from row, or 1 when that window or field is
# not reported.
fm_seat_window_field() {
  local rows=${1-} id=${2-} col=${3-} v
  v=$(printf '%s\n' "$rows" | awk -F'\t' -v id="$id" -v c="$col" '$1 == id { print $c; exit }')
  [ -n "$v" ] || return 1
  printf '%s\n' "$v"
}

# --- the seat-choice policy ---------------------------------------------------
# Two separate questions, never one number. The WEEKLY window decides which
# seat carries work; the five-hour window decides only when, because a
# five-hour dip is a short wait rather than a spent account. Reading one
# collapsed percentage for both is what moved the lead between two seats on
# 2026-10-15/16: a seat with 65% of its week left read as "18%" because its
# five-hour window was down, and the rotation treated that as a spent seat.
# docs/claude-seats.md owns the operator-facing statement of this policy.

# fm_seat_reset_phrase <resetsAt>
# One reset stamp as `YYYY-MM-DD HH:MMZ`, from the report's own text: the
# fractional second is dropped and a +00:00 offset is written as Z, so the same
# instant always reads the same way whichever shape quota-axi stamped it in.
# A stamp in another shape is printed unchanged rather than reformatted into
# something it may not mean. Returns 1 for an absent stamp.
fm_seat_reset_phrase() {
  local at=${1-} zone=''
  [ -n "$at" ] || return 1
  case "$at" in
    *Z) zone=Z; at=${at%Z} ;;
    *+[0-9][0-9]:[0-9][0-9]) zone="+${at##*+}"; at=${at%+*} ;;
    *-[0-9][0-9]:[0-9][0-9]) zone="-${at##*-}"; at=${at%-*} ;;
    *) printf '%s\n' "$at"; return 0 ;;
  esac
  at=${at%%.*}
  [ "$zone" != '+00:00' ] || zone=Z
  case "$at" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]) at=${at%:*} ;;
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]) ;;
    *) printf '%s%s\n' "$at" "$zone"; return 0 ;;
  esac
  printf '%s %s%s\n' "${at%%T*}" "${at#*T}" "$zone"
}

# fm_seat_headroom_from <quota-json>
# One seat's headroom exactly as the policy reads it, as a single row:
#   <week-left>\t<week-spare>\t<week-resets>\t<session-left>\t<session-resets>\t<account-left>
# Every field is taken from quota-axi's own output and an unreported one is
# empty, so a caller can always tell "not reported" from a number and never has
# to infer one window's state from another's. Returns 1 when the report carries
# neither a weekly window nor an account-level figure, which is the no-verdict
# case every caller must refuse to guess at.
#
# This is the one read the whole policy is built on: the gate, the trigger and
# every line that shows a seat's headroom take their figures from this row, so
# a switch can never be decided on one window while the notice names another.
fm_seat_headroom_from() {
  local out=${1-} rows week_left week_spare week_reset session_left session_reset account
  [ -n "$out" ] || return 1
  rows=$(fm_seat_windows_from "$out") || rows=''
  week_left=$(fm_seat_window_field "$rows" "$FM_SEAT_WEEK_WINDOW" 2) || week_left=''
  week_reset=$(fm_seat_window_field "$rows" "$FM_SEAT_WEEK_WINDOW" 3) || week_reset=''
  week_spare=$(fm_seat_window_field "$rows" "$FM_SEAT_WEEK_WINDOW" 5) || week_spare=''
  session_left=$(fm_seat_window_field "$rows" "$FM_SEAT_SESSION_WINDOW" 2) || session_left=''
  session_reset=$(fm_seat_window_field "$rows" "$FM_SEAT_SESSION_WINDOW" 3) || session_reset=''
  account=$(fm_seat_remaining_from "$out") || account=''
  [ -n "$week_left" ] || [ -n "$account" ] || return 1
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$week_left" "$week_spare" "$week_reset" "$session_left" "$session_reset" "$account"
}

# fm_seat_headroom_field <headroom-row> <column>
# One field of an fm_seat_headroom_from row, or 1 when it was not reported.
fm_seat_headroom_field() {
  local v
  v=$(printf '%s\n' "${1-}" | awk -F'\t' -v c="${2-}" 'NR == 1 { print $c }')
  [ -n "$v" ] || return 1
  printf '%s\n' "$v"
}

# fm_seat_choice_spare <headroom-row>
# WHICH SEAT. The seat's weekly spare as `<basis><TAB><points>`: how many
# percentage points of the week are left over once the rest of the week is
# projected to burn at the pace already measured. Three bases, best first:
#
#   week-spare  quota-axi's own pace projection for the seven-day window
#   week-left   the seven-day window's plain percent left, when that window is
#               reported but carries no projection
#   account     the collapsed account-level figure, for a report with no weekly
#               window at all - which is what this had before the policy
#
# Two seats are only ever compared on the SAME basis, because points of spare
# and plain percent left are different quantities. Returns 1 when the row
# carries none of them.
fm_seat_choice_spare() {
  local row=${1-} v
  if v=$(fm_seat_headroom_field "$row" 2); then
    printf 'week-spare\t%s\n' "$v"
    return 0
  fi
  if v=$(fm_seat_headroom_field "$row" 1); then
    printf 'week-left\t%s\n' "$v"
    return 0
  fi
  if v=$(fm_seat_headroom_field "$row" 6); then
    printf 'account\t%s\n' "$v"
    return 0
  fi
  return 1
}

# fm_seat_trigger_left <headroom-row>
# WHEN TO LOOK. The percent left a crossing is measured against, as
# `<basis><TAB><percent>`: the seven-day window when it is reported, and the
# collapsed account figure otherwise. A five-hour DIP is deliberately not read
# here, so a session that is merely down no longer fires a rotation or a lead
# move on its own; running work waits for the window's reset rather than
# changing account, and a NEW worker is routed off that seat at launch instead
# (bin/fm-seat.sh launch-destination, called by bin/fm-spawn.sh).
#
# A seat with nothing left AT ALL is the one exception, and it comes first: a
# spent five-hour window means no worker launched there can run now, whatever
# the week says, so the account figure is what the crossing reads and new work
# goes to a seat that has session room. That is the other half of the policy -
# wait out a dip, but never start work on a seat that cannot take it - and it
# is the same zero `fm_seat_depleted_from` already refuses as a destination.
fm_seat_trigger_left() {
  local row=${1-} v account=''
  account=$(fm_seat_headroom_field "$row" 6) || account=''
  if [ -n "$account" ] &&
    jq -en --arg a "$account" '($a | tonumber) <= 0' >/dev/null 2>&1; then
    printf 'account\t%s\n' "$account"
    return 0
  fi
  if v=$(fm_seat_headroom_field "$row" 1); then
    printf 'week\t%s\n' "$v"
    return 0
  fi
  [ -n "$account" ] || return 1
  printf 'account\t%s\n' "$account"
}

# fm_seat_session_room <headroom-row>
# CAN THIS SEAT RUN WORK RIGHT NOW, from the five-hour window alone. Exit 0 when
# that window is reported with something left, 1 when it is reported and proven
# spent, and 2 when the report names no five-hour window or no figure for it.
#
# The three answers are kept apart because they are acted on differently: a
# spent window is a wall no worker on that seat can cross until it resets, while
# an unreported one is simply unknown. No verdict is never read as empty here
# either, so only a figure actually read ever says a seat cannot take work.
fm_seat_session_room() {
  local v
  v=$(fm_seat_headroom_field "${1-}" 4) || return 2
  jq -en --arg s "$v" '($s | tonumber) > 0' >/dev/null 2>&1 && return 0
  jq -en --arg s "$v" '($s | tonumber) <= 0' >/dev/null 2>&1 && return 1
  return 2
}

# fm_seat_basis_label <basis>
# The words a message uses for a basis, so no caller invents its own.
fm_seat_basis_label() {
  case "${1-}" in
    week-spare) printf 'weekly spare\n' ;;
    week-left)  printf 'weekly headroom\n' ;;
    week)       printf 'weekly headroom\n' ;;
    account)    printf 'account headroom\n' ;;
    *)          return 1 ;;
  esac
}

# fm_seat_headroom_phrase <headroom-row>
# A seat's headroom in words, with every window named and its reset beside it:
#
#   week 65% left (resets 2026-10-21 06:00Z), 5-hour 11% left (resets 2026-10-16 05:40Z)
#
# A report with no windows falls back to the collapsed account figure, named as
# such rather than printed bare. Returns 1 when the row carries no figure at
# all, which is the case a caller must report as unreadable instead.
fm_seat_headroom_phrase() {
  local row=${1-} week_left week_reset session_left session_reset account out=''
  week_left=$(fm_seat_headroom_field "$row" 1) || week_left=''
  week_reset=$(fm_seat_headroom_field "$row" 3) || week_reset=''
  session_left=$(fm_seat_headroom_field "$row" 4) || session_left=''
  session_reset=$(fm_seat_headroom_field "$row" 5) || session_reset=''
  account=$(fm_seat_headroom_field "$row" 6) || account=''
  if [ -n "$week_left" ]; then
    out="$(fm_quota_window_label "$FM_SEAT_WEEK_WINDOW") $week_left% left"
    ! week_reset=$(fm_seat_reset_phrase "$week_reset") || out="$out (resets $week_reset)"
  fi
  if [ -n "$session_left" ]; then
    [ -z "$out" ] || out="$out, "
    out="$out$(fm_quota_window_label "$FM_SEAT_SESSION_WINDOW") $session_left% left"
    ! session_reset=$(fm_seat_reset_phrase "$session_reset") || out="$out (resets $session_reset)"
  fi
  if [ -z "$out" ]; then
    [ -n "$account" ] || return 1
    out="$account% left across its account windows"
  fi
  printf '%s\n' "$out"
}

# fm_seat_seat_phrase <config-dir>
# One seat's headroom phrase from one read, for a caller holding a profile
# rather than a report. Returns 1 when the seat's quota gave no verdict.
fm_seat_seat_phrase() {
  local out row
  out=$(fm_seat_quota_json "${1-}") || return 1
  row=$(fm_seat_headroom_from "$out") || return 1
  fm_seat_headroom_phrase "$row"
}

# fm_seat_limiting_window_from <quota-json>
# Which of the two windows is the one holding the seat down: the id quota-axi
# itself names as limiting when it names one of these two, and otherwise the
# window with less left. Returns 1 when neither window was reported.
fm_seat_limiting_window_from() {
  local out=${1-} named rows session week
  [ -n "$out" ] || return 1
  named=$(printf '%s\n' "$out" | jq -r --arg provider "${FM_SEAT_PROVIDER:-claude}" "$FM_QUOTA_ROW_JQ"'
    quota_effective(quota_row(.; $provider; (if $provider == "codex" then "codex-home" else "" end)); "default")
    | (.limitingWindowIds // [])[0] // ""
  ' 2>/dev/null) || named=''
  if [ "${FM_SEAT_PROVIDER:-claude}" = codex ]; then
    case "$named" in weekly) named=$FM_SEAT_WEEK_WINDOW ;; session) named=$FM_SEAT_SESSION_WINDOW ;; esac
  fi
  case "$named" in
    "$FM_SEAT_SESSION_WINDOW" | "$FM_SEAT_WEEK_WINDOW")
      printf '%s\n' "$named"
      return 0
      ;;
  esac
  rows=$(fm_seat_windows_from "$out") || return 1
  session=$(fm_seat_window_field "$rows" "$FM_SEAT_SESSION_WINDOW" 2) || session=''
  week=$(fm_seat_window_field "$rows" "$FM_SEAT_WEEK_WINDOW" 2) || week=''
  if [ -n "$session" ] && [ -n "$week" ]; then
    if jq -en --arg s "$session" --arg w "$week" '($w | tonumber) <= ($s | tonumber)' >/dev/null 2>&1; then
      printf '%s\n' "$FM_SEAT_WEEK_WINDOW"
    else
      printf '%s\n' "$FM_SEAT_SESSION_WINDOW"
    fi
    return 0
  fi
  [ -n "$session" ] && { printf '%s\n' "$FM_SEAT_SESSION_WINDOW"; return 0; }
  [ -n "$week" ] && { printf '%s\n' "$FM_SEAT_WEEK_WINDOW"; return 0; }
  return 1
}

# fm_seat_login_renewable_from <quota-json>
# Exit 0 when the report says this profile's session is signed in and only its
# ACCESS TOKEN has lapsed. The one owner of that test, read from the machine-
# readable field rather than from any message, because the same state is
# reported with different error text depending on which route reached it.
fm_seat_login_renewable_from() {
  local out=${1-}
  [ -n "$out" ] || return 1
  printf '%s\n' "$out" | jq -e --arg provider "${FM_SEAT_PROVIDER:-claude}" "$FM_QUOTA_ROW_JQ"'
    quota_row(.; $provider; (if $provider == "codex" then "codex-home" else "" end)) // empty
    | .state.authStatus == "expired_refreshable"
  ' >/dev/null 2>&1
}

# --- depletion ----------------------------------------------------------------
# A seat is DEPLETED when a live read proves it has nothing left to spend: its
# account-level effective percent remaining is zero, or its runway reads
# exhausted now. fm_seat_remaining_from already collapses both to 0, so this is
# the single place that reads that 0 as "a worker launched here cannot run".
#
# Depletion is computed from a fresh read every time and recorded nowhere. That
# is what returns a depleted seat to rotation on its own: once its reset time
# has passed and a read shows headroom it is an ordinary candidate again, with
# nothing to re-add by hand. The quota floor's resting record below is a
# different thing - a configured level well above empty, written and lifted only
# by the watch.

# fm_seat_depleted_from <quota-json>
# Exit 0 when the seat is proven depleted, 1 when it has headroom, and 2 when
# the quota gave no verdict. An absent verdict is never read as depletion: a
# seat whose access token has merely lapsed is signed in, and its quota is
# simply unreadable until a launch renews it.
fm_seat_depleted_from() {
  local out=${1-} remaining
  remaining=$(fm_seat_remaining_from "$out") || return 2
  jq -en --arg r "$remaining" '($r | tonumber) <= 0' >/dev/null 2>&1 && return 0
  return 1
}

# fm_seat_reset_at_from <quota-json>
# The resetsAt stamp of the window holding this seat down, so a refusal can say
# when the seat comes back rather than only that it is empty. Returns 1 when the
# report carries no account-level window, which is what a refusal then says.
fm_seat_reset_at_from() {
  local out=${1-} window rows at
  window=$(fm_seat_limiting_window_from "$out") || return 1
  rows=$(fm_seat_windows_from "$out") || return 1
  at=$(fm_seat_window_field "$rows" "$window" 3) || return 1
  printf '%s\n' "$at"
}

# fm_seat_quota_verdict <config-dir>
# One read of a profile, rendered as `<verdict>\t<percent>\t<resetsAt>`:
#
#   depleted  proven empty; percent is 0 and resetsAt names when it returns
#   headroom  proven to have something left; percent carries it
#   unknown   the read reached no verdict; both fields are empty
#
# Every caller that must not guess branches on this one word, so the switch
# gate, the dispatch gate, and any report can never drift apart on what
# "depleted" means. An absent resetsAt prints empty rather than a guess.
fm_seat_quota_verdict() {
  local dir=${1-} out remaining='' reset='' verdict
  out=$(fm_seat_quota_json "$dir") || { printf 'unknown\t\t\n'; return 0; }
  fm_seat_depleted_from "$out"
  case "$?" in
    0) verdict=depleted ;;
    1) verdict=headroom ;;
    *) printf 'unknown\t\t\n'; return 0 ;;
  esac
  remaining=$(fm_seat_remaining_from "$out") || remaining=''
  reset=$(fm_seat_reset_at_from "$out") || reset=''
  printf '%s\t%s\t%s\n' "$verdict" "$remaining" "$reset"
}

# fm_seat_provider_verdicts
# One row per seat of FM_SEAT_PROVIDER that new work can actually reach, as
# `<name>\t<verdict>\t<percent>\t<resetsAt>`: the active seat first, then every
# named seat automatic rotation may land on. A seat excluded from rotation or
# resting below the floor is left out unless it is the active one, and so is the
# ambient default seat, which rotation never picks. A seat that is not
# launchable at all - no login, or a login that could not be confirmed - is left
# out entirely, because this answers where quota is, not where credentials are.
# A seat whose login probe reached NO verdict is different: it is reported as
# `unknown`, because leaving it out would quietly shrink the list a vendor-wide
# claim is made from.
#
# This is the whole provider picture one dispatch question needs, so a caller
# asking "has this provider anything left anywhere" makes one pass rather than
# its own loop. It reads every listed seat, so call it only once the cheaper
# single-seat read has already come back depleted.
fm_seat_provider_verdicts() {
  local name dir state row active
  active=$(fm_seat_active)
  {
    printf '%s\n' "$active"
    fm_seat_list | grep -vxF -- "$active" || true
  } | while IFS= read -r name; do
    [ -n "$name" ] || continue
    if [ "$name" != "$active" ]; then
      ! fm_seat_auto_excluded "$name" || continue
      ! fm_seat_resting "$name" || continue
    fi
    dir=$(fm_seat_config_dir "$name" 2>/dev/null) || continue
    fm_seat_logged_in "$dir"
    state=$?
    case "$state" in
      0|"$FM_SEAT_LOGIN_EXPIRED_RENEWABLE")
        row=$(fm_seat_quota_verdict "$dir")
        ;;
      2)
        # The probe reached no verdict, so this seat's quota is unknown rather
        # than absent. Leaving it out would let a vendor-wide claim be made on a
        # list that silently shrank, which is exactly how one transient read
        # re-announces a depletion that has not changed.
        row=$'unknown\t\t'
        ;;
      *) continue ;;
    esac
    printf '%s\t%s\n' "$name" "$row"
  done
}

# fm_seat_provider_depletion_summary
# `<seat> until <reset>` for every launchable seat of FM_SEAT_PROVIDER, joined
# with commas, printed only when EVERY one of them is proven out of quota.
# A seat whose report names no reset time says so rather than inventing one.
#
# Three outcomes, because "the whole vendor is empty" is a claim about proven
# readings and the two ways of not proving it need different answers:
#
#   0  every seat proven out of quota; the summary is on stdout
#   1  some seat is proven to have headroom, so the vendor is demonstrably not
#      empty
#   2  no seat proved headroom but at least one gave no verdict, so nothing is
#      proven either way
#
# A caller must not treat 2 as either answer. Reporting on it would let one
# transient unreadable read re-announce a depletion that has not changed, and
# acting on it would hold work on no evidence.
fm_seat_provider_depletion_summary() {
  local rows name verdict reset summary='' undecided=0
  rows=$(fm_seat_provider_verdicts) || return 1
  [ -n "$rows" ] || return 1
  while IFS=$'\t' read -r name verdict _ reset; do
    [ -n "$name" ] || continue
    case "$verdict" in
      depleted) ;;
      unknown) undecided=1; continue ;;
      *) return 1 ;;
    esac
    if [ -n "$reset" ]; then
      summary="$summary${summary:+, }$name until $reset"
    else
      summary="$summary${summary:+, }$name (no reset time reported)"
    fi
  done <<< "$rows"
  [ "$undecided" -eq 0 ] || return 2
  [ -n "$summary" ] || return 1
  printf '%s\n' "$summary"
}

# fm_seat_headroom_best
# The seat of FM_SEAT_PROVIDER with the most PROVEN headroom, as
# `<seat> <percent>`, or 1 when no seat has a reading that proves any. A seat
# whose quota gave no verdict never wins: this answers where work can be sent
# with evidence, and an unreadable seat is not evidence.
fm_seat_headroom_best() {
  local rows name verdict pct best_name='' best_pct=''
  rows=$(fm_seat_provider_verdicts) || return 1
  while IFS=$'\t' read -r name verdict pct _; do
    [ "$verdict" = headroom ] || continue
    if [ -z "$best_pct" ] || jq -en --arg a "$pct" --arg b "$best_pct" \
      '($a | tonumber) > ($b | tonumber)' >/dev/null 2>&1; then
      best_name=$name
      best_pct=$pct
    fi
  done <<< "$rows"
  [ -n "$best_name" ] || return 1
  printf '%s %s\n' "$best_name" "$best_pct"
}

# fm_seat_alternative_headroom
# Where ANOTHER vendor's new work would run, as `<provider> <seat> <percent>
# <active|switch>`, or 1 when this home uses no other vendor and none of their
# reachable seats has a reading that proves headroom. A vendor's active seat is
# named whenever that seat has headroom, because that is where its new work
# launches; otherwise its best rotation seat is named with `switch`, since work
# only gets there once that vendor is switched to it. It exists so a
# vendor-wide refusal can name where the work goes instead of only where it
# cannot go, which is the whole difference between a refusal someone has to
# explain and one that routes itself.
#
# The other vendors are tried in a fixed order and the first with proven
# headroom answers, so the sentence is stable rather than racing two reads. A
# home that uses only Claude and Codex reads exactly the one other vendor it
# always read; Grok joins the search only on a home that actually has Grok.
fm_seat_alternative_headroom() {
  local provider other best active verdict pct
  provider=$(fm_seat_provider) || return 1
  for other in claude codex grok; do
    [ "$other" != "$provider" ] || continue
    # The other vendor is named for the duration of these calls only, as a
    # command-prefix assignment: it reaches each helper's own child processes
    # and is restored the moment the call returns, so nothing after this sees it.
    FM_SEAT_PROVIDER=$other fm_seat_provider_in_use || continue
    active=$(FM_SEAT_PROVIDER=$other fm_seat_active)
    IFS=$'\t' read -r verdict pct _ <<< "$(FM_SEAT_PROVIDER=$other fm_seat_quota_verdict \
      "$(FM_SEAT_PROVIDER=$other fm_seat_config_dir "$active")")"
    if [ "$verdict" = headroom ]; then
      printf '%s %s %s active\n' "$other" "$active" "$pct"
      return 0
    fi
    if best=$(FM_SEAT_PROVIDER=$other fm_seat_headroom_best); then
      printf '%s %s switch\n' "$other" "$best"
      return 0
    fi
  done
  return 1
}

# fm_seat_extra_usage_covers_from <quota-json>
# Exit 0 when a configured `allow <usd>` extra-usage policy still covers this
# seat, so an empty plan quota does not stop new work on it.
#
# This is the one owner of that deferral. docs/configuration.md promises that
# `allow <usd>` keeps dispatching once the plan quota is gone and the recorded
# spend is under the cap, so every gate that would otherwise refuse an empty
# seat asks here first and they cannot drift apart. The policy reader is already
# Claude-only, which is what keeps this from ever covering a Codex seat.
fm_seat_extra_usage_covers_from() {
  local out=${1-} policy decision
  policy=$(fm_seat_extra_usage_policy) || return 1
  case "$policy" in allow\ *) ;; *) return 1 ;; esac
  decision=$(fm_seat_dispatch_from "$out" "$policy")
  case "$decision" in 'allow extra-usage-under-cap'*) return 0 ;; esac
  return 1
}

# fm_seat_extra_usage_covers <config-dir>
# The same question against a seat's own profile, for a caller holding a
# directory rather than a report it has already read.
fm_seat_extra_usage_covers() {
  local out
  out=$(fm_seat_quota_json "${1-}") || return 1
  fm_seat_extra_usage_covers_from "$out"
}

# fm_seat_dry <config-dir>
# Exit 0 when this seat has nothing left to start new work on: its plan quota is
# proven empty AND no paid extra-usage policy still covers it. Exit 1 otherwise,
# including when the quota gave no verdict, because an unreadable seat is not
# evidence of an empty one.
#
# "Depleted" and "dry" are deliberately different questions: the first is about
# the plan quota alone, and the second is the dispatch question every gate
# actually asks.
fm_seat_dry() {
  local dir=${1-} out
  out=$(fm_seat_quota_json "$dir") || return 1
  fm_seat_depleted_from "$out" || return 1
  ! fm_seat_extra_usage_covers_from "$out"
}

# fm_seat_dry_notice <provider> <summary> [<alt-line>]
# The one sentence the watch and the spawn gate both use to say that a whole
# vendor is out of quota, so the same fact never reaches the fleet in two
# different wordings. <summary> is fm_seat_provider_depletion_summary's list of
# seats and resets; <alt-line> is fm_seat_alternative_headroom's output, or
# empty when nothing else has proven headroom.
fm_seat_dry_notice() {
  local provider=${1-} summary=${2-} alt=${3-} label alt_provider alt_seat alt_pct alt_how alt_label
  label=$(fm_seat_provider_label "$provider")
  if [ -z "$alt" ]; then
    printf 'all %s seats are out of quota (%s); no seat on the other vendor has readable headroom either, so new work waits for the first reset\n' \
      "$label" "$summary"
    return 0
  fi
  read -r alt_provider alt_seat alt_pct alt_how <<< "$alt"
  alt_label=$(fm_seat_provider_label "$alt_provider")
  if [ "$alt_how" = active ]; then
    printf 'all %s seats are out of quota (%s); new work routes to %s seat %s, which has %s%% left\n' \
      "$label" "$summary" "$alt_label" "$alt_seat" "$alt_pct"
  else
    printf 'all %s seats are out of quota (%s); new work routes to %s once it moves to seat %s, which has %s%% left: run bin/fm-seat.sh --provider %s switch %s\n' \
      "$label" "$summary" "$alt_label" "$alt_seat" "$alt_pct" "$alt_provider" "$alt_seat"
  fi
}

# fm_seat_dry_announce <state-dir> <provider> <notice>
# Exit 0 when this exact notice has not been announced yet, recording it so the
# next caller stays quiet; exit 1 when it is already the standing notice.
#
# The watch pass and the spawn gate share this one record per vendor, which is
# what makes a depletion reach the captain once rather than once per channel.
# Keying on the notice text itself means a reset moving, a seat draining, or the
# routing changing all speak again, while nothing changing stays silent.
fm_seat_dry_announce() {
  local state=${1-} provider=${2-} notice=${3-} marker previous=''
  marker="$state/.$provider-seat-dry"
  [ ! -f "$marker" ] || previous=$(cat "$marker" 2>/dev/null || true)
  [ "$previous" != "$notice" ] || return 1
  mkdir -p "$state" 2>/dev/null || true
  printf '%s\n' "$notice" > "$marker" 2>/dev/null || true
  return 0
}

# fm_seat_dry_clear <state-dir> <provider>
# Forget the standing notice, so the next depletion announces itself rather than
# being silenced by a stale record.
fm_seat_dry_clear() {
  rm -f "${1-}/.${2-}-seat-dry" 2>/dev/null || true
}

# --- the resting record -------------------------------------------------------
# config/claude-seat-resting, written only by the watch pass and by
# `bin/fm-seat.sh resting wake <name>`. It is CONFIG rather than state for one
# reason: a local secondmate home's own rotation must skip a seat the primary's
# watch rested, and inherited config is the only thing that crosses homes.
# Schema 1:
#   { schemaVersion, updatedAt,
#     seats: { "<name>": { since, account, limitingWindow, provisional,
#                          expectedBack, lastRead, unreadableSince,
#                          windows: { "<id>": { remaining, resetsAt,
#                                               windowSeconds } } } } }
# Absent means nothing is resting, which is also what an unreadable or foreign
# file reads as: a torn record must not strand every seat out of rotation.

# fm_seat_resting_record
# The whole document, always valid JSON.
fm_seat_resting_record() {
  local path="$CONFIG/${FM_SEAT_PROVIDER:-claude}-seat-resting"
  if [ -f "$path" ] && jq -e 'type == "object" and (.seats | type) == "object"' \
    "$path" >/dev/null 2>&1; then
    cat "$path"
    return 0
  fi
  printf '{"schemaVersion":1,"seats":{}}\n'
}

# fm_seat_resting_entry <name>
# One seat's entry, including one back provisionally, or 1 when the record holds
# none. With no floor configured every seat reads as having none, so a stale or
# hand-placed record can never withhold a seat while the feature is off.
fm_seat_resting_entry() {
  local name=${1-} entry
  [ -n "$name" ] || return 1
  fm_seat_floor >/dev/null || return 1
  entry=$(fm_seat_resting_record | jq -c --arg n "$name" '.seats[$n] // empty' 2>/dev/null) || return 1
  [ -n "$entry" ] || return 1
  printf '%s\n' "$entry"
}

# fm_seat_resting <name>
# True when the floor is holding this seat out of automatic rotation. The one
# owner of that question, so the candidate filter, the listing, the status
# report, and the board can never disagree.
#
# A seat back PROVISIONALLY still has an entry but is not resting: it is a
# candidate again, and only the next readable reading clears or re-rests it.
#
# Like the manual exclusion, it is deliberately NOT consulted by
# `switch <name>`: resting withholds a seat from the automatic paths only.
fm_seat_resting() {
  local entry
  entry=$(fm_seat_resting_entry "${1-}" 2>/dev/null) || return 1
  printf '%s\n' "$entry" | jq -e '(.provisional // false) | not' >/dev/null 2>&1
}

# fm_seat_resting_write <record-json>
# Publish a whole record atomically, or remove the file when no seat is resting,
# so "nothing is resting" is the absent file rather than an empty one that reads
# the same but looks configured.
fm_seat_resting_write() {
  local record=${1-} tmp
  printf '%s\n' "$record" | jq -e . >/dev/null 2>&1 || return 1
  mkdir -p "$CONFIG" 2>/dev/null || return 1
  if printf '%s\n' "$record" | jq -e '(.seats | length) == 0' >/dev/null 2>&1; then
    rm -f "$CONFIG/${FM_SEAT_PROVIDER:-claude}-seat-resting" || return 1
    return 0
  fi
  tmp=$(umask 077; mktemp "$CONFIG/.${FM_SEAT_PROVIDER:-claude}-seat-resting.XXXXXX" 2>/dev/null) || return 1
  printf '%s\n' "$record" | jq -S . > "$tmp" 2>/dev/null || { rm -f -- "$tmp"; return 1; }
  mv -f -- "$tmp" "$CONFIG/${FM_SEAT_PROVIDER:-claude}-seat-resting" || { rm -f -- "$tmp"; return 1; }
}

# --- the session share --------------------------------------------------------
# How many weekly percentage points one WHOLE session window costs. quota-axi
# exposes no absolute budget, only a percentage per window, so the ratio can
# only be measured from co-movement: inside one session window on one account,
# every point the session spends also moves the week.
#
# The samples are STATE, not config: only the home running the watch measures
# and only it wakes seats, so a secondmate never needs them.
# state/claude-seat-session-share.json, schema 1:
#   { schemaVersion,
#     accounts: { "<email>": { open: { sessionResetsAt, weekResetsAt,
#                                      firstSessionUsed, firstWeekUsed,
#                                      lastSessionUsed, lastWeekUsed },
#                              samples: [ ... ], updatedAt } } }

# fm_seat_session_share_file
# Where the samples live, or 1 when this caller has no state directory, which
# makes every share assumed rather than measured.
fm_seat_session_share_file() {
  [ -n "${STATE:-}" ] || return 1
  printf '%s\n' "$STATE/${FM_SEAT_PROVIDER:-claude}-seat-session-share.json"
}

# fm_seat_session_share_doc
# The whole samples document, always valid JSON.
fm_seat_session_share_doc() {
  local path
  if path=$(fm_seat_session_share_file) && [ -f "$path" ] &&
    jq -e 'type == "object" and (.accounts | type) == "object"' "$path" >/dev/null 2>&1; then
    cat "$path"
    return 0
  fi
  printf '{"schemaVersion":1,"accounts":{}}\n'
}

# fm_seat_session_share_value [<account>]
# The share to use for one account, as `percent<TAB>source<TAB>samples`, where
# source is `measured` or `assumed`. Two samples are required before a measured
# figure is trusted; with one, the larger of it and the assumed share is used
# and the source still reads assumed. The maximum sample is taken rather than
# the mean, because over-estimating the share only keeps a seat resting longer
# while under-estimating it wakes a seat whose week cannot carry a session.
#
# With no account named, every account's samples count, which gives the most
# conservative figure this machine has evidence for. That is what the settings
# surface and the board report, because neither is asking about one account.
fm_seat_session_share_value() {
  local account=${1-} assumed samples count value source
  assumed=$(fm_seat_session_share_setting)
  samples=$(fm_seat_session_share_doc | jq -c --arg a "$account" '
    if $a == "" then [.accounts[]?.samples[]?] else (.accounts[$a].samples // []) end
  ' 2>/dev/null) || samples='[]'
  [ -n "$samples" ] || samples='[]'
  count=$(printf '%s' "$samples" | jq -r 'length' 2>/dev/null) || count=0
  case "$count" in ''|*[!0-9]*) count=0 ;; esac
  if [ "$count" -ge 2 ]; then
    value=$(printf '%s' "$samples" | jq -r 'max | tostring')
    source=measured
  else
    value=$(printf '%s' "$samples" |
      jq -r --arg d "$assumed" '([(($d | tonumber))] + .) | max | tostring')
    source=assumed
  fi
  printf '%s\t%s\t%s\n' "$value" "$source" "$count"
}

# fm_seat_session_share_observe <account> <session-left> <session-resets> <week-left> <week-resets>
# Record one reading toward the measurement. A sample is produced only when the
# session window has ROLLED while the week's has not, and only when the closed
# window spent at least 20 points, so integer rounding can move the result by at
# most about five points. A week that resets inside an open session restarts
# that session's measurement, since its week figures no longer share a baseline.
# Reset detection is by the reading itself, never by a clock. Silent and best-effort: a home with no state directory simply never
# measures.
fm_seat_session_share_observe() {
  local account=${1-} s_left=${2-} s_reset=${3-} w_left=${4-} w_reset=${5-} path doc tmp
  path=$(fm_seat_session_share_file) || return 0
  [ -n "$account" ] && [ -n "$s_reset" ] && [ -n "$w_reset" ] || return 0
  local LC_ALL=C
  [[ "$s_left" =~ ^[0-9]+(\.[0-9]+)?$ ]] || return 0
  [[ "$w_left" =~ ^[0-9]+(\.[0-9]+)?$ ]] || return 0
  doc=$(fm_seat_session_share_doc | jq -c \
    --arg a "$account" --arg sr "$s_reset" --arg wr "$w_reset" \
    --arg sl "$s_left" --arg wl "$w_left" --argjson now "$(date +%s)" '
    def ceil_: if . == floor then . else floor + 1 end;
    (100 - ($sl | tonumber)) as $su |
    (100 - ($wl | tonumber)) as $wu |
    (.accounts[$a] // null) as $cur |
    ($cur.open // null) as $open |
    {sessionResetsAt: $sr, weekResetsAt: $wr,
     firstSessionUsed: $su, firstWeekUsed: $wu,
     lastSessionUsed: $su, lastWeekUsed: $wu} as $fresh |
    if $open == null or $open.sessionResetsAt != $sr then
      (if $open != null and $open.weekResetsAt == $wr
          and ($open.lastSessionUsed - $open.firstSessionUsed) >= 20
       then ((100 * ($open.lastWeekUsed - $open.firstWeekUsed)
              / ($open.lastSessionUsed - $open.firstSessionUsed)) | ceil_)
       else 0 end) as $sample |
      .accounts[$a] = {
        open: $fresh,
        samples: ((($cur.samples // []) + (if $sample >= 1 then [$sample] else [] end)) | .[-5:]),
        updatedAt: $now}
    elif $open.weekResetsAt != $wr then
      .accounts[$a] = ($cur | .open = $fresh | .updatedAt = $now)
    else
      .accounts[$a] = ($cur
        | .open.lastSessionUsed = $su
        | .open.lastWeekUsed = $wu
        | .updatedAt = $now)
    end' 2>/dev/null) || return 0
  [ -n "$doc" ] || return 0
  mkdir -p "$STATE" 2>/dev/null || return 0
  tmp=$(umask 077; mktemp "$STATE/.${FM_SEAT_PROVIDER:-claude}-seat-session-share.XXXXXX" 2>/dev/null) || return 0
  printf '%s\n' "$doc" > "$tmp" 2>/dev/null || { rm -f -- "$tmp"; return 0; }
  mv -f -- "$tmp" "$path" 2>/dev/null || rm -f -- "$tmp"
  return 0
}

# fm_seat_dispatch_decision [profile-dir]
# The dispatch gate, printed as one line: `allow <reason>` or `hold <reason>`.
#
# What this can and cannot do is worth being exact about. Firstmate controls
# which seat a NEW worker starts on and whether new Claude work is dispatched at
# all. It cannot stop a worker already running from drawing extra usage
# mid-task; only the organisation's Claude admin setting can do that. So a
# `stop` policy means stop STARTING new work, never a guarantee of zero spend.
#
# With no policy configured this returns `allow policy-unset` without reading
# any quota at all, so an unconfigured home pays nothing for the feature.
#
# The quota floor layers one branch onto the `stop` policy and nothing onto
# `allow <usd>`: with a floor set, `stop` holds once the active seat is at or
# below it rather than waiting for the plan quota to reach nothing.
# An explicit profile applies the same policy to a pipeline override; omitting
# it keeps every worker call on the active seat's resolved profile.
# Shared cache mechanics and the conservative last-good predicate
# are owned by bin/fm-seat-quota-cache.py; public quota JSON remains untouched.
# The optional ` | ...` suffix carries provenance without changing reason tokens.
fm_seat_dispatch_decision() {
  local policy profile evidence note decision bound floor provider
  profile=${1-$(fm_seat_spawn_config_dir)}
  # FM_SEAT_PROVIDER reaches this shell as a plain or local assignment on several
  # call paths, so it does not survive into a child process. Pass the resolved
  # provider explicitly rather than letting the helper default to claude.
  provider=$(fm_seat_provider) || { printf 'hold quota-unreadable\n'; return 0; }
  policy=$(fm_seat_extra_usage_policy) || { printf 'allow policy-unset\n'; return 0; }
  # Past the policy check, this gate is about to read quota, so a shell that
  # can find the tool records where for the launches that cannot. An
  # unconfigured home returns above and still pays nothing for the feature.
  fm_seat_quota_tool_record
  bound=$(fm_seat_read_bound) || { printf 'hold quota-unreadable\n'; return 0; }
  floor=$(fm_seat_floor) || floor=0
  evidence=$(python3 "${BASH_SOURCE[0]%/*}/fm-seat-quota-cache.py" "$profile" "$bound" "$floor" "$policy" "$provider" \
    "$(fm_seat_profile_plan "$profile")") || {
    printf 'hold quota-unreadable | source=hold cache-helper-unavailable\n'
    return 0
  }
  note=$(printf '%s\n' "$evidence" | jq -r '.note')
  decision=$(fm_seat_dispatch_from "$(printf '%s\n' "$evidence" | jq -c '.report')" "$policy")
  printf '%s | %s\n' "$decision" "$note"
}

# fm_seat_dispatch_read_failed <decision-line>
# Exit 0 only for a quota-unreadable hold whose quota this process tried to read
# live and could not, as opposed to one held before any read was attempted.
fm_seat_dispatch_read_failed() {
  case "${1-}" in
    'hold quota-unreadable | source=live-or-hold '*' failure=live') return 0 ;;
  esac
  return 1
}

# Apply the existing launch policy to selected evidence, independently of cache I/O.
fm_seat_dispatch_from() {
  local policy=$2 cap out=$1 remaining spent floor
  remaining=$(fm_seat_remaining_from "$out") || {
    # A lapsed token reads no quota until a launch renews it, so holding on it
    # would hold every spawn for good. The field is the one fm_seat_logged_in
    # reads for the same state.
    if printf '%s\n' "$out" | jq -e --arg provider "${FM_SEAT_PROVIDER:-claude}" "$FM_QUOTA_ROW_JQ"'
      quota_row(.; $provider; (if $provider == "codex" then "codex-home" else "" end)) // empty
      | .state.authStatus == "expired_refreshable"
    ' >/dev/null 2>&1; then
      printf 'allow login-renewable\n'
    else
      printf 'hold quota-unreadable\n'
    fi
    return 0
  }
  # With a floor configured, the `stop` policy holds at the floor rather than at
  # nothing left. The floor is the operator's own definition of "effectively
  # empty", and an active seat sitting below it with nowhere to go would
  # otherwise keep starting workers until it reached zero and then hold anyway,
  # spending the last few percent that interactive use needs.
  if [ "$policy" = stop ] && floor=$(fm_seat_floor) &&
    jq -en --arg r "$remaining" --arg f "$floor" \
      '($r | tonumber) <= ($f | tonumber)' >/dev/null 2>&1; then
    printf 'hold floor-stop %s %s\n' "$remaining" "$floor"
    return 0
  fi
  # Plan quota still left means no extra usage is in play, whatever the policy
  # says: the gate exists to guard paid overflow, not to ration the plan.
  if jq -en --arg r "$remaining" '($r | tonumber) > 0' >/dev/null 2>&1; then
    printf 'allow plan-quota-remaining %s\n' "$remaining"
    return 0
  fi
  case "$policy" in
    stop)
      printf 'hold extra-usage-stop\n'
      return 0
      ;;
  esac
  cap=${policy#allow }
  spent=$(fm_seat_extra_spent_from "$out") || {
    printf 'hold extra-usage-spend-unreadable %s\n' "$cap"
    return 0
  }
  if jq -en --arg s "$spent" --arg c "$cap" '($s | tonumber) < ($c | tonumber)' >/dev/null 2>&1; then
    printf 'allow extra-usage-under-cap %s %s\n' "$spent" "$cap"
    return 0
  fi
  printf 'hold extra-usage-cap %s %s\n' "$spent" "$cap"
}

# fm_seat_dispatch_reason <decision-line> [seat-label] [launch-noun]
# The operator-facing reason for one fm_seat_dispatch_decision line, the single
# place its wording lives. Exit 0 for an allow and 1 for a hold, so the spawn
# gate and `bin/fm-seat.sh status` both render and branch on the same text.
# The labels default to the active seat and a worker; a pipeline launch names
# its selected seat and itself instead.
fm_seat_dispatch_reason() {
  local verb reason a b seat=${2:-the active Claude seat} who=${3:-worker}
  local line=${1-} provenance=''
  case "$line" in *' | '*) provenance=${line#* | }; line=${line%% | *} ;; esac
  read -r verb reason a b <<< "$line"
  if [ "$verb" = allow ]; then
    case "$reason" in
      policy-unset)
        printf 'no extra-usage policy is configured, so no quota is read and nothing holds\n' ;;
      plan-quota-remaining)
        printf '%s still has %s%% of its plan quota left\n' "$seat" "$a" ;;
      extra-usage-under-cap)
        printf '$%s of extra usage spent on %s, under the $%s cap\n' "$a" "$seat" "$b" ;;
      login-renewable)
        printf '%s access token has lapsed, so its quota cannot be read until this launch renews it\n' "$seat" ;;
      *)
        printf 'the extra-usage policy allows new Claude dispatch\n' ;;
    esac
    [ -z "$provenance" ] || printf 'quota evidence: %s\n' "$provenance"
    return 0
  fi
  case "$reason" in
    quota-unreadable)
      printf '%s quota could not be read, so whether this %s would run on paid extra usage is unknown, and the policy makes no guess\n' "$seat" "$who" ;;
    extra-usage-stop)
      printf '%s has no plan quota left and the extra-usage policy is stop, so no new Claude %s is started on paid extra usage\n' "$seat" "$who" ;;
    floor-stop)
      printf '%s is at %s%% left, at or below the %s%% quota floor, and the extra-usage policy is stop, so no new Claude %s is started on what is left of it\n' "$seat" "$a" "$b" "$who" ;;
    extra-usage-spend-unreadable)
      printf '%s has no plan quota left and its extra-usage spend could not be read, so it cannot be compared against the $%s cap\n' "$seat" "$a" ;;
    extra-usage-cap)
      printf '$%s of extra usage is already spent on %s, at or over the $%s cap\n' "$a" "$seat" "$b" ;;
    *)
      printf 'the extra-usage policy holds new Claude dispatch\n' ;;
  esac
  printf 'this holds only work not yet started; a %s already running keeps its own seat and can still draw extra usage mid-task\n' "$who"
  [ -z "$provenance" ] || printf 'quota evidence: %s\n' "$provenance"
  return 1
}
