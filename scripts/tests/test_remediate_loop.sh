#!/usr/bin/env bash
# Regression tests for cm_remediate_loop.sh with a stub `cm` (no network, no tokens).
# Encodes the Phase 0 finding that `cm fix` resets its workspace: uncommitted work must survive
# and stay visible to the fix through the checkpoint commit.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LOOP="${REPO_ROOT}/scripts/cm_remediate_loop.sh"
STUB_DIR="$(mktemp -d)"
WORK="$(mktemp -d)"
trap 'rm -rf "${STUB_DIR}" "${WORK}"' EXIT
cp "${REPO_ROOT}/scripts/tests/stub_cm" "${STUB_DIR}/cm"
chmod +x "${STUB_DIR}/cm"
export PATH="${STUB_DIR}:${PATH}"
export GOOGLE_CLOUD_PROJECT="stub-project"
export STUB_LOG="${WORK}/calls.log"

fail() { echo "❌ test_remediate_loop: $*" >&2; exit 1; }

# Repository with one commit, then uncommitted "vibe-coded" work: a tracked edit and an untracked new file.
new_repo() {
  local dir="${WORK}/$1"
  rm -rf "${dir}"
  mkdir -p "${dir}"
  cd "${dir}"
  git init -q
  git config user.email "tester@example.com"
  git config user.name "tester"
  echo "base" > README.md
  printf '*.tmp\n' > .gitignore
  git add README.md .gitignore
  git commit -qm "base"
  BASE_SHA="$(git rev-parse HEAD)"
  echo "user edit" >> README.md
  echo 'query = "UNSAFE"' > app.py
  # State from earlier scans: must never be committed (and must not trip git's ignored-path checks)
  mkdir -p .codemender
  echo "{}" > .codemender/state.json
}

run_loop() {
  if ! bash "${LOOP}" -b true "$@" > "${WORK}/loop.log" 2>&1; then
    cat "${WORK}/loop.log" >&2
    fail "loop exited non-zero ($*)"
  fi
}

assert_user_work_restored() {
  [ "$(git rev-parse HEAD)" = "${BASE_SHA}" ] || fail "$1: HEAD should be back at the original base"
  grep -q "user edit" README.md || fail "$1: tracked user edit was lost"
  git status --porcelain | grep -q '^ M README.md$' || fail "$1: README.md should be an unstaged change"
  git status --porcelain | grep -q '^?? app.py$' || fail "$1: app.py should be untracked again"
  ! git log --format=%s | grep -q "wip(cm)" || fail "$1: checkpoint commit should be gone"
}

# 1. Default: fix applied on top of uncommitted work, which comes back uncommitted.
new_repo default
STUB_FIX_MODE=patch run_loop f-001
assert_user_work_restored "default"
grep -q 'query = "SAFE"' app.py || fail "default: fix was not applied to the uncommitted file"

# 2. cm fix resets its workspace first (Phase 0): nothing is lost and the fix still lands.
new_repo reset
STUB_FIX_MODE=reset-then-patch run_loop f-001
assert_user_work_restored "reset-then-patch"
grep -q 'query = "SAFE"' app.py || fail "reset-then-patch: fix was not applied"

# 3. cm fix fails after a half-applied patch: the partial patch is dropped, user work is intact.
new_repo failure
STUB_FIX_MODE=fail run_loop f-001
assert_user_work_restored "fail"
[ "$(cat app.py)" = 'query = "UNSAFE"' ] || fail "fail: half-applied patch was not dropped"

# 4. --keep-commits keeps the checkpoint and the fix commit.
new_repo keep
STUB_FIX_MODE=patch run_loop --keep-commits f-001
[ "$(git rev-parse HEAD~2)" = "${BASE_SHA}" ] || fail "keep-commits: expected checkpoint + fix commits on top of base"
git log -1 --format=%s | grep -q "security(cm): fix f-001" || fail "keep-commits: missing fix commit"
git log -1 --skip=1 --format=%s | grep -q "wip(cm): checkpoint" || fail "keep-commits: missing checkpoint commit"
[ -z "$(git status --porcelain)" ] || fail "keep-commits: working tree should be clean"
! git ls-files | grep -q '^\.codemender/' || fail "keep-commits: .codemender/ state must never be committed"

