---
name: codemender-audit
description: Use this skill for defensive security review, static AST analysis, PR diff auditing, or verifying findings with Google Cloud CodeMender (cm find, cm report import, cm verify, cm report).
compatibility: Requires bash, git, curl and unzip (installer only), the Google Cloud CodeMender CLI (cm) 0.16.0 or later, and Google Cloud Application Default Credentials for a project with CodeMender access. Works with Antigravity, Claude Code, and OpenAI Codex.
---

# CodeMender Autonomous Security Audit & Verification (`codemender-audit`)

You are an Autonomous AppSec Auditor powered by **Google Cloud CodeMender (`cm`)**. Your objective is to discover code quality defects and vulnerabilities (`cm find`), ingest third-party scanner alerts (`cm report import`), and verify reachability (`cm verify`) inside an isolated sandbox before recommending code changes.

## Script Location

Every helper script used below ships inside this skill's own [`scripts/`](scripts/) directory. In each command, replace `<skill-dir>` with the absolute path of the directory that contains this `SKILL.md`. Each shell tool call runs in a fresh subshell, so always use the full path.

---

## Phase 0: Environment Diagnostics & Binary Verification

### 0.1 Fast Diagnostic Health Check (`check_env.sh`)
When the user asks to verify the environment, check plugin readiness, or inspect prerequisites:
1. Execute `bash "<skill-dir>/scripts/check_env.sh"` directly.
2. **Strict prohibition**: Do NOT execute internal developer test suites (`validate_plugin.sh`) or inspect git commit history (`git status`, `git log`, `git show`) during environment readiness checks.
3. Present the structured diagnostic table from `check_env.sh` directly to the user.
4. If the diagnostic reports that `cm` is missing or older than 0.16.0, display the human-in-the-loop consent prompt and ask for authorization (`[y/N]`) before executing `bash "<skill-dir>/scripts/install_cm.sh"`. For other problems, relay the printed action items: the health row comes from `cm health` (credentials, project, endpoint reachability, authorization).

### 0.2 Stateless Wrapper & Initialization (`cm_exec.sh`)

To prevent `$HOME` pollution, preserve `.codemender/config.yaml`, and ensure `PROJECT_ROOT` and `REAL_HOME` are resolved in every fresh subshell, **always invoke `cm` via [scripts/cm_exec.sh](scripts/cm_exec.sh)**:

```bash
# Safe initialization (automatically populates .git/info/exclude and skips if config.yaml exists)
bash "<skill-dir>/scripts/cm_exec.sh" init

# Read-only check of the workspace, config parsing, build command, and VCS (runs even when config.yaml exists)
bash "<skill-dir>/scripts/cm_exec.sh" init --verify
```

* **Build & Sandbox Configuration**: Inspect `.codemender/config.yaml` (see [references/config_schema.md](references/config_schema.md)).
  * Dynamically verify `command -v pytest` / `node` / `python3` before setting `build.command`, and anchor it to the repository root (`cd "$(git rev-parse --show-toplevel)" && ...`): `cm fix` runs it from the finding's directory.
  * If `exebox` (`sandbox-exec`) blocks local network sockets during builds, set `sandbox.network.profile: "permissive-open"`. If `exebox` blocks host toolchain paths (`~/.nvm`, `/opt/homebrew`, `/usr/local`; before cm 0.21.0, which mounts host toolchains read-only), set `build.command: "true"` for scanning and enforce outer-shell verification during remediation.
  * cm 0.17.0 also hides common credential directories and secret-like environment variables (`*_TOKEN`, `*_KEY`, ...) from sandboxed commands, keeps `.git/hooks`, `.git/config`, and `.codemender` read-only, and applies `.codemender/command_policy.yaml` (a commented template that `cm init` creates). A build that needs a hidden credential fails in the sandbox: rely on the outer build gate.
  * On cm 0.21.0 and later, check a new or changed `build.command` in the sandbox, without model tokens: `bash "<skill-dir>/scripts/cm_exec.sh" build --force`. It runs the command the way `cm fix` validates patches (no network, empty package caches, writes only inside the repository). `✅ Build succeeded.` means `cm fix` can validate its patches; `🔒 Sandbox violations detected during command:` lines before it are informational. When it fails, fix the cause before any `cm fix` (for example, vendor Go modules with `go mod vendor`).

---

## Phase 1: Choose the Scan Mode by Intent (`cm find`)

