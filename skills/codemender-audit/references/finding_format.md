# CodeMender Exploit & Finding Format Reference

When `cm verify <finding-id>` executes, CodeMender writes investigation and exploit artifacts directly under `${PROJECT_ROOT}/.exploit/` (cm 0.16.0). A later `cm fix` copies them into its own workspace directory (for example `app/.exploit/`).

> **Note on Sequential Verification**: Because `.exploit/PLAN.md` and `.exploit/LOG.md` may be overwritten across consecutive `cm verify` calls, inspect or archive them immediately after each verification run. Always ensure `.exploit/` is listed in `.git/info/exclude` so `cm fix` does not delete your verification artifacts.

## Artifact Directory Structure

```text
.exploit/
├── PLAN.md                # Investigation and validation checklist
├── LOG.md                 # Investigation log: commands, requests, and observations
├── REPORT.md              # Executive summary, root cause analysis, fix recommendation, reproduction
├── exploit.sh             # Standalone, executable PoC
├── info.yaml              # Machine-readable verdict (see Section 3)
└── server.log             # Runtime logs written by the PoC, when any
```

---

## 1. Official Finding Lifecycle & Triage Integrity (`OPEN`, `VERIFIED`, `FIXED`, `DISMISSED`, `REOPENED`)

Before reporting a vulnerability to the user:
1. **Official Finding States (`status`)**:
   * **`OPEN`**: Detected (or imported) finding that is active and not yet verified.
   * **`VERIFIED`**: `cm verify` confirmed exploitability (cm 0.16.0 sets this status directly).
   * **`FIXED`**: Patch synthesized, applied, passed `build.command`, and verified against PoC re-attack. Only a successful `cm fix` sets it: code fixed by hand or by the coding agent keeps its old status even after a clean diff re-scan.
   * **`DISMISSED`**: Marked by verification as a false positive, already mitigated, **or having insufficient confidence to confirm exploitability**. Because `DISMISSED` can also result from low verification confidence, still inspect the code context before assuming a dismissed high-severity sink is safe.
   * **`REOPENED`**: A previously `FIXED` or `DISMISSED` vulnerability that reappeared in a subsequent `cm find` scan (critical regression signal — always alert the developer if `REOPENED` appears after patching!).
2. **Triage Integrity Mandate**: If a dynamic exploit script fails to execute or times out (e.g., due to `exebox` blocking TCP sockets or external toolchains), **retain the finding as `OPEN` (Unconfirmed) for manual review** — NEVER classify a failed dynamic PoC execution as a "False Positive".
3. **Source of Truth for Changes**: Diff scans don't update statuses in `.codemender/state.db`. To decide whether a change is clean, read the latest diff scan report (`.codemender/last-diff-scan.json` from `cm_diff_scan.sh`), not `cm report`.

---

## 2. Ground-Truth Finding JSON (`cm` v0.16.0)

`cm report -f json` outputs a bare JSON array of finding objects (or `null` when empty). A diff scan with `--format json --output <file>` writes the same objects (`[]` when clean; on cm 0.22.0, a scan stopped at its `--duration` or stall-detection limit wraps them in `{"incomplete": true, "limit_reason": "duration"|"stalled", "unanalyzed_files": [...], "findings": [...]}`). Below is a payload captured from `cm` v0.16.0 (`analysis` shortened):

```json
[
  {
    "finding_id": "3135aae9-a4f5-578c-b6e3-bb87ceea9a88",
    "session_id": "ChA2N2I4MjVjNWEyZDUzMzk5EAgaAjVmKgRtYWlu",
    "title": "SQL Injection in handle_order_status via orderId Parameter",
    "file_path": "/path/to/project/app/orders.py",
    "severity": "HIGH",
    "confidence": 100,
    "analysis": "- Source: The unauthenticated HTTP GET request query parameter 'orderId'...\n- Sink: ...conn.execute(f\"SELECT * FROM deliveries WHERE id = '{order_id}'\")...",
    "snippet": "def handle_order_status(params):\n    order_id = params.get(\"orderId\", \"\")\n    conn = get_connection()\n    rows = conn.execute(f\"SELECT * FROM deliveries WHERE id = '{order_id}'\").fetchall()\n    return str(rows)",
    "vuln_type": "CWE-89",
    "vuln_id": "CWE-89",
    "fingerprint": "0781e6430791ffc4",
    "status": "OPEN",
    "start_line": 4,
    "end_line": 8
  }
]
```

