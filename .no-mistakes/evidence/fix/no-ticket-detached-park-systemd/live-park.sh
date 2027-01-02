#!/usr/bin/env bash
set -euo pipefail
umask 022
ROOT=$PWD
LAB=$(mktemp -d "$PWD/.nm-live-home.XXXXXX")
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
touch "$LAB/config/supervision-host-off" "$LAB/state/task.meta"
cat > "$LAB/scope.sh" <<'INNER'
#!/usr/bin/env bash
set -euo pipefail
systemd-run --user --collect --unit="$UNIT" --expand-environment=no -p Restart=on-failure -p RestartSec=1 -p TimeoutStopSec=5 -p "WorkingDirectory=$LAB" -p "StandardOutput=append:$LAB/state/.detached-home-watcher.log" -p "StandardError=append:$LAB/state/.detached-home-watcher.log" --setenv="FM_HOME=$LAB" --setenv="HOME=$HOME" --setenv="PATH=$PATH" -- "$LAB/bin/fm-claude-stop-autoarm.sh" --detached-park
exec sleep 90
INNER
chmod +x "$LAB/scope.sh"
env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_DATA_OVERRIDE -u FM_PROJECTS_OVERRIDE LAB="$LAB" UNIT="$unit" systemd-run --user --scope --collect --unit="$scope" "$LAB/scope.sh" &
scope_launcher=$!
for n in {1..100}; do [ -s "$LAB/state/.watch.lock/pid" ] && break; sleep .2; done
park=$(head -n1 "$LAB/state/.detached-home-watcher.pid")
watch=$(cat "$LAB/state/.watch.lock/pid")
kill -0 "$park" "$watch"
printf 'Running real park pid=%s and real watcher pid=%s\n' "$park" "$watch"
cat "/proc/$park/cgroup"
systemctl --user stop "$scope.scope"
wait "$scope_launcher" || true
scope_launcher=
sleep 1
kill -0 "$park" "$watch"
printf 'After scope shutdown both original processes remain alive.\n'
env -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE FM_HOME="$LAB" "$LAB/bin/fm-watch-arm.sh" > "$LAB/state/attach.out" 2>&1 &
arm=$!
for n in {1..50}; do grep -q "attached pid=$watch " "$LAB/state/attach.out" && break; sleep .2; done
cat "$LAB/state/attach.out"
grep -q "attached pid=$watch " "$LAB/state/attach.out"
kill -TERM "$arm"
wait "$arm" || true
kill -0 "$park" "$watch"
printf 'Direct arm attached to the existing real watcher without replacing it.\n'
systemctl --user kill --kill-whom=main --signal=KILL "$unit"
for n in {1..30}; do [ "$(systemctl --user show -p SubState --value "$unit")" = auto-restart ] && break; sleep .02; done
systemctl --user show "$unit" -p MainPID -p SubState
[ "$(systemctl --user show -p MainPID --value "$unit")" = 0 ]
rm -f "$LAB/state/.detached-home-watcher.pid"
env -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE FM_HOME="$LAB" "$LAB/bin/fm-watch-arm.sh" --stop
sleep 2
[ ! -e "$LAB/state/.detached-home-watcher.pid" ]
if systemctl --user is-active --quiet "$unit"; then exit 1; fi
printf 'Public stop with missing pid record cancelled pending restart; no park returned.\n'