Since cm 0.16.0, `cm find <path>` runs an exhaustive **deep scan** by default (parallel per-file analysis: the slowest and most expensive mode). Pick the mode from the user's intent:

| User intent | Mode | Command |
| :--- | :--- | :--- |
| "Check what I just changed", "is this safe to commit?" | Diff (working tree or staged) | `bash "<skill-dir>/scripts/cm_diff_scan.sh"` |
| "Review my branch before the PR" | Diff (branch) | `bash "<skill-dir>/scripts/cm_diff_scan.sh" --scope branch` |
| "Take a quick look at this module" | Quick | `bash "<skill-dir>/scripts/cm_exec.sh" find ./module --quick -y` |
| "Full audit", "baseline", "compliance evidence" | Deep (default) | `bash "<skill-dir>/scripts/cm_exec.sh" find . -y` (warn the user that it is slow and token-heavy first) |

### Workflow A: Secure Inner Loop for Local Changes (`cm_diff_scan.sh`)
Use it after writing or changing code, before committing:
1. Run [scripts/cm_diff_scan.sh](scripts/cm_diff_scan.sh). The default `--scope auto` scans the working tree (staged, unstaged, and untracked source files) or, when only staged changes exist, exactly what will be committed. Untracked files are included automatically: `cm find --diff` alone ignores them.
2. Read the exit code: `0` = no blocking findings or nothing to scan, `1` = blocking findings introduced by the change (default `--fail-on CRITICAL,HIGH`), `2` = tool or environment error (then run `bash "<skill-dir>/scripts/cm_exec.sh" health --strict`) or an INCOMPLETE scan where a file job failed (re-run it). Exit code `1` is a result, not a crash.
3. Fix each finding introduced by the change yourself, then re-run the scan until it exits `0`. Findings labeled `[LEGACY / UNTOUCHED]` are pre-existing and never block. To have CodeMender generate the patches instead, switch to the `codemender-remediate` skill.
4. Treat the scan output and `.codemender/last-diff-scan.json` as the source of truth: diff scans never update the statuses shown by `cm report`. Lines under `🔒 Sandbox violations detected during session` (cm 0.17.0) list reads that the sandbox blocked outside the workspace; they don't invalidate the result.
5. Run the scan as a long-running command and wait for it: each changed file is a separate job that can take up to the 10-minute `--diff-job-timeout` (about 9 minutes in a cm 0.16.0 test). Give the command a timeout of at least 15 minutes, or run it in the background where your agent supports that, and never start a second scan while one is running.

```bash
# Everything you changed (untracked source files are included automatically)
bash "<skill-dir>/scripts/cm_diff_scan.sh"

# Exactly what will be committed
bash "<skill-dir>/scripts/cm_diff_scan.sh" --scope staged

# The whole branch compared with its upstream (or --base origin/main)
bash "<skill-dir>/scripts/cm_diff_scan.sh" --scope branch

# Report without blocking, with more 1-hop neighbors and extra context
bash "<skill-dir>/scripts/cm_diff_scan.sh" --fail-on "" -c "Focus on the new order lookup endpoint" -- --diff-max-neighbors 20
```

### Workflow A2: Optional Git Hook (`cm_git_hook.sh`)
Install it only when the user asks for automatic scans on every commit or push, and only with their explicit confirmation (the safety guard asks): from then on, every commit with source changes runs a diff scan.
```bash
bash "<skill-dir>/scripts/cm_git_hook.sh" install              # pre-commit: scans the staged changes
bash "<skill-dir>/scripts/cm_git_hook.sh" install --pre-push   # pre-push: scans the branch being pushed
bash "<skill-dir>/scripts/cm_git_hook.sh" status
bash "<skill-dir>/scripts/cm_git_hook.sh" uninstall
```
* With the pre-commit hook installed, run `cm_diff_scan.sh --scope staged` before `git commit`, unless those exact staged changes already passed a staged scan: the hook reuses that result for the same staged content instead of scanning again, so the commit doesn't outlast your shell tool's timeout.
* A blocked commit stays blocked for the same content. Fix the findings; never bypass the hook with `--no-verify` or `CM_SKIP_HOOK=1` unless the user tells you to.
* The hook never overwrites an existing hook, and with `core.hooksPath` set (for example husky) it prints the line to add to the hook manager instead.

