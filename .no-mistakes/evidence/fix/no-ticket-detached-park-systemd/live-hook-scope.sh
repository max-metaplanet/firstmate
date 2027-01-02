#!/usr/bin/env bash
set -euo pipefail
umask 022
ROOT=$PWD
LAB=$(mktemp -d "$PWD/.nm-live-home.XXXXXX")
. "$ROOT/bin/fm-session-lock-lib.sh"
owner=$(fm_harness_ancestry_pid)
unit=fm-detached-park-$(printf %s "$LAB" | sha256sum | cut -d ' ' -f1)
scope=fm-lab-park-scope-$$
cleanup() {
  env -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE FM_HOME="$LAB" "$LAB/bin/fm-watch-arm.sh" --stop >/dev/null 2>&1 || true
  systemctl --user stop "$scope.scope" >/dev/null 2>&1 || true
  [ -z "${scope_launcher:-}" ] || wait "$scope_launcher" 2>/dev/null || true
  rm -rf "$LAB"
}
trap cleanup EXIT
bin/fm-lab-home.sh create "$LAB"
cp -a bin "$LAB/bin"
cp AGENTS.md "$LAB/AGENTS.md"
git init -q "$LAB"
printf '1\n' > "$LAB/config/detached-home-watcher"
touch "$LAB/config/supervision-host-off"
cat > "$LAB/state/validation.check.sh" <<'CHECK'
#!/usr/bin/env bash
if [ -f "$FM_HOME/state/release-check" ]; then
  rm "$FM_HOME/state/release-check"
  printf 'released validation event\n'
fi
CHECK
chmod 700 "$LAB/state/validation.check.sh"
env -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE FM_HOME="$LAB" "$LAB/bin/fm-check-register.sh" validation
printf "%s\n" "$owner" > "$LAB/state/.lock"
cat > "$LAB/scope.sh" <<'INNER'
#!/usr/bin/env bash
set -euo pipefail
cd "$LAB"
export FM_HOME=. FM_POLL=1 FM_CHECK_INTERVAL=1
rc=0
printf '%s\n' '{"session_id":"live-scope","stop_hook_active":false}' | "$LAB/bin/fm-claude-stop-autoarm.sh" > "$LAB/state/hook.out" 2>&1 || rc=$?
printf '%s\n' "$rc" > "$LAB/state/hook.rc"
exec sleep 90
INNER
chmod +x "$LAB/scope.sh"
env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_DATA_OVERRIDE -u FM_PROJECTS_OVERRIDE LAB="$LAB" UNIT="$unit" systemd-run --user --scope --collect --unit="$scope" "$LAB/scope.sh" &
scope_launcher=$!
for n in {1..100}; do [ -s "$LAB/state/.watch.lock/pid" ] && break; sleep .2; done
park=$(head -n1 "$LAB/state/.detached-home-watcher.pid")
watch=$(cat "$LAB/state/.watch.lock/pid")
kill -0 "$park"
kill -0 "$watch"
printf 'Running real park pid=%s and real watcher pid=%s\n' "$park" "$watch"
cat "/proc/$park/cgroup"
env FM_HOME="$LAB" bash -c '. "$FM_HOME/bin/fm-wake-lib.sh"; fm_wake_append signal live-validation "scope survival validation"'
for n in {1..150}; do [ -s "$LAB/state/hook.rc" ] && break; sleep .1; done
cat "$LAB/state/hook.out"
[ "$(cat "$LAB/state/hook.rc")" = 2 ]
grep -Eq '^(signal:|stale:|check:|heartbeat)' "$LAB/state/hook.out"
if grep -Eq 'auto-arm FAILED|did not confirm|watcher: FAILED' "$LAB/state/hook.out"; then exit 1; fi
printf 'Relative-home hook received an actionable event without arm failure.\n'
env -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE FM_HOME="$LAB" "$LAB/bin/fm-wake-drain.sh" > "$LAB/state/drain.out" 2>&1
cat "$LAB/state/drain.out"
read -r ack_seq ack_gen < <(sed -nE 's/.*--ack-through ([0-9]+) --recovery-generation ([^ ]+).*/\1 \2/p' "$LAB/state/drain.out" | tail -n1)
env -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE FM_HOME="$LAB" "$LAB/bin/fm-wake-drain.sh" --ack-through "$ack_seq" --recovery-generation "$ack_gen"
env FM_HOME="$LAB" bash -c 'sleep 1; touch "$FM_HOME/state/release-check"' &
producer=$!
rc=0
timeout 20 bash -c 'cd "$1"; printf "%s\n" "{\"session_id\":\"live-next\",\"stop_hook_active\":false}" | env -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE FM_HOME=. "$1/bin/fm-claude-stop-autoarm.sh"' _ "$LAB" > "$LAB/state/hook-next.out" 2>&1 || rc=$?
wait "$producer"
cat "$LAB/state/hook-next.out"
[ "$rc" = 2 ]
if grep -Eq 'auto-arm FAILED|did not confirm|watcher: FAILED' "$LAB/state/hook-next.out"; then exit 1; fi
[ "$(head -n1 "$LAB/state/.detached-home-watcher.pid")" = "$park" ]
kill -0 "$park"
printf 'Second relative-home hook completed without an arm failure and retained the original park.\n'

