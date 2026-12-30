#!/usr/bin/env bash
# fm-boat-reserve.sh - atomically reserve ONE Boat start for an external launcher.
# Usage:
#   FM_HOME=/absolute/home fm-boat-reserve.sh --org ORG [--lock-timeout SECONDS]
# For a trusted caller that starts its own Boat VM (for example a heavy-run
# launcher outside firstmate) but must spend from this home's Boat budget.
# ORG is an org=NAME label from FM_HOME/config/boat-keys, or else that file's
# absolute (or ~) key-file path for one configured account. Without
# config/boat-keys, only the default key path resolves. Missing, unknown or
# ambiguous ORG refuses. No key values or other secrets are accepted as arguments.
# The reservation charges the same per-account UTC-day ledger that
# fm-boat-run.sh admission charges (state/boat-offload/daily*.json), under the
# same state/boat-offload/admission.lock, so both paths share one cap and
# concurrent reservations serialize. It reads the price of the next start with
# the account key (boat limits --json) and applies fm-boat-run.sh's included
# and paid start rules: canStart, minute/hour/day windows, daily_cap and the
# account's paid_daily_usd cap (help: fm-boat-run.sh --help). It does not
# check fm-boat-run's live or pending job caps; the caller owns its own VMs.
# A grant immediately counts one start (and its price, when paid) in the ledger
# and is never refunded, even if the caller never starts a VM. It also updates
# the ledger's informational team bill fields (team_usd; fm-boat-run.sh --help),
# which never refuse a grant.
# Output: exactly one JSON line on stdout.
#   grant:  {"grant":true,"audit_id":ID,"org":ORG,"cost_usd":N,"remaining_usd":N,"utc_day":"YYYY-MM-DD"}
#           exit 0. cost_usd is this start's price (0 for an included start);
#           remaining_usd is the paid_daily_usd headroom left after it
#           (0 when the account has no paid cap).
#   refuse: {"grant":false,"reason":TEXT,"audit_id":ID}, exit 75.
# Exit 0 means granted and nothing else does; treat every other exit, missing
# or unparseable output as a refusal.
# Refusal reasons include a missing FM_HOME, missing or unknown org, invalid
# config/boat-keys, a missing state/boat-offload directory or missing account
# ledger file (create it with one ordinary fm-boat-run.sh admission), a corrupt
# ledger, unknown or invalid start cost, no included start and no paid headroom
# ("paid daily cap reached"), a full start window or daily_cap, an unavailable
# Boat CLI, lock timeout (default 10 seconds, range (0, 60]), any other error,
# and the stop marker FM_HOME/state/boat-offload/STOP. While STOP exists both
# this command and fm-boat-run.sh fresh admission refuse; remove it to resume.
# Every call with an explicit FM_HOME appends one JSON line with its audit_id,
# requested org, outcome and ledger effect to
# FM_HOME/state/boat-offload/reserve-audit.jsonl. A grant whose audit line
# cannot be written is reported as a refusal (the start stays counted).
# Requires python3 and Boat CLI 1.0.85+ on PATH (FM_BOAT_BIN may name a binary).
set -euo pipefail
if [[ ${1:-} == --help || ${1:-} == -h ]]; then
  sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'
  exit 0
fi
exec python3 "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-boat-run.py" reserve "$@"
