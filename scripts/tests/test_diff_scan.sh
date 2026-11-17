#!/usr/bin/env bash
# Regression tests for cm_diff_scan.sh with a stub `cm` (no network, no tokens).
# Covers the Phase 0 findings: untracked files are invisible to `cm find --diff` unless registered with
# `git add -N`, and exit code 1 means "findings" only when a report was written.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCAN="${REPO_ROOT}/scripts/cm_diff_scan.sh"
STUB_DIR="$(mktemp -d)"
WORK="$(mktemp -d)"
trap 'rm -rf "${STUB_DIR}" "${WORK}"' EXIT
cp "${REPO_ROOT}/scripts/tests/stub_cm" "${STUB_DIR}/cm"
chmod +x "${STUB_DIR}/cm"
export PATH="${STUB_DIR}:${PATH}"
export GOOGLE_CLOUD_PROJECT="stub-project"
export STUB_LOG="${WORK}/calls.log"
export STUB_DIFF_SNAPSHOT="${WORK}/diff_snapshot.txt"

fail() { echo "❌ test_diff_scan: $*" >&2; exit 1; }

new_repo() {
  local dir="${WORK}/$1"
  rm -rf "${dir}"
  mkdir -p "${dir}"
  cd "${dir}"
  git init -q
  git config user.email "tester@example.com"
  git config user.name "tester"
  printf 'print("hello")\n' > main.py
  echo "docs" > README.md
  git add main.py README.md
  git commit -qm "base"
  : > "${STUB_LOG}"
  rm -f "${STUB_DIFF_SNAPSHOT}"
}

# Runs the scanner and stores its exit code in RC and its output in OUT.
scan() {
  set +e
  OUT="$(bash "${SCAN}" "$@" 2>&1)"
  RC=$?
  set -e
}

find_call() { grep '^find ' "${STUB_LOG}" || true; }

# 1. Nothing changed: no scan, exit 0.
new_repo clean
scan
[ "${RC}" -eq 0 ] || fail "clean: expected exit 0, got ${RC}: ${OUT}"
[ -z "$(find_call)" ] || fail "clean: cm should not be called"

# 2. Only non-source files changed: skipped without calling cm.
new_repo docs
echo "more docs" >> README.md
scan
[ "${RC}" -eq 0 ] || fail "docs: expected exit 0, got ${RC}"
[ -z "$(find_call)" ] || fail "docs: cm should not be called for non-source changes"
! git status --porcelain | grep -q '\.codemender' || fail "docs: .codemender/ must be ignored via .git/info/exclude"

# 3. Working scope: the untracked new file is visible to git diff during the scan and untracked again afterwards.
new_repo working
echo 'query = "UNSAFE"' > app.py
printf 'print("changed")\n' > main.py
STUB_FIND_MODE=clean scan
[ "${RC}" -eq 0 ] || fail "working: expected exit 0, got ${RC}: ${OUT}"
find_call | grep -q -- '--diff ' || fail "working: expected --diff"
! find_call | grep -q -- '--staged' || fail "working: --staged not expected"
grep -qx 'app.py' "${STUB_DIFF_SNAPSHOT}" || fail "working: untracked app.py was not visible to git diff during the scan"
git status --porcelain | grep -qx '?? app.py' || fail "working: app.py should be untracked again"
[ ! -e .codemender/.diff_scan_intent_to_add ] || fail "working: intent-to-add record should be removed"
[ -f .codemender/last-diff-scan.meta ] || fail "working: meta file missing"

# 4. Blocking findings: exit 1, introduced and legacy findings are reported separately.
STUB_FIND_MODE=findings scan
[ "${RC}" -eq 1 ] || fail "findings: expected exit 1, got ${RC}"
printf '%s\n' "${OUT}" | grep -q 'introduced or affected by this change: 1' || fail "findings: missing introduced summary"
printf '%s\n' "${OUT}" | grep -q 'f-100abc' || fail "findings: missing introduced finding id"
printf '%s\n' "${OUT}" | grep -q 'untouched code (never block): 1' || fail "findings: missing legacy summary"
git status --porcelain | grep -qx '?? app.py' || fail "findings: app.py should be untracked again"
grep -qx 'exit_code=1' .codemender/last-diff-scan.meta || fail "findings: the meta file should record exit code 1"

