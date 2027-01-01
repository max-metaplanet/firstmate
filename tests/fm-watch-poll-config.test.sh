#!/usr/bin/env bash
# config/watch-poll: one resolver (fm_poll_seconds_to) gives every reader the
# same poll cadence, FM_POLL still wins, and a bad file never stops a watcher.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-poll-config)

# resolve <home> [VAR=value...] -> "poll grace stall printed-grace printed-stall", stderr in $TMP_ROOT/err
resolve() {
  local home=$1; shift
  env -i PATH="$PATH" HOME="$TMP_ROOT" FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" "$@" \
    bash -c '. "$1/bin/fm-wake-lib.sh"
      fm_poll_seconds_to p; fm_poll_derived_grace_to g; fm_watcher_stall_bound_to s
      printf "%s %s %s %s %s\n" "$p" "$g" "$s" "$(fm_poll_derived_grace)" "$(fm_watcher_stall_bound)"' \
    _ "$ROOT" 2>"$TMP_ROOT/err"
}

home_with() { # <name> <file content or -> for no file>
  local home=$TMP_ROOT/$1
  mkdir -p "$home/config"
  [ "$2" = - ] || printf '%b' "$2" > "$home/config/watch-poll"
  printf '%s\n' "$home"
}

h=$(home_with none -)
[ "$(resolve "$h")" = "15 300 900 300 900" ] || fail "no file: $(resolve "$h")"
[ ! -s "$TMP_ROOT/err" ] || fail "no file must not warn: $(cat "$TMP_ROOT/err")"
pass "no config/watch-poll keeps 15 and the 300/900 grace and stall bound"

for value in 15 60 120; do
  h=$(home_with "ok-$value" "$value\n")
  got=$(resolve "$h")
  [ "$got" = "$value 300 900 300 900" ] || fail "file $value: $got"
  [ ! -s "$TMP_ROOT/err" ] || fail "file $value must not warn: $(cat "$TMP_ROOT/err")"
done
h=$(home_with crlf " 60 \r\n")
[ "$(resolve "$h")" = "60 300 900 300 900" ] || fail "file with spaces and CRLF: $(resolve "$h")"
pass "a whole number from 15 to 120 in config/watch-poll reaches every reader"

h=$(home_with env-wins "60\n")
[ "$(resolve "$h" FM_POLL=300)" = "300 360 1080 360 1080" ] || fail "FM_POLL must win: $(resolve "$h" FM_POLL=300)"
pass "FM_POLL still wins over config/watch-poll, and the grace and stall bound follow it"

mkdir -p "$TMP_ROOT/override"; printf '90\n' > "$TMP_ROOT/override/watch-poll"
h=$(home_with with-override "30\n")
[ "$(resolve "$h" FM_CONFIG_OVERRIDE="$TMP_ROOT/override")" = "90 300 900 300 900" ] \
  || fail "FM_CONFIG_OVERRIDE must be the config dir: $(resolve "$h" FM_CONFIG_OVERRIDE="$TMP_ROOT/override")"
pass "FM_CONFIG_OVERRIDE names the config directory the poll is read from"

n=0
for bad in 14 121 0 060 abc 1e2 -30 '' '60 seconds' 99999; do
  n=$((n + 1))
  h=$(home_with "bad-$n" "$bad\n")
  got=$(resolve "$h")
  [ "$got" = "15 300 900 300 900" ] || fail "bad value '$bad' must mean 15: $got"
  # The printed helpers run in subshells and may repeat the warning; the
  # resolver itself warns once per process.
  lines=$(grep -c "watch-poll must hold a whole number from 15 to 120; using 15" "$TMP_ROOT/err")
  [ "$lines" -ge 1 ] && [ "$lines" -le 3 ] || fail "bad value '$bad': $lines warning lines"
done
h=$(home_with bad-once "abc\n")
env -i PATH="$PATH" HOME="$TMP_ROOT" FM_HOME="$h" FM_ROOT_OVERRIDE="$ROOT" \
  bash -c '. "$1/bin/fm-wake-lib.sh"; fm_poll_seconds_to a; fm_poll_derived_grace_to b; fm_watcher_stall_bound_to c' \
  _ "$ROOT" 2>"$TMP_ROOT/err-once"
[ "$(grep -c 'using 15' "$TMP_ROOT/err-once")" = 1 ] || fail "one process must warn exactly once: $(cat "$TMP_ROOT/err-once")"
pass "anything else in config/watch-poll means 15 with one warning line, never a stop"

# No reader may bypass the resolver with its own FM_POLL default.
direct=$(grep -n 'FM_POLL:-' "$ROOT"/bin/*.sh | grep -v 'FM_POLL_WAIT' || true)
[ -z "$direct" ] || fail "FM_POLL read outside fm_poll_seconds_to: $direct"
grep -q '^fm_poll_seconds_to POLL ' "$ROOT/bin/fm-watch.sh" || fail "fm-watch.sh must take POLL from fm_poll_seconds_to"
pass "fm-watch.sh and every FM_POLL reader go through fm_poll_seconds_to"

h=$(home_with unreadable "60\n"); chmod 000 "$h/config/watch-poll"
if [ "$(id -u)" != 0 ]; then
  [ "$(resolve "$h")" = "15 300 900 300 900" ] || fail "unreadable file must mean 15: $(resolve "$h")"
  env -i PATH="$PATH" HOME="$TMP_ROOT" FM_HOME="$h" FM_ROOT_OVERRIDE="$ROOT" \
    bash -c '. "$1/bin/fm-wake-lib.sh"; fm_poll_seconds_to a' _ "$ROOT" 2>"$TMP_ROOT/err-perm"
  [ "$(wc -l < "$TMP_ROOT/err-perm" | tr -d ' ')" = 1 ] && grep -q 'using 15' "$TMP_ROOT/err-perm" \
    || fail "unreadable file must print exactly the one warning: $(cat "$TMP_ROOT/err-perm")"
  pass "an unreadable config/watch-poll means 15 with exactly one warning line"
fi
chmod 600 "$h/config/watch-poll"

# The worker's idle wait: 1..60 without a leading zero, anything else means 1.
worker_idle() {
  FM_REMOTE_JOB_IDLE_WAIT_SECONDS=$1 bash -c "$(sed -n '/^case "\${FM_REMOTE_JOB_IDLE_WAIT_SECONDS:-}" in$/,/^esac$/p' "$ROOT/bin/fm-remote-job-worker.sh")"'
printf "%s\n" "$WORKER_IDLE_WAIT_SECONDS"'
}
for pair in ':1' '1:1' '10:10' '60:60' '61:1' '0:1' '08:1' '010:1' 'abc:1' '-5:1' '5.5:1'; do
  [ "$(worker_idle "${pair%%:*}")" = "${pair##*:}" ] || fail "idle wait '${pair%%:*}' gave $(worker_idle "${pair%%:*}"), wanted ${pair##*:}"
done
pass "the remote job worker's idle wait takes 1 to 60 and falls back to 1 for anything else"