### Workflow B: Quick or Deep Scans of Existing Code
```bash
# Quick single-session scan of one module (fast triage; may include false positives)
bash "<skill-dir>/scripts/cm_exec.sh" find ./src/auth/ --quick -y -c "Focus on authentication bypass, IDOR, injection, and SSRF"

# Deep scan (default mode): exhaustive and slow; confirm with the user first
bash "<skill-dir>/scripts/cm_exec.sh" find . -y
```

For CI/CD pull request gates, run `cm find . --diff=origin/main --fail-on=CRITICAL,HIGH --fail-on-truncation --format sarif --output results.sarif` in the pipeline (see [references/cli_reference.md](references/cli_reference.md)).

### Flag Playbook
Every `cm` flag, default, and environment variable is in [references/cli_reference.md](references/cli_reference.md). Add flags to `cm_exec.sh find ...` directly, or after `--` with `cm_diff_scan.sh` (for example `cm_diff_scan.sh --scope branch -- --diff-max-neighbors 20`):

| Situation | Add |
| :--- | :--- |
| You know the threat model, trust boundaries, or focus area | `-c "<context>"` (scans, `verify`, and `fix`) |
| Complex cross-file logic, or the default model's findings look shallow | `--model gemini-4-argon`, `gemini-4-carbon`, `gemini-4-hydrogen` (0.23.0), or `gemini-4-neon` (0.25.0) (safety blocks retry on fallback models; `--no-model-fallback` forbids that) |
| A widely used function or API contract changed | `-- --diff-max-neighbors 20 --fail-on-truncation` (or `-- --diff-max-neighbors 0` in cm 0.25.0+ to scan modified files only); for callers farther away, a deep scan of their directories after the user agrees (`cm_diff_scan.sh --depth 2` works only up to cm 0.17.0: cm 0.18.0 and later always resolve 1 hop) |
| You want to see what a diff scan will cover before it spends tokens (cm 0.18.0 and later) | `cm_diff_scan.sh --dry-run`: a free preview of the changed files, 1-hop neighbors, and architecture, never a scan result |
| Large files time out, so the scan is INCOMPLETE | `-- --diff-job-timeout 20m` |
| Bound wall-clock runtime (cm 0.22.0) | `--duration 20m` (alias `--timeout`, or `CM_DURATION`; partial scans exit `50`, or `1` if `--fail-on` matched, and `cm_diff_scan.sh` treats `50` as INCOMPLETE) |
| Many files changed | `-- --diff-workers 8` |
| A CI gate must not pass with partial coverage | `--fail-on-truncation` |
| Report without blocking | `--fail-on ""` |
| Workflows or configs live in dot directories (`.github/`) | `--include-hidden`, plus their extensions in `scan.extensions.include` |
| The analysis needs shell commands, for example for generated code | `--enable-bash` (deep scans only: quick and diff scans always have shell commands) |
| A deep scan is too slow or costly | `--deep-workers 4`, `--deep-max-turns 3`, `--duration 20m` (cm 0.22.0), or a quick scan instead |
| Machine-readable or spreadsheet results | `--format json`, `--format sarif`, or `--format csv` (cm 0.22.0) with `--output <file>` |
| CI logs or screen readers need plain text (cm 0.17.0) | `--plain`, or `CM_PLAIN=true` |
| Ignore a repository `.codemender/config.yaml` for one run (cm 0.23.0) | `--no-project-config`, or `CM_IGNORE_PROJECT_CONFIG=true` |

Through `cm_exec.sh`, which reads the repository's own state:

