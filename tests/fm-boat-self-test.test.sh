#!/usr/bin/env bash
# fm-boat-self-test.sh: what it refuses to start, and how the Boat side reports
# each test. The machine's installers are stubs; the clone and the tests are real.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-boat-self-test)
SELF_TEST="$ROOT/bin/fm-boat-self-test.sh"

STUBS="$TMP_ROOT/stubs"
mkdir -p "$STUBS"
for tool in sudo apt-get add-apt-repository npm curl claude codex kimi; do
  printf '#!/bin/sh\nexit 0\n' >"$STUBS/$tool"
done
printf '#!/bin/sh\necho 4\n' >"$STUBS/nproc"
printf '#!/bin/sh\ncat >/dev/null\n' >"$STUBS/tar"
# shellcheck disable=SC2016 # the stub expands its own arguments
printf '#!/bin/sh\nsleep "${FAKE_TIMEOUT_SLEEP:-0}"\n[ -z "${FAKE_TIMEOUT_EXIT:-}" ] || exit "$FAKE_TIMEOUT_EXIT"\nshift 2\nexec "$@"\n' >"$STUBS/timeout"
chmod +x "$STUBS"/*

REPO="$TMP_ROOT/repo"
mkdir -p "$REPO/bin" "$REPO/tests"
printf '#!/bin/sh\nexit 0\n' | tee "$REPO/bin/fm-install-shellcheck.sh" >"$REPO/bin/fm-install-actionlint.sh"
chmod +x "$REPO"/bin/*
fixture() { printf '%s\n' "$2" >"$REPO/tests/$1.test.sh"; }
fixture good 'echo "ok - one"; echo "ok - two"'
fixture bad 'echo "ok - one"; echo "not ok - broken thing"; exit 1'
fixture gate 'echo "skip: live: codex absent"'
fixture partial 'echo "ok - one"; echo "# skip - needs a non-root user"; echo "ok - skipped: tasks-axi unavailable"'
fixture wordings 'cat <<END
ok - Darwin-only test: stat; skipping on Linux
not run - foreign-owner fixture requires chown privilege
ok - SKIP (host cannot enforce the envelope): kill check
ok - # skip: no upstream remote
ok - skipped (tasks-axi is not installed)
ok - zsh matching skipped (zsh not found)
ok - agent view helper skipped, python3 not found
ok - herdr idle test skipped without jq
ok - refuses a symlink (skipped as root)
ok - shellcheck not installed, skipping
# pi: skipped (no --approve support)
# kimi not installed; its carrier selection is UNVERIFIED by this run
ok - ledger permission errors skipped (root ignores file modes)
ok - locale check skipped where ps is unsupported
ok - unreadable status check skipped: root reads mode-000 files
ok - skipped the Orca capacity case (node is not installed)
note: claude not installed; skipping the real-agent check
# unverified native loader: codex is not installed on this machine
skip-runner: x is not installed, so its pin check was not exercised
END'
fixture mentions 'echo "ok - no-origin clone is skipped (benign), not flagged STUCK"; echo "ok - silent rows skipped, bounded replay"; echo "ok - a pooled worktree launches as-is, skipping the freshness gate"'
# shellcheck disable=SC2016 # the fixture expands these when it runs
fixture locale 'echo "ok - $LC_ALL lock=${FM_BUILD_LOCK_BYPASS:-unset}"; [ "$LC_ALL" = C.UTF-8 ] && [ "$FM_BUILD_LOCK_BYPASS" = 1 ]'
# shellcheck disable=SC2016
fixture fm-nm-test-contract '[ -z "${FM_BUILD_LOCK_BYPASS:-}" ] && echo "ok - no bypass"'
fixture fm-harness-liveness-drift-live-e2e 'echo "ok - must never run behind a wrapper"'
fixture fm-quota-wall-banners-live-e2e 'echo "ok - banners read"'
fm_git_identity test test@example.invalid
git init -q -b main "$REPO"
git -C "$REPO" add -A
git -C "$REPO" commit -qm fixture || fail "fixture repository failed"
SHA=$(git -C "$REPO" rev-parse HEAD)

on_boat() {  # <seconds> <name>...
  local seconds=$1 home tests=() name
  shift
  for name in "$@"; do tests+=("tests/$name.test.sh"); done
  home=$(mktemp -d "$TMP_ROOT/home.XXXXXX")
  (unset FM_BUILD_LOCK_BYPASS; HOME="$home" PATH="$STUBS:$PATH" "$SELF_TEST" --on-boat "$SHA" "$REPO" "$seconds" "${tests[@]}" 2>&1)
}

out=$(on_boat 600 good locale fm-nm-test-contract)
expect_code 0 $? "all passing tests exit 0"$'\n'"$out"
assert_contains "$out" 'passed: tests/good.test.sh: 2 checks' "a passing test is reported with its checks"
assert_contains "$out" "result: 3 passed, 0 failed, 0 not fully run, of 3 tests at $SHA" "the result names the counts and the commit"
pass "passing tests run from a clone, in UTF-8, with the lock bypass for all but the contract test"

out=$(on_boat 600 good gate partial fm-harness-liveness-drift-live-e2e)
expect_code 3 $? "tests that did not fully run exit 3"$'\n'"$out"
assert_contains "$out" 'not run: tests/gate.test.sh: skip: live: codex absent' "a skipped file is not run"
assert_contains "$out" 'not run: tests/partial.test.sh: # skip - needs a non-root user' "a skipped case is not run"
assert_contains "$out" 'not run: tests/partial.test.sh: ok - skipped: tasks-axi unavailable' "a skip reported as ok is not run"
assert_contains "$out" 'not run: tests/fm-harness-liveness-drift-live-e2e.test.sh: kimi is a shell launcher here' "a wrapped tool is not run"
assert_not_contains "$out" 'passed: tests/partial' "a test with a skipped case never counts as passed"
assert_contains "$out" 'result: 1 passed, 0 failed, 3 not fully run, of 4 tests' "the counts separate passed from not run"
pass "a skipped, partly skipped or unsupported test says why and never looks green"

out=$(on_boat 600 fm-quota-wall-banners-live-e2e)
expect_code 3 $? "a wrapped claude exits 3"$'\n'"$out"
assert_contains "$out" 'not run: tests/fm-quota-wall-banners-live-e2e.test.sh: claude is a shell launcher here' "a wrapped claude is not run"
printf '#!/usr/bin/env node\n' >"$STUBS/claude"
out=$(on_boat 600 fm-quota-wall-banners-live-e2e)
expect_code 0 $? "the vendor's own claude runs the test"$'\n'"$out"
pass "a test that reads a vendor program runs only when that program is not behind a shell launcher"

out=$(on_boat 600 wordings mentions)
expect_code 3 $? "every skip wording exits 3"$'\n'"$out"
[ "$(grep -c '^not run: tests/wordings' <<<"$out")" -eq 19 ] || fail "a skip wording was missed"$'\n'"$out"
assert_contains "$out" 'passed: tests/mentions.test.sh: 3 checks' "a check about skipping is not itself a skip"
[ "$(grep -c '^    mentions: ' <<<"$out")" -eq 3 ] || fail "a line that mentions a skip was hidden"$'\n'"$out"
pass "every skip wording the tests use is recognized, and other mentions stay visible"

out=$(on_boat 600 good bad gate)
expect_code 1 $? "a failed test exits 1"$'\n'"$out"
assert_contains "$out" 'FAILED: tests/bad.test.sh: exit 1' "a failing test is named"
assert_contains "$out" 'not ok - broken thing' "a failing test shows its failure"
pass "a failing test wins over tests that did not run"

out=$(on_boat 0 good)
expect_code 3 $? "a test without time left exits 3"$'\n'"$out"
assert_contains "$out" 'not run: tests/good.test.sh: no time left' "a test without time left is not run"
for code in 124 137; do
  out=$(FAKE_TIMEOUT_SLEEP=14 FAKE_TIMEOUT_EXIT=$code on_boat 14 good)
  expect_code 3 $? "a test cut off by the end of the run exits 3"$'\n'"$out"
  assert_contains "$out" 'no time left' "a test cut off by the end of the run is not run"
done
out=$(FAKE_TIMEOUT_EXIT=137 on_boat 300 good)
expect_code 1 $? "a test killed before the end of the run fails"$'\n'"$out"
out=$(FAKE_TIMEOUT_EXIT=124 on_boat 2000 good)
expect_code 1 $? "a test over its own limit fails"$'\n'"$out"
assert_contains "$out" 'FAILED: tests/good.test.sh: exit 124' "a test over its own limit failed"
pass "running out of time is not run, and a test over its own limit failed"

out=$(SHA=0123456789012345678901234567890123456789 on_boat 600 good)
expect_code 4 $? "a missing commit is a setup failure"$'\n'"$out"
pass "a commit the clone does not have is a setup failure"

work="$TMP_ROOT/work"
git clone -q "$REPO" "$work" || fail "fixture clone failed"
git -C "$work" config url."$REPO".insteadOf https://github.com/example/firstmate.git
git -C "$work" remote set-url origin https://github.com/example/firstmate.git
# shellcheck disable=SC2016 # the stub expands its own arguments
printf '#!/bin/sh\nprintf "%%s\\n" "$@" >"%s"\n' "$TMP_ROOT/argv" >"$STUBS/boat-run"
chmod +x "$STUBS/boat-run"
start() { (cd "$work" && FM_BOAT_RUN_BIN="$STUBS/boat-run" "$SELF_TEST" "$@" 2>&1); }

out=$(start tests/good.test.sh)
expect_code 0 $? "a pushed clean commit starts"$'\n'"$out"
assert_grep "$SHA" "$TMP_ROOT/argv" "Boat gets the exact commit"
assert_grep 'https://github.com/example/firstmate.git' "$TMP_ROOT/argv" "Boat gets the public address"
rm "$TMP_ROOT/argv"
refuse() {  # <text> <args>...
  local text=$1
  shift
  out=$(start "$@")
  expect_code 2 $? "expected a refusal: $text"$'\n'"$out"
  assert_contains "$out" "$text" "the refusal says why"
  [ ! -e "$TMP_ROOT/argv" ] || fail "a refused run started Boat: $text"
}
refuse 'name at least one'
refuse 'no such test' tests/absent.test.sh
refuse 'no such test' '../good.test.sh'
echo : >"$work/tests/untracked.test.sh"
refuse 'no such test in HEAD' tests/untracked.test.sh
echo changed >>"$work/tests/good.test.sh"
refuse 'commit your changes first' tests/good.test.sh
git -C "$work" commit -qam local
refuse 'push ' tests/good.test.sh
git -C "$work" reset -q --hard origin/main
git -C "$work" checkout -qb gone
git -C "$work" commit -q --allow-empty -m gone
git -C "$work" push -q origin gone
git -C "$REPO" branch -qD gone
refuse 'push ' tests/good.test.sh
git -C "$work" checkout -q main
git -C "$work" config url."$REPO".insteadOf https://user:secret@github.com/example/firstmate.git
git -C "$work" remote set-url origin https://user:secret@github.com/example/firstmate.git
refuse 'without credentials' tests/good.test.sh
assert_not_contains "$out" secret "the refusal does not print the credential"
pass "it starts only a clean, pushed commit from an address without credentials"