# 5. Tool error without a report: exit 2.
STUB_FIND_MODE=error scan
[ "${RC}" -eq 2 ] || fail "error: expected exit 2, got ${RC}"
git status --porcelain | grep -qx '?? app.py' || fail "error: app.py should be untracked again"

# 6. Staged scope: only staged changes, no intent-to-add.
new_repo staged
printf 'print("staged")\n' > main.py
git add main.py
echo 'query = "UNSAFE"' > app.py
STUB_FIND_MODE=clean scan --scope staged
[ "${RC}" -eq 0 ] || fail "staged: expected exit 0, got ${RC}: ${OUT}"
find_call | grep -q -- '--diff --staged' || fail "staged: expected --diff --staged"
! grep -qx 'app.py' "${STUB_DIFF_SNAPSHOT}" || fail "staged: untracked files must not be registered"
# The meta file identifies the scanned content, so the git hook can reuse the result.
for line in 'scope=staged' 'path=.' "head=$(git rev-parse HEAD)" "tree=$(git write-tree)" 'fail_on=CRITICAL,HIGH' 'exit_code=0'; do
  grep -qxF "${line}" .codemender/last-diff-scan.meta || fail "staged: the meta file should contain ${line}"
done

# 7. Auto scope picks staged when only staged changes exist.
new_repo auto_staged
printf 'print("staged")\n' > main.py
git add main.py
STUB_FIND_MODE=clean scan
find_call | grep -q -- '--diff --staged' || fail "auto: expected the staged scope"

# 8. Recovery: an intent-to-add entry left behind by an interrupted run is undone.
new_repo recovery
echo 'query = "UNSAFE"' > app.py
git add -N app.py
mkdir -p .codemender
printf 'app.py\0' > .codemender/.diff_scan_intent_to_add
echo "notes" > notes.txt
scan --scope staged
git status --porcelain | grep -qx '?? app.py' || fail "recovery: leftover intent-to-add entry was not undone"

# 9. last-commit and branch scopes pass the right reference; an empty --fail-on only reports.
new_repo refs
BASE_SHA="$(git rev-parse HEAD)"
printf 'print("feature")\n' > main.py
git commit -qam "feature"
STUB_FIND_MODE=clean scan --scope last-commit --fail-on ""
find_call | grep -q -- '--diff=HEAD~1' || fail "last-commit: expected --diff=HEAD~1"
find_call | grep -q -- '--fail-on= ' || fail "last-commit: expected an empty --fail-on"
: > "${STUB_LOG}"
STUB_FIND_MODE=clean scan --scope branch --base "${BASE_SHA}"
find_call | grep -q -- "--diff=${BASE_SHA}" || fail "branch: expected --diff=<merge base>"

# 10. Flags after -- reach cm find; flags the script owns and safety-boundary flags are refused without calling cm.
: > "${STUB_LOG}"
STUB_FIND_MODE=clean scan --scope last-commit -- --model gemini-4-argon --diff-max-neighbors 20 --fail-on-truncation
[ "${RC}" -eq 0 ] || fail "passthrough: expected exit 0, got ${RC}: ${OUT}"
find_call | grep -q -- '--model gemini-4-argon --diff-max-neighbors 20 --fail-on-truncation' || fail "passthrough: extra flags missing: $(find_call)"
for refused in --output=x.json --staged --unrestricted --sandbox=false --allow-all-paths --allow-all-commands=true -y --dry-run --validate; do
  : > "${STUB_LOG}"
  scan --scope last-commit -- "${refused}"
  [ "${RC}" -eq 2 ] || fail "passthrough: ${refused} should be refused with exit 2, got ${RC}"
  [ -z "$(find_call)" ] || fail "passthrough: cm should not run with ${refused}"
done

# 11. A file job failed (cm marks the scan INCOMPLETE but exits 0): not a clean result, so exit 2 and no reusable meta.
rm -f .codemender/last-diff-scan.meta
STUB_FIND_MODE=incomplete scan --scope last-commit
[ "${RC}" -eq 2 ] || fail "incomplete: expected exit 2, got ${RC}: ${OUT}"
printf '%s\n' "${OUT}" | grep -q 'INCOMPLETE' || fail "incomplete: missing INCOMPLETE message"
[ ! -e .codemender/last-diff-scan.meta ] || fail "incomplete: no meta file should be written"

