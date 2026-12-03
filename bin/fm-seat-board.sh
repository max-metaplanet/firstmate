#!/usr/bin/env bash
# A very lightweight, read-only local web page showing quota-axi's report for
# every Claude, Codex and Grok seat: bin/fm-seat.sh manages which seat NEW
# workers launch on, and this script just displays what quota-axi says every
# seat has left.
#
# Usage:
#   fm-seat-board.sh [serve] [--port <n>]
#   fm-seat-board.sh render
#   fm-seat-board.sh json [--cached-only]
#
# serve   Default action. Regenerates the page into a scratch directory, at
#         most once every FM_SEAT_BOARD_CACHE_SECONDS (60), and serves it on
#         127.0.0.1 only, through bin/fm-seat-board-server.py, until Ctrl-C.
#         Prints the URL to open on start, including the per-run path token
#         that server requires. The port defaults to 4405; --port 0 takes a
#         free port from the kernel and names it in that printed URL.
# render  Prints one generated page to stdout and exits, using the same
#         per-seat cache. Used by the test suite and for a one-shot look
#         without starting a server.
# json    Prints the same reading as one JSON object instead of a page, for a
#         reader that is not a browser. Schema 1:
#           { schemaVersion, generatedAt, cacheSeconds, activeSeat, liveSeat,
#             pipeline: { seat, profile, override, profileRecorded, blockedReason,
#                         liveAgents: [{ seat, profile, override, pid, started }] },
#             floor: null | { removeAt, readdAt, dwellSeconds,
#                             sessionShare: { percent, source, samples } },
#             providers: { claude: { activeSeat, liveSeat, floor, spareLeader },
#                          codex: { activeSeat, liveSeat, floor, spareLeader },
#                          grok:  { activeSeat, liveSeat, floor, spareLeader } },
#             seats: [ { provider, name, configDir, active, autoExcluded, cacheFile,
#                        hasData, ageSeconds, account, attention, renewal,
#                        exclusion: { manual, resting: null | {
#                          limitingWindow, remaining, since, resetsAt,
#                          expectedBack, provisional, unreadableSince } },
#                        windows: [ { id, label, percentRemaining, resetsAt } ],
#                        extraUsage } ] }
#         The legacy top-level activeSeat, liveSeat, floor and pipeline describe
#         Claude; providers and each seat's provider disambiguate matching names.
#         Codex and Grok appear only when fm_seat_provider_in_use; otherwise
#         that provider's entry is null and none of its quota is read.
#         A Grok seat's renewal projection carries supported:false, because this
#         fleet has no guarded Grok renewal; only a personal sign-in restores it.
#         renewal is the read-only fm_seat_renewal_from projection, including history and action
#         commands for the operator to run; polling never executes these commands.
#         autoExcluded is true when an automatic switch may not land on that
#         seat for EITHER reason, which is the question every reader of it asks;
#         `exclusion` is what says which reason, so a seat held out by hand is
#         never shown as one the quota floor rested. `floor` is null when no
#         quota floor is configured, which is the default.
#         ageSeconds is the age of that seat's own cache file, so a reader can
#         say how old each figure is instead of implying every one is current;
#         it is null when no cache file can be read. hasData false means no
#         report was obtained at all, and every absent figure is null rather
#         than 0, so "unknown" can never be read as "nothing left". liveSeat
#         names the seat of the CLAUDE_CONFIG_DIR this process itself received,
#         through fm_seat_name_of_profile, so a caller does not re-derive it.
#         --cached-only reads only existing cache files and never shells out to
#         quota-axi, so a caller on a fast cadence cannot poll the endpoint.
#
# The page shows, per seat (the default login plus every named seat from
# bin/fm-seat.sh's own listing): the account email, each quota window's
# percent LEFT and reset time, extra-usage spend against its cap, any
# attention line quota-axi reports (not logged in, rate limited, ...) shown
# as-is, which seat is active for new workers, and whether an automatic switch
# may land on that seat - held out by hand, resting below the quota floor with
# the window holding it down and when it is expected back, or in rotation.
#
# Read-only: this script never switches, arms, or edits any seat setting. It
# only reads. Every quota read goes through bin/fm-seat-lib.sh's own
# fm_seat_quota_json, which passes --no-credential-refresh and never
# --allow-keychain-prompt, exactly as every other seat probe in this repo.
#
# Not reachable from a web page: bin/fm-seat-board-server.py is the only thing
# here that serves the page, and its header owns the DNS-rebinding defence
# (Host check and per-run path token).
#
# Caching: the Claude quota endpoint rate-limits frequent polling, so each
# seat's quota-axi report is cached for FM_SEAT_BOARD_CACHE_SECONDS (default
# 60) under FM_SEAT_BOARD_CACHE_DIR (default ~/.cache/fm-seat-board). A page
# reload just re-reads that cache; only the background regeneration loop in
# `serve`, or a `render` call after the cache has expired, ever shells out to
# quota-axi again. No token or credential is ever read or printed here; only
# what quota-axi's own --full --json report already exposes as non-secret.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
# shellcheck disable=SC2034  # read by the sourced fm-seat-lib.sh functions
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
# shellcheck disable=SC2034  # read by the sourced fm-seat-lib.sh functions
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-seat-lib.sh
. "$SCRIPT_DIR/fm-seat-lib.sh"
# shellcheck source=bin/fm-seat-renew-lib.sh
. "$SCRIPT_DIR/fm-seat-renew-lib.sh"
# shellcheck source=bin/fm-quota-axi-lib.sh
. "$SCRIPT_DIR/fm-quota-axi-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"