# 5. Clean working tree: no checkpoint, the fix is committed on top of HEAD.
new_repo clean
git add -A
git commit -qm "feature"
FEATURE_SHA="$(git rev-parse HEAD)"
STUB_FIX_MODE=patch run_loop f-001
[ "$(git rev-parse HEAD~1)" = "${FEATURE_SHA}" ] || fail "clean: expected exactly one fix commit"
! git log --format=%s | grep -q "wip(cm)" || fail "clean: no checkpoint expected"

# 6. Fix commits contain the patch and new source files only, never CodeMender's ignore edits or stray output.
new_repo artifacts
STUB_FIX_MODE=patch-with-artifacts run_loop --keep-commits f-001
COMMITTED="$(git show --name-only --format= HEAD | sort | tr '\n' ' ')"
[ "${COMMITTED}" = "app.py sanitize.py " ] || fail "artifacts: fix commit should contain only app.py and sanitize.py, got: ${COMMITTED}"
! grep -q '\.exploit' .gitignore || fail "artifacts: .exploit/ edit of .gitignore should have been dropped"
[ ! -e lib/.gitignore ] || fail "artifacts: generated lib/.gitignore should have been removed"
[ ! -e fix.log ] || fail "artifacts: stray fix.log should not survive"

# 7. Default (diff-driven): every finding introduced by the change is fixed once, re-scanning after each fix.
new_repo diff
echo 'conn = "UNSAFE"' > db.py
: > "${STUB_LOG}"
STUB_FIND_MODE=dynamic STUB_FIX_MODE=by-id run_loop
assert_user_work_restored "diff-driven"
! grep -q 'UNSAFE' app.py || fail "diff-driven: app.py was not fixed"
! grep -q 'UNSAFE' db.py || fail "diff-driven: db.py was not fixed"
[ "$(grep -c '^fix f-app ' "${STUB_LOG}")" -eq 1 ] || fail "diff-driven: f-app should be fixed exactly once"
[ "$(grep -c '^fix f-db ' "${STUB_LOG}")" -eq 1 ] || fail "diff-driven: f-db should be fixed exactly once"
[ "$(tr -d ' \n' < .codemender/remediate-scan.json)" = "[]" ] || fail "diff-driven: the final re-scan should report no findings"

# 8. --strict reverts a fix that leaves the target in place; the finding is attempted only once.
new_repo strict
: > "${STUB_LOG}"
STUB_FIND_MODE=dynamic STUB_FIX_MODE=ineffective run_loop --strict --keep-commits
[ "$(grep -c '^fix f-app ' "${STUB_LOG}")" -eq 1 ] || fail "strict: the finding should be attempted once"
[ "$(git rev-parse HEAD~1)" = "${BASE_SHA}" ] || fail "strict: only the checkpoint commit should remain"
git log -1 --format=%s | grep -q 'wip(cm): checkpoint' || fail "strict: the ineffective fix commit should be reverted"
[ "$(cat app.py)" = 'query = "UNSAFE"' ] || fail "strict: app.py should be back to its checkpointed content"

# 9. --all-open fixes actionable findings from the local state database (stub report: f-001 VERIFIED, f-002 DISMISSED).
new_repo all_open
: > "${STUB_LOG}"
STUB_FIX_MODE=patch run_loop --all-open
assert_user_work_restored "all-open"
grep -q 'query = "SAFE"' app.py || fail "all-open: fix was not applied"
grep -q '^fix f-001 ' "${STUB_LOG}" || fail "all-open: the VERIFIED finding f-001 should be fixed"
! grep -q '^fix f-002 ' "${STUB_LOG}" || fail "all-open: the DISMISSED finding f-002 should be skipped"

# 10. Flags after -- reach every cm fix call; --export is refused because it is not a fix run.
new_repo passthrough
: > "${STUB_LOG}"
STUB_FIX_MODE=patch run_loop f-001 -- --model gemini-4-argon --no-cache
grep -q '^fix f-001 .* -y --model gemini-4-argon --no-cache' "${STUB_LOG}" || fail "passthrough: cm fix flags missing: $(grep '^fix' "${STUB_LOG}")"
assert_user_work_restored "passthrough"
if bash "${LOOP}" -b true f-001 -- --export s-1 > /dev/null 2>&1; then fail "passthrough: --export should be refused"; fi

