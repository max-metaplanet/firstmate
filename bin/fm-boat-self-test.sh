#!/usr/bin/env bash
# fm-boat-self-test.sh - run Firstmate's own tests on a Boat machine.
# Usage: FM_HOME=/absolute/home fm-boat-self-test.sh tests/<name>.test.sh...
# Run it from a clean worktree whose HEAD is pushed to origin.
#
# A plain fm-boat-run.sh upload leaves out files, links, history and the remote
# that some of these tests need, and the machine has no UTF-8 locale and older
# tools. This command clones HEAD from origin there and installs what CI uses.
# Tests run several at a time, each with its own home and scratch folder.
#
# Each test ends as one line: "passed", "FAILED" or "not run: <reason>".
# A test that skips a case, needs something the machine lacks, or has no time
# left counts as not run, never as passed. Any other line of a passed test that
# mentions a skip is printed below it.
# Exit: 0 all passed, 1 a test failed, 3 none failed but some did not fully run,
# 2 wrong use, 4 setup failed. fm-boat-run.sh owns every other exit code.
#
# FM_BOAT_SELF_TEST_TIMEOUT bounds the whole run in seconds (default and
# maximum 2700). The evidence folder is printed first.
set -u

TEST_LIMIT=900
SETUP_RESERVE=120

die() {
  printf 'fm-boat-self-test.sh: %s\n' "$2" >&2
  exit "$1"
}

wrapped() {  # <tool>: Boat puts a shell launcher in front of the vendor's program
  local path
  path=$(command -v "$1") && head -n 1 "$path" | LC_ALL=C grep -aqE '^#!.*[/ ]sh( |$)'
}

unsupported_reason() {  # <test>: prints why this machine cannot run it
  case "$1" in
  tests/fm-boat-run.test.sh)
    command -v python3.9 >/dev/null || echo 'Python 3.9 could not be installed'
    ;;
  tests/fm-git-strip-ai-trailers.test.sh)
    [ "$(printf '2.50\n%s\n' "$(git --version | awk '{print $3}')" | sort -V | head -1)" = 2.50 ] ||
      echo "needs git 2.50 or newer, this machine has $(git --version | awk '{print $3}')"
    ;;
  tests/fm-harness-liveness-drift-live-e2e.test.sh)
    ! wrapped kimi || echo 'kimi is a shell launcher here, not the vendor program'
    ;;
  tests/fm-quota-wall-banners-live-e2e.test.sh)
    ! wrapped claude || echo 'claude is a shell launcher here, not the vendor program that holds the banner texts'
    ;;
  esac
}

skip_lines() {  # <log>: every form in which the tests say a case did not run
  grep -iE \
    -e '^(ok - )?(# )?skip(ped)?( -|:| \()' \
    -e '^(ok - )?not run' \
    -e '[,;] skipping( on .*)?$|^note: .*; skipping|[;(] ?skipped' \
    -e ' skipped(:| \(|,? (without|as root|because|on |since|where)|, [a-z0-9]+ not found)' \
    -e '^ok - skipped .* case \(' \
    -e '^#.*: skipped' \
    -e 'unverified (by this|here|on this)|unverified .*not installed|not exercised|; absent:' "$1" | grep -vE '(is|are) skipped' | sort -u
}

