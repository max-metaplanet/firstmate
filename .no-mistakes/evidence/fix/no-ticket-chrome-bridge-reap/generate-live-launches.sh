#!/usr/bin/env bash
set -eu
export TMPDIR="$PWD/.live-followup/tmp"
mkdir -p "$TMPDIR"
. tests/fixtures.sh
export FM_TEST_CODEX_HOME="${CODEX_HOME:-}"
for setting in absent enabled; do
  case_dir="$ROOT/.live-followup/$setting"
  home="$case_dir/home"
  mkdir -p "$case_dir"
  fm_test_spawn_home "$home" codex
  fm_git_worktree "$case_dir/project" "$case_dir/wt" "wt-$setting"
  fm_test_spawn_ship_brief "$home" "browser-$setting" "Live validation only. Do not edit source, use git, run no-mistakes, or publish anything. Execute one shell command that prints CHROME_DEVTOOLS_AXI_SESSION and CHROME_DEVTOOLS_AXI_PORT, rebuilds PATH to $PATH (dropping the generated shim), exports CHROME_DEVTOOLS_AXI_CHROME_ARGS=--no-sandbox and TMPDIR=$ROOT/.live-followup/tmp, and runs chrome-devtools-axi open 'data:text/html,<title>Worker-$setting</title>'. Report the observed browser title. Stop there, do not stop the browser."
  [ "$setting" = absent ] || touch "$home/config/launch-env-allowlist"
  fakebin=$(fm_test_make_spawn_fakebin "$case_dir/fake")
  FM_FAKE_LAUNCH_LOG="$case_dir/launch.log" FM_FAKE_PANE_LOG="$case_dir/pane.log" fm_test_run_spawn "$home" "$case_dir/wt" "$fakebin" "browser-$setting" "$case_dir/project" --mode no-mistakes --yolo off --ticket no-ticket --commit-type chore > "$case_dir/spawn.log" 2>&1
  printf '%s launch generated\n' "$setting"
done