# 11. Without -b, the outer gate runs build.command from config.yaml as YAML reads it (escaped double quotes or single
#     quotes), and a no-op "true" falls through to probing the project instead of disabling the gate.
gate_case() {
  new_repo "gate_$1"
  printf 'build:\n  command: %s\n' "$2" > .codemender/config.yaml
  if ! STUB_FIX_MODE=patch bash "${LOOP}" f-001 > "${WORK}/loop.log" 2>&1; then
    cat "${WORK}/loop.log" >&2
    fail "gate $1: loop exited non-zero"
  fi
}
gate_case double '"cd \"$(git rev-parse --show-toplevel)\" && touch outer-gate.tmp"'
[ -e outer-gate.tmp ] || fail "gate double: the escaped build.command did not run: $(grep 'hard gate' "${WORK}/loop.log")"
grep -q 'query = "SAFE"' app.py || fail "gate double: the fix should pass the outer gate"
gate_case single "'cd \"\$(git rev-parse --show-toplevel)\" && touch outer-gate.tmp'"
[ -e outer-gate.tmp ] || fail "gate single: the single-quoted build.command did not run: $(grep 'hard gate' "${WORK}/loop.log")"
gate_case noop '"true"'
grep -q 'hard gate: ' "${WORK}/loop.log" || fail "gate noop: the outer gate did not run"
! grep -q 'hard gate: true$' "${WORK}/loop.log" || fail "gate noop: a no-op build.command must not disable the outer gate"

# 12. cm 0.17.0+ gets --no-reset on every cm fix call (so it never resets the workspace); cm 0.16.0 doesn't (unknown flag).
new_repo noreset
: > "${STUB_LOG}"
STUB_CM_VERSION=0.17.0 STUB_FIX_MODE=reset-then-patch run_loop f-001 -- --no-cache
grep -q '^fix f-001 .* -y --no-reset --no-cache' "${STUB_LOG}" || fail "no-reset: cm 0.17.0 should get --no-reset: $(grep '^fix' "${STUB_LOG}")"
assert_user_work_restored "no-reset"
grep -q 'query = "SAFE"' app.py || fail "no-reset: fix was not applied"
new_repo noreset_016
: > "${STUB_LOG}"
STUB_FIX_MODE=patch run_loop f-001
! grep -q -- '--no-reset' "${STUB_LOG}" || fail "no-reset: cm 0.16.0 must not get --no-reset"

# 13. Untracked *.sarif reports stay out of the checkpoint, and the loop's cleanup doesn't delete them either.
new_repo sarif
echo '{"runs": []}' > results.sarif
STUB_CM_VERSION=0.17.0 STUB_FIX_MODE=fail run_loop f-001
assert_user_work_restored "sarif"
[ -f results.sarif ] || fail "sarif: the untracked results.sarif report was deleted"
git status --porcelain | grep -q '^?? results.sarif$' || fail "sarif: results.sarif should stay untracked"

# 14. cm 0.21.0+: build.command from config.yaml runs once through `cm build` (in the sandbox) before the first cm fix.
preflight_config() { printf 'build:\n  command: "echo build"\n' > .codemender/config.yaml; }
new_repo preflight
preflight_config
echo 'conn = "UNSAFE"' > db.py
: > "${STUB_LOG}"
STUB_CM_VERSION=0.21.0 STUB_FIX_MODE=by-id run_loop f-app f-db
[ "$(grep -c '^build ' "${STUB_LOG}")" -eq 1 ] || fail "preflight: cm build should run exactly once: $(grep -E '^(build|fix) ' "${STUB_LOG}")"
[ "$(grep -E '^(build|fix) ' "${STUB_LOG}" | head -n 1 | cut -d' ' -f1)" = "build" ] || fail "preflight: cm build should run before the first cm fix"
grep '^build ' "${STUB_LOG}" | grep -q -- '--force' || fail "preflight: cm build needs --force to run without a prompt"
grep -q 'passes in the sandbox' "${WORK}/loop.log" || fail "preflight: missing the success message"
! grep -q 'UNSAFE' app.py || fail "preflight: app.py was not fixed"
! grep -q 'UNSAFE' db.py || fail "preflight: db.py was not fixed"
assert_user_work_restored "preflight"