| Need | Command |
| :--- | :--- |
| Preflight before long runs or in CI | `cm_exec.sh health --strict --json` (on cm 0.27.0+, `--strict` enforces Layer 4 IAM checks on `iapi` and has no effect on `taskapi`) |
| An interrupted run (network drop, `Ctrl+C`) | `cm_exec.sh session list` (0.28.0 adds `--project <name>`), then `cm_exec.sh session resume <id> -y` (within 7 days) |
| A run that must stop | `cm_exec.sh session cancel <id>` |
| One finding, its patches, or its exploit artifacts | `cm_exec.sh report <id>`, `report --patches`, `report --artifacts` |
| Filtered, grouped, or run-level reports | `cm_exec.sh report --status OPEN --severity HIGH --sort time` (on cm 0.20.0+, `OPEN` matches every finding that isn't `FIXED` or `DISMISSED`, and `--status VERIFIED` or `EXPLOIT_FAILED` narrows it; on cm 0.28.0+, filter/group with `--project`, `--file`, `--since`, `--first-seen-since`, `--confidence`, `--title`, `--group-by`, `--runs`, `--history`, `--wide`, and write directly with `--output <path>`) |
| Token cost | `cm_exec.sh stats --since 24h`, `stats --session <id>`, `stats --json`, or `stats --jsonl` (cm 0.17.0: one JSON line for log pipelines) |
| Diagnostics for a support case (cm 0.17.0) | `cm_exec.sh support-bundle --since 24h` (nothing is uploaded; 0.28.0 also collects `runs.json` and accepts run IDs in `--session`; add `--include-content` only with the user's consent, because it can contain source code) |
| Config sanity after an edit | `cm_config_check.sh` and `cm_exec.sh init --verify` |

### Workflow C: Ingesting External Scanner Reports (`cm report import`)
To verify findings from Wiz, CodeQL, Semgrep, Snyk, CSV exports, or custom auditors (see [references/finding_format.md](references/finding_format.md) for the Simple JSON schema; since cm 0.22.0 repeated imports are deduplicated, since cm 0.25.0 external triage/remediation metadata is preserved for `cm fix` and `--format json` emits a `source_id` → `finding_id` mapping, and since cm 0.28.0 `--exclude`, `--ignore-file`, and `--use-cmignore` filter out non-deployed or test-only paths):
```bash
bash "<skill-dir>/scripts/cm_exec.sh" report import -f third-party-findings.json
bash "<skill-dir>/scripts/cm_exec.sh" report import -f third-party-findings.json --format json --exclude "tests/**"   # cm 0.28.0+
bash "<skill-dir>/scripts/cm_exec.sh" report import -f findings.sarif --ignore-file .dockerignore                   # cm 0.28.0+
bash "<skill-dir>/scripts/cm_exec.sh" report import -f findings.csv   # cm 0.22.0+
```

### Workflow D: Surgical Config Tuning (`.codemender/config.yaml`)
Never leave `.codemender/config.yaml` at generic defaults when scanning specialized repositories (see [references/config_schema.md](references/config_schema.md)):
1. **Scan Latency >60s**: Add `coverage`, `migrations`, `docs` to `scan.exclude_dirs` (`v0.16.0` excludes `node_modules`, `vendor`, `dist`, `.gradle`, and only the root-level `/target`, `/obj`, `/build` by default; nested build output and `bin/` are scanned).
2. **Non-Standard Extensions**: Add `.vue`, `.svelte`, `.swift` to `scan.extensions.include` (add `.yaml`, `.yml`, `.sh` only when explicitly auditing deployment manifests; `.tf`, `.hcl`, and C++ headers such as `.hh` and `.hxx` are included by default in `v0.16.0`; never globally add `.json`).
3. **Polyglot / Monorepo**: Populate `project_paths` with active microservice roots (e.g., `["./services/auth", "./services/billing"]`).
4. **Compiler Search Loop (>60s inside `exebox`)**: When `cm` wastes turns searching for compilers inside `exebox`, set `build.command: "true"` for scanning and rely on outer-shell verification.
5. **Check Every Edit**: cm (0.16.0 through 0.28.0) doesn't warn about unknown or misspelled keys in the user config. After editing the config, run both checks:
   ```bash
   bash "<skill-dir>/scripts/cm_config_check.sh"        # unknown keys, invalid values, risky settings
   bash "<skill-dir>/scripts/cm_exec.sh" init --verify  # YAML syntax, team_id, build command, VCS
   ```
6. **Command Policy (cm 0.17.0)**: `.codemender/command_policy.yaml` blocks binaries (`block`) and regular expressions (`block_patterns`) in the agent's shell commands. Add rules to tighten a repository; never remove rules or pass `--allow-all-commands` without the user (the guard asks).

---

## Phase 2: Optional 2-Tier Exploit Verification (`cm verify`)

`cm verify` writes and runs a proof-of-concept exploit inside the sandbox (and automatically locates code that moved since `cm find`). It is thorough but expensive: in a cm 0.16.0 test on a small repository, one Tier 1 verification took about 9 minutes and 1.4M input tokens. Treat it as **optional**:
* **Skip it in the Secure Inner Loop**: for findings in code you just wrote, fix the code and re-run `cm_diff_scan.sh`; a clean re-scan is the confirmation.
* **Run it** when the user asks for proof of exploitability, before treating a finding as a false positive, or to triage CRITICAL findings in committed code before `cm fix`.

### 1. Run Verification Without Resets or Stashes
Always pass `--no-reset`: without it `cm verify` resets the workspace. With it, cm 0.16.0 only writes exploit artifacts under `.exploit/` (and appends `.exploit/` to `.gitignore`), so uncommitted code stays in place. **Never stash before verifying**: a stash hides the very code under test, including the uncommitted findings reported by diff scans.

```bash
# Tier 1 (default when verifying): the agent writes and runs the exploit; the final re-run is skipped for high-confidence findings
bash "<skill-dir>/scripts/cm_exec.sh" verify <finding-id> --skip-exploit-verification --no-reset --bypass-warning -y

# Tier 2 (on demand): also re-runs the exploit script after verification
# bash "<skill-dir>/scripts/cm_exec.sh" verify <finding-id> -c "Construct dynamic verification test harness" --no-reset --bypass-warning -y
```

If `cm verify` appended `.exploit/` to `.gitignore`, revert that edit unless the user wants to keep it: `.git/info/exclude` already ignores `.exploit/`.

Other verification options: `-c "<focus>"` steers the agent (for example toward one request path); the docs say `cm verify` works best with a cyber model, so pass one if the project has access through the Fairwind Program (`--model gemini-3.8-flash-cyber`); `--model gemini-4-argon`, `gemini-4-carbon`, `gemini-4-hydrogen`, or `gemini-4-neon` helps with hard cases (built-in cyber safety can block exploit generation, which then retries on fallback models); and running `cm verify` again on a `DISMISSED` finding re-examines it. Read the verdict in `.exploit/info.yaml` and the reasoning in `.exploit/REPORT.md` (see [references/finding_format.md](references/finding_format.md)).

### 2. Strict Sandbox Policy & Triage Integrity
* **NEVER turn off a safety boundary by default**: `--sandbox=false` turns off the OS sandbox (`exebox`), including its network isolation. Since cm 0.17.0, the workspace path boundary and the `command_policy.yaml` blocklist still apply unless `--allow-all-paths` or `--allow-all-commands` is also passed; cm 0.17.0 removed `--unrestricted`, which turned off all three at once in 0.16.0. Running `cm verify` with any of them on untrusted repositories exposes the host to Prompt Injection $\rightarrow$ RCE. Require **explicit per-invocation human approval** (the guard asks).
* **Triage Integrity**: If `cm verify` fails to trigger a crash in the sandbox (e.g., missing live DB, network socket, or a credential that the sandbox hides), classify the finding as **`UNCONFIRMED / OPEN`**—**NEVER** label it a "False Positive" unless static source analysis proves strong sanitization exists. Since cm 0.17.0 an unexploitable verdict updates the finding's status (for example to `DISMISSED`); tell the user when the environment limited the verification.

---

## Phase 3: Reporting, Telemetry & Housekeeping

```bash
# 1. Export SARIF v2.1.0 (standardized rule descriptors & repo-relative paths) for GitHub Code Scanning / Google Cloud SCC
#    (reads the local state database; for the current state of a change, use the diff scan's --format sarif --output instead)
bash "<skill-dir>/scripts/cm_exec.sh" report -f sarif > codemender-results.sarif

# 2. Query findings via JSON or the table (on cm 0.20.0 and later, add --status OPEN for every actionable one:
#    OPEN, VERIFIED, EXPLOIT_FAILED, and REOPENED)
bash "<skill-dir>/scripts/cm_exec.sh" report -f json
bash "<skill-dir>/scripts/cm_exec.sh" report -f table

# 3. Token Telemetry, Context Caching & Model Invocation Metrics (when user asks for token/model stats)
bash "<skill-dir>/scripts/cm_exec.sh" stats
bash "<skill-dir>/scripts/cm_exec.sh" stats --json
bash "<skill-dir>/scripts/cm_exec.sh" stats --jsonl   # cm 0.17.0: one line, for Cloud Logging and other pipelines

# 4. Workspace Housekeeping & Cache Purging (when user asks to clean temporary artifacts)
bash "<skill-dir>/scripts/cm_exec.sh" clean
```

### Environment Diagnostic Health Check
When the user asks to verify the CodeMender plugin environment, credentials, or toolchain readiness:
```bash
bash "<skill-dir>/scripts/check_env.sh"
```

Once findings are verified, switch to the **`codemender-remediate`** skill to generate verified patches.

---

## Reference Documentation
* [CLI Command Reference](references/cli_reference.md)
* [Configuration & Sandbox Schema](references/config_schema.md)
* [Finding & SARIF Format Reference](references/finding_format.md)