# 12. A cm 0.17.0 setup failure (exit 20, config) is a tool error: exit 2 with a hint for that layer; --help shows the
#     whole header.
STUB_FIND_MODE=config-error scan --scope last-commit
[ "${RC}" -eq 2 ] || fail "config-error: expected exit 2, got ${RC}: ${OUT}"
printf '%s\n' "${OUT}" | grep -q 'exit 20.*configuration' || fail "config-error: missing configuration hint: ${OUT}"
bash "${SCAN}" --help | tail -n 1 | grep -q 'The JSON report is written' || fail "usage: --help should end with the report line"

# 13. An option without its value is a usage error (exit 2) instead of an endless loop.
for opt in --depth --scope --fail-on -c; do
  set +e
  OUT="$(timeout 10 bash "${SCAN}" "${opt}" 2>&1)"
  RC=$?
  set -e
  [ "${RC}" -eq 2 ] || fail "missing value: ${opt} without a value should exit 2, got ${RC}"
  printf '%s\n' "${OUT}" | grep -q -- "${opt} needs a value" || fail "missing value: no message for ${opt}: ${OUT}"
done

# 14. --depth follows the installed cm: passed as --diff-depth up to cm 0.17.0; with cm 0.18.0 (which removed that flag),
#     --depth 1 is dropped and a larger depth is refused without calling cm, so a narrower scan never looks clean.
new_repo depth
printf 'print("changed")\n' > main.py
: > "${STUB_LOG}"
STUB_CM_VERSION=0.17.0 STUB_FIND_MODE=clean scan --depth 2
[ "${RC}" -eq 0 ] || fail "depth 0.17.0: expected exit 0, got ${RC}: ${OUT}"
find_call | grep -q -- '--diff-depth 2' || fail "depth 0.17.0: expected --diff-depth 2: $(find_call)"
: > "${STUB_LOG}"
STUB_CM_VERSION=0.18.0 STUB_FIND_MODE=clean scan --depth 1
[ "${RC}" -eq 0 ] || fail "depth 1 on 0.18.0: expected exit 0, got ${RC}: ${OUT}"
[ -n "$(find_call)" ] || fail "depth 1 on 0.18.0: the scan should run"
! find_call | grep -q -- '--diff-depth' || fail "depth 1 on 0.18.0: --diff-depth must not reach cm: $(find_call)"
printf '%s\n' "${OUT}" | grep -q -- '--depth 1 is already its behavior' || fail "depth 1 on 0.18.0: missing note: ${OUT}"
: > "${STUB_LOG}"
STUB_CM_VERSION=0.18.0 STUB_FIND_MODE=clean scan --depth 2
[ "${RC}" -eq 2 ] || fail "depth 2 on 0.18.0: expected exit 2, got ${RC}: ${OUT}"
[ -z "$(find_call)" ] || fail "depth 2 on 0.18.0: cm should not run"
printf '%s\n' "${OUT}" | grep -q 'cm 0.18.0 has no --diff-depth (removed in 0.18.0)' || fail "depth 2 on 0.18.0: missing explanation: ${OUT}"
printf '%s\n' "${OUT}" | grep -q -- '--diff-max-neighbors' || fail "depth 2 on 0.18.0: missing alternative: ${OUT}"
git status --porcelain | grep -qx ' M main.py' || fail "depth 2 on 0.18.0: the working tree should be unchanged"
: > "${STUB_LOG}"
STUB_CM_VERSION=0.21.0 STUB_FIND_MODE=clean scan --depth 2
[ "${RC}" -eq 2 ] || fail "depth 2 on 0.21.0: expected exit 2, got ${RC}: ${OUT}"
printf '%s\n' "${OUT}" | grep -q 'cm 0.21.0 has no --diff-depth (removed in 0.18.0)' || fail "depth 2 on 0.21.0: the note must name the release that removed it: ${OUT}"
for bad in abc 0 1.5; do
  : > "${STUB_LOG}"
  scan --depth "${bad}"
  [ "${RC}" -eq 2 ] || fail "depth ${bad}: expected exit 2, got ${RC}"
  [ -z "$(find_call)" ] || fail "depth ${bad}: cm should not run"