# 15. A build that fails in the sandbox stops the loop with exit 2 before any cm fix, and the user's work comes back.
new_repo preflight_fail
preflight_config
: > "${STUB_LOG}"
rc=0
STUB_CM_VERSION=0.21.0 STUB_BUILD_MODE=fail bash "${LOOP}" -b true f-001 > "${WORK}/loop.log" 2>&1 || rc=$?
[ "${rc}" -eq 2 ] || { cat "${WORK}/loop.log" >&2; fail "preflight-fail: expected exit 2, got ${rc}"; }
! grep -q '^fix ' "${STUB_LOG}" || fail "preflight-fail: cm fix must not run after a failed preflight"
grep -q 'fails in CodeMender' "${WORK}/loop.log" || fail "preflight-fail: missing the failure message"
grep -q 'Could not resolve host' "${WORK}/loop.log" || fail "preflight-fail: the build output should be shown"
assert_user_work_restored "preflight-fail"
[ "$(cat app.py)" = 'query = "UNSAFE"' ] || fail "preflight-fail: app.py should be unchanged"

# 16. No preflight with --no-build-preflight, before cm 0.21.0 (whose builds didn't use the sandbox), or with a no-op
#     build.command.
new_repo preflight_skip
preflight_config
: > "${STUB_LOG}"
STUB_CM_VERSION=0.21.0 STUB_BUILD_MODE=fail STUB_FIX_MODE=patch run_loop --no-build-preflight f-001
! grep -q '^build ' "${STUB_LOG}" || fail "preflight-skip: --no-build-preflight should skip cm build"
grep -q '^fix f-001 ' "${STUB_LOG}" || fail "preflight-skip: cm fix should run"
new_repo preflight_020
preflight_config
: > "${STUB_LOG}"
STUB_CM_VERSION=0.20.0 STUB_BUILD_MODE=fail STUB_FIX_MODE=patch run_loop f-001
! grep -q '^build ' "${STUB_LOG}" || fail "preflight-0.20.0: no preflight before cm 0.21.0"
new_repo preflight_noop
printf 'build:\n  command: "true"\n' > .codemender/config.yaml
: > "${STUB_LOG}"
STUB_CM_VERSION=0.21.0 STUB_BUILD_MODE=fail STUB_FIX_MODE=patch run_loop f-001
! grep -q '^build ' "${STUB_LOG}" || fail "preflight-noop: a no-op build.command needs no preflight"

# 17. cm 0.22.0: cm build failure (exit 2 in cm) still stops the preflight with exit 2, and wrapped {"incomplete": true,
#     "findings": [...]} diff reports parse cleanly in Python without AttributeError.
new_repo preflight_022
preflight_config
: > "${STUB_LOG}"
rc=0
STUB_CM_VERSION=0.22.0 STUB_BUILD_MODE=fail bash "${LOOP}" -b true f-001 > "${WORK}/loop.log" 2>&1 || rc=$?
[ "${rc}" -eq 2 ] || { cat "${WORK}/loop.log" >&2; fail "preflight-0.22.0: expected exit 2, got ${rc}"; }
! grep -q '^fix ' "${STUB_LOG}" || fail "preflight-0.22.0: cm fix must not run after a failed preflight"
assert_user_work_restored "preflight-0.22.0"

new_repo wrapped_022
: > "${STUB_LOG}"
STUB_CM_VERSION=0.22.0 STUB_FIND_MODE=dynamic-wrapped STUB_FIX_MODE=by-id run_loop
assert_user_work_restored "wrapped-0.22.0"
! grep -q 'UNSAFE' app.py || fail "wrapped-0.22.0: app.py was not fixed when report was an object wrapper"

echo "✅ cm_remediate_loop.sh tests passed (17 scenarios with stub cm: checkpoint, staging, diff-driven targets, strict gate, cm fix flags, outer gate from config, --no-reset, *.sarif, sandbox build preflight, cm 0.22.0)"