for n in {1..100}; do
  watch=$(cat "$LAB/state/.watch.lock/pid" 2>/dev/null || true)
  [ -n "$watch" ] && kill -0 "$watch" 2>/dev/null && break
  sleep .1
done
systemctl --user stop "$scope.scope"
wait "$scope_launcher" || true
scope_launcher=
sleep 1
kill -0 "$park"
kill -0 "$watch"
printf 'After scope shutdown the original park and its current watcher remain alive.\n'
# This is the repository test harness's disposable-copy allowance, scoped to
# one attachment in this marked lab. It changes no watcher or identity logic.
(cd "$LAB"; exec env -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE FM_HOME=. FM_GATE_REFUSE_BYPASS=1 "$LAB/bin/fm-watch-arm.sh") > "$LAB/state/attach.out" 2>&1 &
arm=$!
for n in {1..50}; do grep -q "attached pid=$watch " "$LAB/state/attach.out" && break; sleep .2; done
cat "$LAB/state/attach.out"
grep -q "attached pid=$watch " "$LAB/state/attach.out"
kill -TERM "$arm"
wait "$arm" || true
kill -0 "$park"
kill -0 "$watch"
printf 'Relative-home direct arm attached to the existing real watcher without replacing it; disposable-copy guard used the standard test-harness allowance.\n'
[ "$(cat "$LAB/state/.watch.lock/pid")" = "$watch" ]
[ "$(head -n1 "$LAB/state/.detached-home-watcher.pid")" = "$park" ]
(cd "$LAB"; printf '%s\n' '{"stop_hook_active":false,"session_id":"live-scope"}' | env -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE CLAUDECODE=1 FM_HOME=. FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=0 FM_CLAUDE_AUTOARM_EPOCH_FRESH=1 bash "$LAB/bin/fm-turnend-guard.sh" --claude > "$LAB/state/guard.out" 2>&1)
cat "$LAB/state/guard.out"
[ ! -s "$LAB/state/guard.out" ]
[ ! -e "$LAB/state/.claude-autoarm-failure-alarmed" ]
[ "$(cat "$LAB/state/.watch.lock/pid")" = "$watch" ]
printf 'Relative-home turn-end guard accepted the same real watcher without a failure alarm.\n'
systemctl --user kill --kill-whom=main --signal=KILL "$unit"
for n in {1..200}; do [ "$(systemctl --user show -p SubState --value "$unit")" = auto-restart ] && break; sleep .05; done
[ "$(systemctl --user show -p SubState --value "$unit")" = auto-restart ]
systemctl --user show "$unit" -p MainPID -p SubState
[ "$(systemctl --user show -p MainPID --value "$unit")" = 0 ]
rm -f "$LAB/state/.detached-home-watcher.pid"
env -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE FM_HOME="$LAB" "$LAB/bin/fm-watch-arm.sh" --stop
sleep 2
[ ! -e "$LAB/state/.detached-home-watcher.pid" ]
if systemctl --user is-active --quiet "$unit"; then exit 1; fi
printf 'Public stop with missing pid record cancelled pending restart; no park returned.\n'