run_one() {  # <test>
  local test=$1 dir limit rc start reason skips
  reason=$(unsupported_reason "$test")
  limit=$((DEADLINE - $(date +%s)))
  [ "$limit" -le "$TEST_LIMIT" ] || limit=$TEST_LIMIT
  [ -n "$reason" ] || [ "$limit" -ge 10 ] || reason='no time left'
  if [ -n "$reason" ]; then
    printf 'not run: %s: %s\n' "$test" "$reason"
    return
  fi
  dir=$(mktemp -d "$RESULTS/XXXXXX")
  mkdir "$dir/h" "$dir/t"
  # This runner bounds its own load. The contract test checks the lock itself.
  local bypass=FM_BUILD_LOCK_BYPASS=1
  [ "$test" != tests/fm-nm-test-contract.test.sh ] || bypass=FM_BOAT_SELF_TEST=1
  start=$SECONDS
  # Tests of one checkout share a scratch folder unless each is given its own.
  env HOME="$dir/h" TMPDIR="$dir/t" TMUX_TMPDIR="$dir/t" FM_TEST_SCRATCH_ROOT="$dir/t" \
    GIT_CEILING_DIRECTORIES="$dir/t" "$bypass" \
    timeout --kill-after=10 "$limit" bash "$test" >"$dir/log" 2>&1 </dev/null
  rc=$?
  skips=$(skip_lines "$dir/log")
  if [[ "$rc" = 124 || "$rc" = 137 ]] && [ "$limit" -lt "$TEST_LIMIT" ] && [ "$(date +%s)" -ge "$DEADLINE" ]; then
    printf 'not run: %s: no time left, stopped after %ss\n' "$test" "$limit"
  elif [ "$rc" -ne 0 ]; then
    printf 'FAILED: %s: exit %s after %ss\n' "$test" "$rc" "$((SECONDS - start))"
    { grep '^not ok' "$dir/log" | head -4; tail -12 "$dir/log"; } | cut -c1-400 | sed 's/^/    /'
  elif [ -n "$skips" ]; then
    printf '%s\n' "$skips" | cut -c1-300 | sed "s|^|not run: $test: |"
  else
    printf 'passed: %s: %s checks, %ss\n' "$test" "$(grep -c '^ok' "$dir/log")" "$((SECONDS - start))"
    # A wording skip_lines does not know stays visible instead of hidden.
    grep -iE 'skip|not run|unverified|absent:' "$dir/log" | sort -u | cut -c1-300 | sed 's/^/    mentions: /'
  fi
}

install_tools() {
  local sudo='' arch node=24.22.1
  [ "$(id -u)" = 0 ] || sudo=sudo
  arch=$(uname -m | sed 's/x86_64/x64/;s/aarch64/arm64/')
  export DEBIAN_FRONTEND=noninteractive npm_config_prefix="$HOME/npm-global"
  mkdir -p "$HOME/bin" "$npm_config_prefix/bin"
  export PATH="$HOME/bin:$npm_config_prefix/bin:$PATH"
  $sudo apt-get update -qq &&
    $sudo apt-get install -y -qq software-properties-common tmux jq perl procps python3 lsof zsh curl file >/dev/null || return 1
  # Ubuntu's own versions are older than two tests need. Those tests report it.
  $sudo add-apt-repository -y ppa:git-core/ppa >/dev/null &&
    $sudo apt-get install -y -qq git >/dev/null
  $sudo add-apt-repository -y ppa:deadsnakes/ppa >/dev/null &&
    $sudo apt-get install -y -qq python3.9 >/dev/null
  curl -fsSL "https://nodejs.org/dist/v$node/node-v$node-linux-$arch.tar.xz" |
    tar -xJ -C "$HOME" --strip-components=1 || return 1
  npm install -g tasks-axi @earendil-works/pi-coding-agent >/dev/null
}