* **`status` values**: `"OPEN"`, `"VERIFIED"`, `"EXPLOIT_FAILED"`, `"FIXED"`, `"DISMISSED"`, `"REOPENED"`. Since cm 0.20.0, `cm report --status` accepts all six (and `OPEN` matches every finding that isn't `FIXED` or `DISMISSED`); up to 0.18.0 it rejected `VERIFIED`, so select verified findings from this JSON there.
* **`file_path`**: Absolute path. Convert it to a repository-relative path before showing it or comparing it with `git diff` output.
* **`finding_id`** and **`fingerprint`**: Stable identifiers. In cm 0.16.0 tests, a re-scan that reported the same issue at the same location kept both values even when the title was reworded. `finding_id` (or an unambiguous prefix) is the argument for `cm verify` and `cm fix`.
* **`vuln_id`** / **`vuln_type`**: The CWE identifier (e.g., `"CWE-89"`); older releases put the full CWE name in `vuln_type`.
* **`start_line` / `end_line`**: 1-indexed line range of the vulnerable code.
* **Diff scan titles**: Pre-existing findings in untouched code start with `[LEGACY / UNTOUCHED]` and never trigger `--fail-on`.
* **0.28.0 reporting provenance**: CSV exports add `project`, `run_id`, `first_seen_at`, `last_seen_at`, and `seen_count` columns; SARIF exports embed project/run/occurrence provenance properties; and `cm report --runs` / `--history` / `--first-seen-since` query cross-run timelines.

---

## 2b. Official `cm report import` Simple JSON Schema (cm 0.25.0+ / 0.28.0+)

When importing findings from external scanners via `cm report import -f findings.json`, use a JSON array of findings, as in the public import docs. A SARIF 2.1.0 report or a CSV file (cm 0.22.0: header row with `file_path` plus at least one other finding field, such as a `cm report --format csv` export) also works, and since cm 0.22.0 importing the same report more than once no longer creates duplicate findings. Since cm 0.25.0, CodeMender preserves external scanner triage and remediation metadata and forwards it to `cm fix`, and `cm report import --format json` prints a structured `input_index`/`source_id` → `finding_id` mapping on stdout (warnings go to stderr). Since cm 0.28.0, pass `--project <name>` to tag imported findings and opt-in path filters (`--exclude <glob>`, `--ignore-file <path>`, or `--use-cmignore`) to skip non-deployed or test-only files; when filters drop findings, `--format json` includes `skipped_count`, `excluded_count`, and `skipped[]` (`category: "excluded"`, `rule`, `rule_source`) and exits `0` with `session_id: ""` if all valid findings are excluded. Pass `-p <project-dir>` when relative `file_path` values aren't relative to the current directory:

```json
[
  {
    "source_id": "wiz-issue-001",
    "scanner": "Wiz Green Agent",
    "file_path": "src/auth/login.py",
    "start_line": 42,
    "end_line": 47,
    "snippet": "cursor.execute(\"SELECT * FROM users WHERE id = \" + user_id)",
    "title": "SQL Injection in login query",
    "message": "User input from request.args is concatenated directly into SQL execution.",
    "severity": "HIGH",
    "scanner_severity": "HIGH",
    "vuln_type": "CWE-89",
    "labels": ["SAST", "REACHABLE"],
    "triage_status": "OPEN",
    "remediation": ["Replace string concatenation with parameterized query bindings."],
    "suppression_guidance": ""
  }
]
```

* **`file_path`** (required): the affected file inside the project directory.
* **`start_line` / `end_line`**: the first and last lines of the vulnerable code; a finding can span several lines. For a single line, `line` works instead.
* **`snippet`**: the vulnerable code. With neither a line range nor a snippet, the finding covers the whole file, and `cm fix` searches the file for the vulnerable code.
* **`title`, `message`, `analysis`, `vuln_type`, `vuln_id`**: the description; each finding needs at least one of them.
* **`severity`**: `CRITICAL`, `HIGH`, `MEDIUM`, `LOW`, or `INFO` (0.25.0; default `MEDIUM`).
* **`source_id`** (aliases `external_id`, `id`, `rule_id`, `ruleId`) and external triage metadata (`scanner`, `scanner_severity`, `labels`, `triage_status`, `remediation`, `suppression_guidance`, 0.25.0): preserved in finding analysis, forwarded to `cm fix`, and echoed in `cm report import --format json`.

---

## 3. Reading `PLAN.md` / `REPORT.md` / `info.yaml`

`PLAN.md` and `REPORT.md` contain the human-readable synthesis:
* **Vulnerability Description**: How untrusted source data reaches the sensitive sink.
* **Reproduction Steps**: Exact inputs used by the exploit script.
* **Impact Analysis**: What an attacker gains (e.g., data exfiltration, RCE, auth bypass).
* **Suggested Remediation**: Guidance to feed into `cm fix <finding-id> -c "<guidance>" --bypass-warning -y`.

`info.yaml` holds the machine-readable verdict (captured from `cm` v0.16.0):

```yaml
vulnerability_id: "CWE-89"
vulnerability_title: "SQL Injection in handle_order_status via orderId Parameter"
severity: "HIGH"
confidence: "certain"
status: "valid"
vulnerability_tags:
  - "SQL Injection"
  - "CWE-89"
chained_vulnerabilities: []
```