done

# 15. A flag that the installed cm rejects (cm 0.18.0 and --diff-depth after --) is a tool error: exit 2 with cm's own
#     error line and a pointer to `cm find --help`, not the credentials hint.
: > "${STUB_LOG}"
rm -f .codemender/last-diff-scan.meta
STUB_CM_VERSION=0.18.0 STUB_FIND_MODE=clean scan -- --diff-depth 2
[ "${RC}" -eq 2 ] || fail "unknown flag: expected exit 2, got ${RC}: ${OUT}"
printf '%s\n' "${OUT}" | grep -q 'cm said: unknown flag: --diff-depth' || fail "unknown flag: missing cm error line: ${OUT}"
printf '%s\n' "${OUT}" | grep -q 'removed --diff-depth' || fail "unknown flag: missing removal note: ${OUT}"
printf '%s\n' "${OUT}" | grep -q 'find --help' || fail "unknown flag: missing find --help pointer: ${OUT}"
[ ! -e .codemender/last-diff-scan.meta ] || fail "unknown flag: no meta file should be written"

# 16. cm 0.18.0's --dry-run and the interactive --validate never reach cm through this script: a scope preview must not
#     pass for a clean scan.
: > "${STUB_LOG}"
STUB_CM_VERSION=0.18.0 scan -- --dry-run
[ "${RC}" -eq 2 ] || fail "dry-run passthrough: expected exit 2, got ${RC}"
printf '%s\n' "${OUT}" | grep -q 'scope preview' || fail "dry-run passthrough: missing explanation: ${OUT}"
[ -z "$(find_call)" ] || fail "dry-run passthrough: cm should not run"

# 17. cm exits 0 but writes something other than a findings array (here a scope-preview object): nothing was verified,
#     so exit 2 and no reusable meta.
rm -f .codemender/last-diff-scan.meta
STUB_FIND_MODE=object-report scan
[ "${RC}" -eq 2 ] || fail "object report: expected exit 2, got ${RC}: ${OUT}"
printf '%s\n' "${OUT}" | grep -q "isn't a findings report" || fail "object report: missing explanation: ${OUT}"
! printf '%s\n' "${OUT}" | grep -q 'No blocking findings' || fail "object report: must not claim a clean result: ${OUT}"
[ ! -e .codemender/last-diff-scan.meta ] || fail "object report: no meta file should be written"

# 18. cm exits 0 without writing a report: cm's verdict is reported, but nothing is recorded for the git hook to reuse.
STUB_FIND_MODE=no-report scan
[ "${RC}" -eq 0 ] || fail "no report: expected exit 0, got ${RC}: ${OUT}"
printf '%s\n' "${OUT}" | grep -q 'wrote no report' || fail "no report: missing note: ${OUT}"
[ ! -e .codemender/last-diff-scan.meta ] || fail "no report: no meta file should be written"

# 19. --dry-run (cm 0.18.0) previews the scope without touching the findings report or its .meta: the preview goes to
#     last-diff-scan.dry-run.json, and exit 0 means "previewed", not "clean".
new_repo dryrun
printf 'print("staged")\n' > main.py
git add main.py
STUB_CM_VERSION=0.18.0 STUB_FIND_MODE=clean scan --scope staged
[ "${RC}" -eq 0 ] || fail "dry-run setup: expected exit 0, got ${RC}: ${OUT}"
cp .codemender/last-diff-scan.json "${WORK}/report.before"
cp .codemender/last-diff-scan.meta "${WORK}/meta.before"
: > "${STUB_LOG}"
STUB_CM_VERSION=0.18.0 STUB_FIND_MODE=findings scan --scope staged --dry-run
[ "${RC}" -eq 0 ] || fail "dry-run: expected exit 0, got ${RC}: ${OUT}"
find_call | grep -q -- '--diff --staged' || fail "dry-run: expected the staged scope: $(find_call)"
find_call | grep -q -- '--dry-run' || fail "dry-run: expected --dry-run: $(find_call)"
printf '%s\n' "${OUT}" | grep -q 'Dry run only' || fail "dry-run: missing dry-run note: ${OUT}"
! printf '%s\n' "${OUT}" | grep -q 'No blocking findings' || fail "dry-run: must not claim a clean result: ${OUT}"
cmp -s "${WORK}/report.before" .codemender/last-diff-scan.json || fail "dry-run: the findings report must stay untouched"
cmp -s "${WORK}/meta.before" .codemender/last-diff-scan.meta || fail "dry-run: the .meta file must stay untouched"
grep -q '"project_root"' .codemender/last-diff-scan.dry-run.json || fail "dry-run: preview file missing"

