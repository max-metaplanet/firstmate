#!/usr/bin/env bash
# fm-chrome-bridge-lib.sh - one browser bridge per task, stopped at cleanup.
#
# chrome-devtools-axi detaches its bridge and the headless Chrome tree under
# it, so they survive the worker and a worktree process scan. Each task gets
# one session name derived from its home and its id. Spawn puts a shim first
# on the worker PATH that forces that name, including over a per-command
# override. Teardown stops that session. The name is never the shared default
# session, and the same home and id always produce the same name, so a retry
# stops the bridge a previous attempt already started.
#
# Usage: . bin/fm-chrome-bridge-lib.sh

# fm_chrome_bridge_session_name <home> <task-id>
# Prints the session name, or returns 1 when the id is not a task id or no
# hash tool is available. The home is canonicalized when it can be.
fm_chrome_bridge_session_name() {
  local home=${1-} id=${2-} root hash
  [ -n "$home" ] && [ -n "$id" ] || return 1
  case "$id" in
    ''|.*|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
  [ "${#id}" -le 64 ] || return 1
  if root=$(CDPATH='' cd -- "$home" 2>/dev/null && pwd -P); then
    :
  else
    root=$home
  fi
  if command -v sha256sum >/dev/null 2>&1; then
    hash=$(printf '%s\n%s\n' "$root" "$id" | sha256sum | awk '{print tolower($1)}')
  elif command -v shasum >/dev/null 2>&1; then
    hash=$(printf '%s\n%s\n' "$root" "$id" | shasum -a 256 | awk '{print tolower($1)}')
  else
    return 1
  fi
  case "$hash" in
    *[!0-9a-fA-F]*|'') return 1 ;;
  esac
  printf 'fm-%s' "${hash:0:32}"
}

# fm_chrome_bridge_session_valid <session>
fm_chrome_bridge_session_valid() {
  local session=${1-} rest
  rest=${session#fm-}
  [ "$rest" != "$session" ] || return 1
  [ "${#rest}" -eq 32 ] || return 1
  case "$rest" in
    *[!0-9a-f]*) return 1 ;;
  esac
}

fm_chrome_bridge_executable() (
  IFS=:
  for part in $PATH; do
    [ -n "$part" ] || continue
    candidate=$part/chrome-devtools-axi
    [ -f "$candidate" ] && [ -x "$candidate" ] || continue
    signature=
    { IFS= read -r signature; IFS= read -r signature; } < "$candidate" 2>/dev/null || true
    [ "$signature" = 'FM_CHROME_BRIDGE_SHIM=1' ] && continue
    printf '%s\n' "$candidate"
    return 0
  done
  return 1
)

# fm_chrome_bridge_install_shim <dir> <session>
# Writes an executable named chrome-devtools-axi into <dir>. It forces the
# session and drops a global port so two tasks cannot bind one bridge.
fm_chrome_bridge_install_shim() {
  local dir=${1-} session=${2-} tool abs resolver
  fm_chrome_bridge_session_valid "$session" || return 1
  [ -n "$dir" ] || return 1
  mkdir -p -- "$dir" || return 1
  chmod -- 700 "$dir" || return 1
  abs=$(CDPATH='' cd -- "$dir" && pwd -P) || return 1
  tool=$abs/chrome-devtools-axi
  resolver=$(declare -f fm_chrome_bridge_executable) || return 1
  cat >"$tool" <<EOF || return 1
#!/bin/sh
FM_CHROME_BRIDGE_SHIM=1
export CHROME_DEVTOOLS_AXI_SESSION='$session'
unset CHROME_DEVTOOLS_AXI_PORT
$resolver
tool=\$(fm_chrome_bridge_executable) || exit 127
exec "\$tool" "\$@"
EOF
  chmod -- 700 "$tool" || return 1
}

# fm_chrome_bridge_stop <home> <task-id> [seconds]
# Stops that task's bridge. Missing tool is success: there is no bridge to
# stop. A second call after the bridge is gone is success. With [seconds] the
# stop is bounded, and the caller must have sourced bin/fm-timeout-lib.sh.
fm_chrome_bridge_stop() {
  local session tool bound=()
  [ -z "${3-}" ] || bound=(fm_run_timed "$3")
  session=$(fm_chrome_bridge_session_name "$1" "$2") || return 1
  fm_chrome_bridge_session_valid "$session" || return 1
  tool=$(fm_chrome_bridge_executable) || return 0
  "${bound[@]+"${bound[@]}"}" env -u CHROME_DEVTOOLS_AXI_PORT CHROME_DEVTOOLS_AXI_SESSION="$session" \
    "$tool" stop
}