on_boat() {  # <sha> <url> <deadline seconds> <test>...
  local sha=$1 url=$2 tool
  DEADLINE=$(($(date +%s) + $3))
  shift 3
  export LC_ALL=C.UTF-8 DEADLINE TEST_LIMIT
  install_tools 2>&1 | tail -5
  [ "${PIPESTATUS[0]}" -eq 0 ] || die 4 'installing the test tools failed'
  export npm_config_prefix="$HOME/npm-global"
  export PATH="$HOME/bin:$npm_config_prefix/bin:$PATH"
  git clone -q "$url" "$HOME/firstmate" || die 4 "cannot clone $url"
  cd "$HOME/firstmate" || die 4 "cannot enter the clone of $url"
  git checkout -q "$sha" || die 4 "cannot check out $sha"
  bin/fm-install-shellcheck.sh "$HOME/bin" >/dev/null || die 4 'installing the pinned ShellCheck failed'
  bin/fm-install-actionlint.sh "$HOME/bin" >/dev/null || die 4 'installing the pinned actionlint failed'
  # Short, because tmux sockets below it have a path limit.
  RESULTS=$(mktemp -d /tmp/st.XXXXXX) || die 4 'cannot create a results folder'
  trap 'rm -rf "$RESULTS"' EXIT
  export RESULTS
  export -f run_one skip_lines unsupported_reason wrapped
  printf 'machine: %s cpus, %s, node %s, %s\n' "$(nproc)" "$(git --version)" "$(node -v)" "$(tmux -V)"
  for tool in claude codex kimi pi python3.9; do
    printf 'machine: %s: %s\n' "$tool" "$(command -v "$tool" >/dev/null && file -bL "$(command -v "$tool")" | cut -c1-80 || echo none)"
  done
  # shellcheck disable=SC2016 # the worker shell expands $1
  printf '%s\n' "$@" | xargs -P "$(($(nproc) / 2 + 1))" -I{} bash -c 'run_one "$1"' _ {} | tee "$RESULTS/all"
  local passed failed total=$#
  passed=$(grep -c '^passed: ' "$RESULTS/all")
  failed=$(grep -c '^FAILED: ' "$RESULTS/all")
  printf 'result: %s passed, %s failed, %s not fully run, of %s tests at %s\n' \
    "$passed" "$failed" "$((total - passed - failed))" "$total" "$sha"
  [ "$failed" -eq 0 ] || exit 1
  [ "$passed" -eq "$total" ] || exit 3
}

if [ "${1:-}" = --on-boat ]; then
  shift
  on_boat "$@"
  exit 0
fi

case "${1:-}" in
-h | --help)
  sed -n '2,/^set -u/p' "$0" | sed '$d;s/^# \{0,1\}//'
  exit 0
  ;;
'') die 2 'name at least one tests/<name>.test.sh' ;;
esac
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(git rev-parse --show-toplevel) || die 2 'run it from a firstmate worktree'
cd "$ROOT" || die 2 "cannot enter $ROOT"
for test in "$@"; do
  if ! [[ "$test" =~ ^tests/[A-Za-z0-9_-]+\.test\.sh$ ]] || ! git cat-file -e "HEAD:$test" 2>/dev/null; then
    die 2 "no such test in HEAD: $test"
  fi
done
[ -z "$(git status --porcelain --untracked-files=no)" ] || die 2 'commit your changes first: Boat clones HEAD'
sha=$(git rev-parse HEAD)
git fetch -q origin || die 2 'cannot reach origin'
pushed=''
# Ask origin itself: a local origin/ ref outlives its deleted branch.
while read -r head _; do
  if git merge-base --is-ancestor "$sha" "$head" 2>/dev/null; then pushed=1; fi
done < <(git ls-remote --heads origin)
[ -n "$pushed" ] || die 2 "push $sha first: Boat clones it from origin"
url=$(git config remote.origin.url | sed -E 's#^(git@|ssh://git@)github\.com[:/]#https://github.com/#')
[[ "$url" =~ ^https://github\.com/[A-Za-z0-9._/-]+$ ]] || die 2 'origin must be a GitHub repository without credentials in its address'
timeout=${FM_BOAT_SELF_TEST_TIMEOUT:-2700}
[[ "$timeout" =~ ^[0-9]+$ ]] && [ "$timeout" -ge 300 ] && [ "$timeout" -le 2700 ] || die 2 'FM_BOAT_SELF_TEST_TIMEOUT must be 300 to 2700'
scratch="$(dirname "$ROOT")/.fm-test-scratch"
mkdir -p "$scratch" || die 4 "cannot create $scratch"
out=$(mktemp -d "$scratch/boat-self-test.XXXXXX") || die 4 "cannot write to $scratch"
printf 'evidence: %s/boat\n' "$out"
exec "${FM_BOAT_RUN_BIN:-$SCRIPT_DIR/fm-boat-run.sh}" run --worktree "$ROOT" --output "$out/boat" --type large --timeout "$timeout" \
  -- bash bin/fm-boat-self-test.sh --on-boat "$sha" "$url" "$((timeout - SETUP_RESERVE))" "$@"