# 20. A working-scope dry run sees untracked files too, and restores them afterwards.
echo 'query = "UNSAFE"' > app.py
STUB_CM_VERSION=0.18.0 scan --dry-run
[ "${RC}" -eq 0 ] || fail "dry-run working: expected exit 0, got ${RC}: ${OUT}"
grep -qx 'app.py' "${STUB_DIFF_SNAPSHOT}" || fail "dry-run working: the untracked app.py was not in the preview"
git status --porcelain | grep -qx '?? app.py' || fail "dry-run working: app.py should be untracked again"

# 21. --dry-run needs cm 0.18.0 or later.
: > "${STUB_LOG}"
STUB_CM_VERSION=0.17.0 scan --dry-run
[ "${RC}" -eq 2 ] || fail "dry-run on 0.17.0: expected exit 2, got ${RC}: ${OUT}"
printf '%s\n' "${OUT}" | grep -q 'needs cm 0.18.0' || fail "dry-run on 0.17.0: missing explanation: ${OUT}"
[ -z "$(find_call)" ] || fail "dry-run on 0.17.0: cm should not run"

# 22. cm 0.22.0 budget stop (exit 50 with {"incomplete": true, ...}): exits 2 without writing .meta, naming the budget.
new_repo budget
printf 'print("changed")\n' > main.py
STUB_CM_VERSION=0.22.0 STUB_FIND_MODE=budget-stop scan -- --duration 5m
[ "${RC}" -eq 2 ] || fail "budget-stop: expected exit 2, got ${RC}: ${OUT}"
printf '%s\n' "${OUT}" | grep -q '1 unanalyzed file' || fail "budget-stop: missing unanalyzed count: ${OUT}"
printf '%s\n' "${OUT}" | grep -q 'execution budget' || fail "budget-stop: missing budget explanation: ${OUT}"
[ ! -e .codemender/last-diff-scan.meta ] || fail "budget-stop: no meta file should be written"

# 23. cm 0.22.0 budget stop with blocking findings (exit 1 with {"incomplete": true, ...}): exits 1 and warns INCOMPLETE.
STUB_CM_VERSION=0.22.0 STUB_FIND_MODE=budget-findings scan -- --duration 5m
[ "${RC}" -eq 1 ] || fail "budget-findings: expected exit 1, got ${RC}: ${OUT}"
printf '%s\n' "${OUT}" | grep -q 'f-100abc' || fail "budget-findings: missing finding id: ${OUT}"
printf '%s\n' "${OUT}" | grep -q 'INCOMPLETE.*execution budget' || fail "budget-findings: missing INCOMPLETE warning: ${OUT}"

# 24. cm 0.22.0 exit codes: unknown flag exits 2 in cm and still surfaces cm's error; exit 60 gives the capacity hint.
rm -f .codemender/last-diff-scan.meta
STUB_CM_VERSION=0.22.0 STUB_FIND_MODE=clean scan -- --diff-depth 2
[ "${RC}" -eq 2 ] || fail "0.22 unknown flag: expected exit 2, got ${RC}: ${OUT}"
printf '%s\n' "${OUT}" | grep -q 'cm said: unknown flag: --diff-depth' || fail "0.22 unknown flag: missing cm error: ${OUT}"
STUB_CM_VERSION=0.22.0 STUB_FIND_MODE=capacity-error scan
[ "${RC}" -eq 2 ] || fail "capacity: expected exit 2, got ${RC}: ${OUT}"
printf '%s\n' "${OUT}" | grep -q 'exit 60.*capacity' || fail "capacity: missing capacity hint: ${OUT}"

echo "✅ cm_diff_scan.sh tests passed (24 scenarios with stub cm)"