FM_SEAT_BOARD_PORT_DEFAULT=4405
FM_SEAT_BOARD_CACHE_SECONDS=${FM_SEAT_BOARD_CACHE_SECONDS:-60}
FM_SEAT_BOARD_CACHE_DIR=${FM_SEAT_BOARD_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/fm-seat-board}

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "${BASH_SOURCE[0]}"
  exit 2
}
die() { printf 'error: %s\n' "$1" >&2; exit 1; }

# html_escape <text>
html_escape() {
  local s=$1
  # Quoted replacements: bash 5.2+ patsub_replacement treats a bare & as the match.
  s=${s//&/'&amp;'}
  s=${s//</'&lt;'}
  s=${s//>/'&gt;'}
  s=${s//\"/'&quot;'}
  printf '%s' "$s"
}

# cache_key <config-dir>
# A filesystem-safe cache filename for one seat's resolved config directory.
cache_key() {
  printf '%s' "$1" | tr -c 'A-Za-z0-9_-' '_'
}

# file_age_seconds <path>
# Seconds since <path> was last written, or empty when it cannot be read.
file_age_seconds() {
  local path=$1 mtime now
  mtime=$(stat -f '%m' "$path" 2>/dev/null) || mtime=$(stat -c '%Y' "$path" 2>/dev/null) || return 1
  now=$(date +%s)
  printf '%s\n' "$((now - mtime))"
}

# seat_cache_file <config-dir>
# The cache file one seat's report is stored in. Keyed by provider and resolved
# config directory rather than the seat name, so two homes whose same-named seats point
# at different profiles never share a cached report.
seat_cache_file() {
  local prefix=
  [ "${FM_SEAT_PROVIDER:-claude}" = claude ] || prefix="${FM_SEAT_PROVIDER}-"
  printf '%s\n' "$FM_SEAT_BOARD_CACHE_DIR/${prefix}$(cache_key "${1:-default}").json"
}

# seat_quota_cached <config-dir> [cached-only]
# This seat's quota-axi --full --json report, read at most once every
# FM_SEAT_BOARD_CACHE_SECONDS. Prints the cached or freshly read report, or
# nothing when neither a fresh read nor a usable cache file exists.
#
# With a non-empty <cached-only>, an expired or absent cache is reported as no
# data instead of being refilled: the read makes no quota-axi call at all. That
# is what lets a caller poll far more often than the endpoint tolerates.
seat_quota_cached() {
  local dir=$1 cached_only=${2-} cache_file age out tmp
  (umask 077 && mkdir -p "$FM_SEAT_BOARD_CACHE_DIR") 2>/dev/null || true
  chmod 700 "$FM_SEAT_BOARD_CACHE_DIR" 2>/dev/null || true
  cache_file=$(seat_cache_file "$dir")
  if [ -n "$cached_only" ]; then
    seat_cache_read "$cache_file"
    return 0
  fi
  if [ -f "$cache_file" ]; then
    age=$(file_age_seconds "$cache_file") || age=$((FM_SEAT_BOARD_CACHE_SECONDS + 1))
    if [ "$age" -lt "$FM_SEAT_BOARD_CACHE_SECONDS" ] && seat_cache_read "$cache_file"; then
      return 0
    fi
  fi
  if out=$(fm_seat_quota_json "$dir"); then
    if tmp=$(mktemp "$cache_file.XXXXXX" 2>/dev/null); then
      { printf '%s' "$out" > "$tmp" && mv "$tmp" "$cache_file"; } 2>/dev/null || rm -f "$tmp"
    fi
    printf '%s' "$out"
    return 0
  fi
  seat_cache_read "$cache_file"
}

# seat_cache_read <cache-file>
# Print a cache file only when it holds a whole JSON document, so a torn or
# foreign file reads as no data rather than as a seat with no login.
seat_cache_read() {
  [ -f "$1" ] && jq -e . "$1" >/dev/null 2>&1 && cat "$1"
}

# seat_resting_line <seat-name>
# One sentence saying why the quota floor is resting a seat and when it is
# expected back, or that it is back provisionally, or 1 when it has no entry.
seat_resting_line() {
  local entry
  entry=$(fm_seat_resting_entry "${1-}") || return 1
  printf '%s' "$entry" | jq -r '
    (.limitingWindow // "?") as $w |
    if .provisional then
      "in rotation provisionally: it rested at " + $w + " "
      + ((.windows[$w].remaining // "?") | tostring)
      + "% left, its access token lapsed while it rested, and the reset it was waiting for has passed, so the next launch there reads it again"
    else
      "resting: " + $w + " " + ((.windows[$w].remaining // "?") | tostring)
      + "% left, at or below the quota floor, expected back "
      + (.expectedBack // "unknown")
    end
    + (if (.unreadableSince // null) == null then ""
       else " (its quota has been unreadable since " + ((.unreadableSince) | tostring) + ")" end)
  ' 2>/dev/null
}

# floor_footer_html
# The floor's own settings under the seats, so the page says what resting means
# here rather than leaving the reader to guess the figures.
floor_footer_html() {
  local floor percent source samples
  floor=$(fm_seat_floor) || {
    printf '<p class="floor">no quota floor is configured, so no seat is ever rested out of automatic rotation</p>\n'
    return 0
  }
  IFS=$'\t' read -r percent source samples < <(fm_seat_session_share_value '')
  printf '<p class="floor">quota floor: rest at or below %s%% left, back only above %s%% on both windows after %ss, and only when the week can still absorb a whole session (%s%% of a week, %s, %s sample(s))</p>\n' \
    "$(html_escape "$floor")" "$(html_escape "$(fm_seat_floor_readd)")" \
    "$(html_escape "$(fm_seat_floor_dwell)")" "$(html_escape "$percent")" \
    "$(html_escape "$source")" "$(html_escape "$samples")"
}

board_css() {
  cat <<'CSS'
body { font-family: -apple-system, system-ui, sans-serif; margin: 2rem; color: #1a1a1a; }
h1 { font-size: 1.4rem; }
.generated { color: #666; font-size: 0.85rem; }
section.seat { border: 1px solid #ccc; border-radius: 6px; padding: 0.75rem 1rem; margin-bottom: 1rem; }
section.seat h2 { font-size: 1.05rem; margin: 0 0 0.35rem; }
.active { color: #0a7a2f; font-weight: bold; font-size: 0.8rem; }
.account { color: #444; margin: 0.1rem 0; }
.attention { color: #b30000; font-weight: bold; }
table.windows { border-collapse: collapse; margin-top: 0.4rem; }
table.windows th, table.windows td { text-align: left; padding: 0.15rem 0.6rem 0.15rem 0; }
.extra { color: #444; }
.rotation { color: #444; font-size: 0.85rem; margin: 0.1rem 0; }
.resting { color: #9a5b00; font-weight: bold; }
.floor { color: #666; font-size: 0.85rem; margin-top: 1rem; }
CSS
}

# seat_section_html <seat-name> <active-seat-name>
seat_section_html() {
  local name=$1 active=$2 dir json marker email src auth state_err attention extra spent limit
  local resting renewal line limiting=''
  dir=$(fm_seat_config_dir "$name")
  json=$(seat_quota_cached "$dir")
  marker=
  [ "$name" != "$active" ] || marker=' <span class="active">active for new workers</span>'
  printf '<section class="seat" data-provider="%s">\n' "$(html_escape "${FM_SEAT_PROVIDER:-claude}")"
  printf '<h2>%s%s</h2>\n' "$(html_escape "$name")" "$marker"
  printf '<p class="rotation">provider: %s</p>\n' "$(html_escape "${FM_SEAT_PROVIDER:-claude}")"
  renewal=$(fm_seat_renewal_from "$json" "$dir" "$name")
  while IFS= read -r line; do
    printf '<p class="rotation">%s</p>\n' "$(html_escape "$line")"
  done < <(printf '%s' "$renewal" | jq -r '"renewal: " + .state, (if .outcome then "last outcome: " + .outcome else empty end),
      (if (.lastRenewal | type) == "number" then "last renewal: " + (.lastRenewal | todateiso8601) else empty end),
      (if (.lastAttempt | type) == "number" then "last attempt: " + (.lastAttempt | todateiso8601) else empty end),
      (.reason // empty), (.command // empty), (.loginCommand // empty)' )
  # Whether an automatic switch may land here, and which of the two reasons it
  # is, because an operator reading "not in rotation" needs to know whether they
  # withheld this seat themselves or the quota floor is resting it.
  if [ "$name" = "$FM_SEAT_DEFAULT_NAME" ]; then
    printf '<p class="rotation">never an automatic rotation target (the ambient login)</p>\n'
  elif fm_seat_auto_excluded "$name"; then
    printf '<p class="rotation">held out of automatic rotation by hand</p>\n'
  elif fm_seat_resting "$name" && resting=$(seat_resting_line "$name"); then
    limiting=$(fm_seat_resting_entry "$name" | jq -r '.limitingWindow // ""' 2>/dev/null)
    printf '<p class="rotation resting">%s</p>\n' "$(html_escape "$resting")"
  elif resting=$(seat_resting_line "$name"); then
    printf '<p class="rotation">%s</p>\n' "$(html_escape "$resting")"
  else
    printf '<p class="rotation">in rotation</p>\n'
  fi
  if [ -z "$json" ]; then
    printf '<p class="attention">no quota data (quota-axi unavailable or the read timed out)</p>\n'
    printf '</section>\n'
    return
  fi
  email=$(printf '%s' "$json" |
    jq -r --arg provider "${FM_SEAT_PROVIDER:-claude}" '(.providers[]? | select(.provider == $provider) | .account.email // empty)' 2>/dev/null)
  src=$(printf '%s' "$json" |
    jq -r --arg provider "${FM_SEAT_PROVIDER:-claude}" '(.providers[]? | select(.provider == $provider) | .source // empty)' 2>/dev/null)
  state_err=$(printf '%s' "$json" |
    jq -r --arg provider "${FM_SEAT_PROVIDER:-claude}" '(.providers[]? | select(.provider == $provider) | .state.error // empty)' 2>/dev/null)
  auth=$(printf '%s' "$json" |
    jq -r --arg provider "${FM_SEAT_PROVIDER:-claude}" '(.providers[]? | select(.provider == $provider) | .state.authStatus // empty)' 2>/dev/null)
  [ -z "$email" ] || printf '<p class="account">%s</p>\n' "$(html_escape "$email")"
  # Grok reports no oauth source at all; bin/fm-seat-lib.sh fm_seat_logged_in
  # owns why its signed-in verdict reads state.authStatus instead.
  if [ "${FM_SEAT_PROVIDER:-claude}" = grok ]; then
    [ "$src" = unavailable ] || [ "$auth" != usable ] || src=oauth
  fi
  # API-key Codex homes have no OAuth quota row. fm_seat_codex_api_key owns
  # that fact; the missing OAuth token is not a logged-out seat.
  if [ "$src" != oauth ] && ! fm_seat_codex_api_key "$dir"; then
    attention=$state_err
    [ -n "$attention" ] || attention='not logged in'
    printf '<p class="attention">%s</p>\n' "$(html_escape "$attention")"
  fi
  printf '<table class="windows">\n<tr><th>window</th><th>left</th><th>resets</th></tr>\n'
  while IFS=$'\t' read -r wid label pct resets; do
    [ -n "$wid" ] || continue
    [ "$wid" != "$limiting" ] || label="${label:-$wid} (holding this seat down)"
    printf '<tr><td>%s</td><td>%s%%</td><td>%s</td></tr>\n' \
      "$(html_escape "${label:-$wid}")" "$(html_escape "$pct")" "$(html_escape "$resets")"
  done < <(printf '%s' "$json" | jq -r --arg provider "${FM_SEAT_PROVIDER:-claude}" '
    (.providers[]? | select(.provider == $provider) | .windows // [])[] |
    select(.id != "extra_usage") |
    [.id, (.label // .id), ((.percentRemaining // "") | tostring), (.resetsAt // "")] | @tsv
  ' 2>/dev/null)
  printf '</table>\n'
  extra=$(printf '%s' "$json" | jq -r --arg provider "${FM_SEAT_PROVIDER:-claude}" '
    (.providers[]? | select(.provider == $provider) | .windows // [])[] |
    select(.id == "extra_usage") |
    [((.spentUsd // "") | tostring), ((.limitUsd // "") | tostring)] | @tsv
  ' 2>/dev/null | head -1)
  if [ -n "$extra" ]; then
    IFS=$'\t' read -r spent limit <<<"$extra"
    printf '<p class="extra">extra usage: $%s of $%s</p>\n' "$(html_escape "$spent")" "$(html_escape "$limit")"
  fi
  printf '</section>\n'
}

# seat_resting_json <seat-name>
# The resting detail for one seat as JSON, or the literal null when the quota
# floor is not holding it. bin/fm-seat-lib.sh owns the record; this only hoists
# the limiting window's own figures beside it so a reader needs no second lookup.
seat_resting_json() {
  local entry
  entry=$(fm_seat_resting_entry "${1-}") || { printf 'null'; return 0; }
  printf '%s' "$entry" | jq -c '
    (.limitingWindow // "") as $w |
    { limitingWindow: (.limitingWindow // null),
      remaining: (.windows[$w].remaining // null),
      since: (.since // null),
      resetsAt: (.windows[$w].resetsAt // null),
      expectedBack: (.expectedBack // null),
      provisional: (.provisional // false),
      unreadableSince: (.unreadableSince // null) }' 2>/dev/null || printf 'null'
}

# floor_json
# The quota floor's own settings and the session share in force, or the literal
# null when no floor is configured, which is the default.
floor_json() {
  local floor percent source samples
  floor=$(fm_seat_floor) || { printf 'null'; return 0; }
  IFS=$'\t' read -r percent source samples < <(fm_seat_session_share_value '')
  jq -cn --arg f "$floor" --arg r "$(fm_seat_floor_readd)" \
    --argjson d "$(fm_seat_floor_dwell)" \
    --arg p "$percent" --arg s "$source" --argjson n "${samples:-0}" \
    '{ removeAt: ($f | tonumber), readdAt: ($r | tonumber), dwellSeconds: $d,
       sessionShare: { percent: ($p | tonumber), source: $s, samples: $n } }'
}

# seat_json <seat-name> <active-seat-name> <cached-only>
# One seat's record for the `json` action, as the schema in this script's header
# states it. The cache file's own age travels with the figures so a reader can
# date them, and a seat with no report prints hasData false with null figures
# rather than zeros a reader could mistake for an empty quota.
seat_json() {
  local name=$1 active=$2 cached_only=$3 dir json cache_file age flags manual resting renewal api_key
  dir=$(fm_seat_config_dir "$name")
  cache_file=$(seat_cache_file "$dir")
  json=$(seat_quota_cached "$dir" "$cached_only")
  age=$(file_age_seconds "$cache_file") || age=null
  renewal=$(fm_seat_renewal_from "$json" "$dir" "$name")
  manual=$(fm_seat_auto_excluded "$name" && printf true || printf false)
  api_key=false
  if fm_seat_codex_api_key "$dir"; then api_key=true; fi
  resting=$(seat_resting_json "$name")
  # One flag for "an automatic switch may not land here", whatever is holding
  # the seat back, because that is the question every reader of it asks; the
  # exclusion object beside it is what says which of the two it was.
  flags=false
  { [ "$manual" = false ] && ! fm_seat_resting "$name"; } || flags=true
  if [ -z "$json" ]; then
    jq -n \
      --arg provider "${FM_SEAT_PROVIDER:-claude}" --argjson renewal "$renewal" \
      --arg name "$name" --arg dir "$dir" --arg cache "$cache_file" \
      --argjson active "$([ "$name" = "$active" ] && printf true || printf false)" \
      --argjson excluded "$flags" \
      --argjson manual "$manual" --argjson resting "$resting" \
      '{
        provider: $provider, renewal: $renewal, name: $name, configDir: $dir, active: $active, autoExcluded: $excluded,
        exclusion: { manual: $manual, resting: $resting },
        cacheFile: $cache, hasData: false, ageSeconds: null, account: null,
        attention: "no quota data (quota-axi unavailable or the read timed out)",
        windows: [], extraUsage: null
      }'
    return 0
  fi
  printf '%s' "$json" | jq \
    --arg provider "${FM_SEAT_PROVIDER:-claude}" --argjson renewal "$renewal" \
    --arg name "$name" --arg dir "$dir" --arg cache "$cache_file" \
    --argjson active "$([ "$name" = "$active" ] && printf true || printf false)" \
    --argjson excluded "$flags" \
    --argjson manual "$manual" --argjson resting "$resting" \
    --argjson age "$age" --argjson apiKey "$api_key" \
    '
    ([.providers[]? | select(.provider == $provider)] | first) as $p |
    {
      provider: $provider, renewal: $renewal, name: $name, configDir: $dir, active: $active, autoExcluded: $excluded,
      exclusion: { manual: $manual, resting: $resting },
      cacheFile: $cache, hasData: true, ageSeconds: $age,
      account: ($p.account.email // null),
      attention: (
        if $apiKey then null
        elif $p == null then "no " + $provider + " row in the quota report"
        elif ($p.source // "") == "oauth" then null
        elif $provider == "grok" and ($p.source // "") != "unavailable"
          and (($p.state.authStatus // "") == "usable") then null
        else (($p.state.error // "") | if . == "" then "not logged in" else . end)
        end
      ),
      windows: [
        ($p.windows // [])[] | select(.id != "extra_usage") |
        {
          id: .id, label: (.label // .id),
          percentRemaining: (.percentRemaining // null),
          resetsAt: (.resetsAt // null)
        }
      ],
      extraUsage: (
        [($p.windows // [])[] | select(.id == "extra_usage")] |
        if length == 0 then null
        else { spentUsd: (.[0].spentUsd // null), limitUsd: (.[0].limitUsd // null) }
        end
      )
    }'
}

# provider_seats_json <provider> <cached-only>
provider_seats_json() (
  FM_SEAT_PROVIDER=$1
  local cached_only=$2 active name
  [ "$FM_SEAT_PROVIDER" = claude ] || fm_seat_provider_in_use || return 0
  active=$(fm_seat_active)
  seat_json "$FM_SEAT_DEFAULT_NAME" "$active" "$cached_only"
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    seat_json "$name" "$active" "$cached_only"
  done < <(fm_seat_list)
)

provider_metadata_json() (
  FM_SEAT_PROVIDER=$1
  local ambient=${CLAUDE_CONFIG_DIR:-}
  [ "$FM_SEAT_PROVIDER" = claude ] || fm_seat_provider_in_use || { printf 'null\n'; return 0; }
  [ "$FM_SEAT_PROVIDER" != codex ] || ambient=${CODEX_HOME:-}
  [ "$FM_SEAT_PROVIDER" != grok ] || ambient=${GROK_HOME:-}
  jq -cn --arg active "$(fm_seat_active)" \
    --arg live "$(fm_seat_name_of_profile "$ambient")" \
    --arg spareLeader "$(fm_seat_spare_leader_status)" --argjson floor "$(floor_json)" \
    '{ activeSeat: $active, liveSeat: $live, floor: $floor, spareLeader: $spareLeader }'
)

# render_json <cached-only>
# Every provider's default login followed by its named seats in library order.
render_json() {
  local cached_only=$1
  {
    provider_seats_json claude "$cached_only"
    provider_seats_json codex "$cached_only"
    provider_seats_json grok "$cached_only"
  } | jq -s \
      --arg generated "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      --argjson claude "$(provider_metadata_json claude)" \
      --argjson codex "$(provider_metadata_json codex)" \
      --argjson grok "$(provider_metadata_json grok)" \
      --argjson cacheSeconds "$FM_SEAT_BOARD_CACHE_SECONDS" \
      --argjson pipeline "$(FM_SEAT_PROVIDER=claude fm_seat_pipeline_report)" \
      '{
        schemaVersion: 1, generatedAt: $generated, cacheSeconds: $cacheSeconds,
        activeSeat: $claude.activeSeat, liveSeat: $claude.liveSeat,
        floor: $claude.floor, pipeline: $pipeline,
        providers: { claude: $claude, codex: $codex, grok: $grok }, seats: .
      }'
}

render_page() {
  local active name pipeline line FM_SEAT_PROVIDER=claude
  active=$(fm_seat_active)
  printf '<!DOCTYPE html>\n<html><head><meta charset="utf-8">\n'
  printf '<title>Claude, Codex and Grok seats</title>\n'
  printf '<meta http-equiv="refresh" content="%s">\n' "$FM_SEAT_BOARD_CACHE_SECONDS"
  printf '<style>%s</style>\n' "$(board_css)"
  printf '</head><body>\n'
  printf '<h1>Claude, Codex and Grok seats</h1>\n'
  printf '<p class="generated">generated %s</p>\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  pipeline=$(fm_seat_pipeline_report)
  while IFS= read -r line; do
    printf '<p class="rotation">%s</p>\n' "$(html_escape "$line")"
  done < <(printf '%s' "$pipeline" | jq -r '
    "pipeline seat for next managed launch: " + .seat
    + (if .override then " (NM_CLAUDE_CONFIG_DIR override)" else " (follows active seat)" end),
    (if .blockedReason == null then empty else "pipeline selection HELD: " + .blockedReason end),
    (if .profileRecorded then empty else "pipeline default-seat profile not recorded for this home'"'"'s lead; launches use the wrapper'"'"'s installed default profile until a lead restart records it" end),
    (.liveAgents[] | "live pipeline agent: pid=" + (.pid | tostring) + " seat=" + .seat)')
  for FM_SEAT_PROVIDER in claude codex grok; do
    [ "$FM_SEAT_PROVIDER" = claude ] || fm_seat_provider_in_use || continue
    active=$(fm_seat_active)
    printf '<h2>%s</h2>\n' "$FM_SEAT_PROVIDER"
    printf '<p class="rotation">%s</p>\n' "$(html_escape "$(fm_seat_spare_leader_status)")"
    seat_section_html "$FM_SEAT_DEFAULT_NAME" "$active"
    while IFS= read -r name; do
      [ -n "$name" ] || continue
      seat_section_html "$name" "$active"
    done < <(fm_seat_list)
    floor_footer_html
  done
  printf '</body></html>\n'
}

cmd_render() {
  render_page
}

cmd_json() {
  local cached_only=
  while [ $# -gt 0 ]; do
    case "$1" in
      --cached-only)
        cached_only=1
        shift
        ;;
      *)
        usage
        ;;
    esac
  done
  command -v jq >/dev/null 2>&1 || die "jq not found"
  render_json "$cached_only"
}

cmd_serve() {
  local port=$FM_SEAT_BOARD_PORT_DEFAULT docroot server gen_pid='' srv_pid=''
  while [ $# -gt 0 ]; do
    case "$1" in
      --port)
        [ $# -ge 2 ] || usage
        case "$2" in '' | *[!0-9]*) usage ;; esac
        port=$2
        shift 2
        ;;
      *)
        usage
        ;;
    esac
  done
  command -v python3 >/dev/null 2>&1 || die "python3 not found"
  command -v jq >/dev/null 2>&1 || die "jq not found"
  command -v quota-axi >/dev/null 2>&1 || die "quota-axi not found"
  server="$SCRIPT_DIR/fm-seat-board-server.py"
  [ -f "$server" ] || die "$server not found"
  docroot=$(mktemp -d "${TMPDIR:-/tmp}/fm-seat-board.XXXXXX") || die "could not create a scratch directory"
  cleanup() {
    [ -z "${srv_pid:-}" ] || kill "$srv_pid" 2>/dev/null || true
    [ -z "${gen_pid:-}" ] || kill "$gen_pid" 2>/dev/null || true
    rm -rf "$docroot"
  }
  trap cleanup EXIT INT TERM
  render_page > "$docroot/index.html"
  (
    while true; do
      sleep "$FM_SEAT_BOARD_CACHE_SECONDS"
      render_page > "$docroot/index.html.tmp" && mv "$docroot/index.html.tmp" "$docroot/index.html"
    done
  ) &
  gen_pid=$!
  # The server prints the URL to open, because only it knows the per-run path
  # token, and the port too once --port 0 let the kernel choose one. Backgrounded
  # so cleanup can reach it: a background job starts with SIGINT ignored, so
  # Ctrl-C is handled by the INT trap, whose cleanup stops the server.
  python3 "$server" "$port" "$docroot/index.html" &
  srv_pid=$!
  wait "$srv_pid"
}

case "${1:-serve}" in
  serve)
    shift || true
    cmd_serve "$@"
    ;;
  --port)
    cmd_serve "$@"
    ;;
  render)
    cmd_render
    ;;
  json)
    shift
    cmd_json "$@"
    ;;
  -h | --help)
    usage
    ;;
  *)
    usage
    ;;
esac
