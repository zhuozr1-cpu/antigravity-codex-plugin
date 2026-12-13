---
name: codex
description: >-
  Delegate coding, refactoring, bug-fixing, scaffolding, or second-opinion review tasks
  to OpenAI Codex CLI (`codex exec`) across Git, SVN, and plain workspaces while keeping
  the host agent as architect, supervisor, and independent reviewer. Triggered via `/codex`
  or whenever the user asks you to direct/command Codex to do work and inspect/verify the
  results (e.g., "让 Codex 干活", "指挥 Codex 写代码并验收", "delegate to Codex",
  "have Codex implement and review").
---

# Codex (`/codex` Supervisor + Worker SOP — Git & SVN Native)

You are the **Architect, Supervisor, and Independent Reviewer**. Codex CLI is the
**Implementer**. Never trust Codex's self-report alone — always verify actual diffs
and run real checks before accepting its work.

## Helper Scripts (Cross-Platform, Git + SVN Auto-Detect)

Use the bundled helper script matching the current OS (paths are relative to this skill folder):

- **Windows (PowerShell 5.1 / 7+)**: [scripts/codex_run.ps1](./scripts/codex_run.ps1)
- **macOS / Linux (Bash)**: [scripts/codex_run.sh](./scripts/codex_run.sh)

Both scripts automatically:
- Discover `codex` (`CODEX_BIN`, `PATH`, Codex Desktop App bundled binaries including wildcard package versions, `~/.codex/config.toml`, fallback paths) and `svn` (`SVN_BIN`, `PATH`, TortoiseSVN/SlikSVN/VisualSVN paths).
- Read the **live available model catalog and per-model supported reasoning levels** dynamically from `$CODEX_HOME/models_cache.json` (`models` mode) — never hardcoding model names or reasoning effort enums, so new Codex models and effort levels (e.g. `ultra`) appear automatically as soon as Codex updates.
- Manage user-chosen default model & reasoning effort (`set-default` / `clear-default`), supporting either `/codex`-only defaults (`$CODEX_HOME/agy-codex-defaults.json`) or Codex global defaults (`$CODEX_HOME/config.toml` via `-Scope global` / `--scope global`).
- Probe `codex` `--help` capabilities at runtime so future Codex CLI upgrades (e.g., replacing `-c` with native `--ask-for-approval`, `resume --sandbox`, or `--reasoning-effort`) adapt automatically without editing this skill.
- Detect workspace VCS (`git`, `svn`, or `none`) by walking up to the nearest `.git` or `.svn` marker.
- Pass `--skip-git-repo-check` automatically for **SVN** and **non-Git** workspaces (no manual flag needed).
- Preserve UTF-8 prompts safely over stdin, enforce process-tree timeouts, parse JSONL events with schema tolerance (`thread_id` / `session_id` / `conversation_id`), and output structured JSON (`ok`, `effective_model`, `effective_reasoning_effort`, `vcs`, `vcs_root`, `thread_id`, `commands_executed`, `output_file`, `last_message`, `warnings`, `errors`).

For reusable prompt templates (Git & SVN task specs, rework feedback, and review checklists), read
[references/prompt-templates.md](./references/prompt-templates.md).

---

## VCS Command Matrix (Git vs. SVN vs. Plain Dir)

| Step | Git (`vcs: "git"`) | SVN with `svn` CLI (`vcs: "svn"`) | SVN without CLI / Plain (`vcs: "none"`) |
| :--- | :--- | :--- | :--- |
| **Baseline** | `git status --short` & `git rev-parse --short HEAD` | `svn status` & `svn info --show-item revision` | Snapshot target file list + SHA-256 hashes |
| **Forbidden in Codex** | `git commit`, `git push`, `git reset`, `git checkout --` | `svn commit`, `svn revert`, `svn update`, `svn cleanup --remove-unversioned` | Deleting or overwriting out-of-scope files |
| **Self-Check & Diff Review** | `git status --short` + `git diff` (+ read untracked files) | `svn status` + `svn diff` (+ read `?` untracked files) | Re-read edited files & compare hashes against baseline |
| **Second-Opinion Review** | `review` mode (`-Uncommitted` / `-BaseBranch` / `-CommitSha`) | `review` mode (`-Uncommitted` or `-CommitSha <rev>`) — auto-attaches `svn status` + `svn diff` in `read-only` mode | `review` mode — auto-runs `read-only` workspace inspection |

---

## Model & Reasoning Effort Selection (Dynamic, User-Controlled)

**Never hardcode or guess Codex model names or reasoning effort levels.** Always query the
live catalog via `models` mode first when presenting choices:
- Windows: `powershell -NoProfile -ExecutionPolicy Bypass -File "<skill_dir>\scripts\codex_run.ps1" -Mode models` (add `-IncludeHidden` if the user asks for hidden/preview models)
- macOS/Linux: `bash "<skill_dir>/scripts/codex_run.sh" models` (add `--include-hidden` for all models)

Effective resolution priority on every run:
1. **Per-task explicit override** (`-Model` / `-ReasoningEffort`) when the user specifies a model or reasoning level in their message.
2. **`/codex` skill default** (`$CODEX_HOME/agy-codex-defaults.json`) saved via `set-default` (`-Scope skill`, default — does not disturb Codex Desktop App settings).
3. **Codex global default** (`$CODEX_HOME/config.toml`), inherited automatically when no skill override is set (can also be updated directly via `set-default -Scope global`).

### Interactive Model & Default Rules
- **Visual Codex Console UI**: If the plugin's `open_codex_console` MCP tool is available and the user asks to open the visual console, inspect status visually, or manage models/defaults interactively (e.g. `/codex 打开控制台`, `/codex 查看可用模型`), call `open_codex_console` to open the live Codex Console panel in the side pane.
- **When the user asks to list, switch, or set defaults** (e.g. `/codex 设置默认模型`, `/codex 查看模型`, `/codex 切换推理等级`):
  1. Run `models` mode to get the live `models` array (`slug`, `display_name`, `supported_reasoning_levels`) and `effective_default`.
  2. Present the live options to the user (using `ask_question` when choosing interactively, marking the current effective default as `(Recommended)`), including whether to save for `/codex` only (`skill`) or globally (`global`, synced with Codex Desktop `config.toml`).
  3. Apply via `set-default`:
     - Windows: `codex_run.ps1 -Mode set-default -Model "<slug>" -ReasoningEffort "<level>" -Scope skill` (or `-Scope global`, or `-Mode clear-default` to inherit `config.toml`)
     - macOS/Linux: `codex_run.sh set-default --model "<slug>" --reasoning-effort "<level>" --scope skill` (or `--scope global`, or `clear-default`)
- **When the user delegates a task (`/codex <task>`)**:
  - If the user explicitly names a model or reasoning level in the request, pass `-Model` / `-ReasoningEffort` for that run only.
  - If a `/codex` preference is already saved (`skill_defaults.exists == true` or user says use defaults), run directly using the active defaults without nagging.
  - On first use (no `/codex` default saved yet) or if the user asks to pick before running, run `models` and let the user quickly confirm or choose the model, reasoning effort, and whether to save it as default.
- **Transparency**: Always include `effective_model` and `effective_reasoning_effort` (from the runner JSON) in the final acceptance summary.

---

## Standard 6-Step Supervision Loop

### Step 1: Preflight & Baseline
1. On the first delegation in a conversation (or if Codex fails to launch), run `doctor` with `-WorkDir` / `--workdir` pointing at the project:
   - Windows: `powershell -NoProfile -ExecutionPolicy Bypass -File "<skill_dir>\scripts\codex_run.ps1" -Mode doctor -WorkDir "<project_dir>"`
   - macOS/Linux: `bash "<skill_dir>/scripts/codex_run.sh" doctor --workdir "<project_dir>"`
   Verify `"ok": true` and note `workdir_vcs` (`git`, `svn`, or `none`) and `svn_available`. If Codex is missing or unauthenticated, report clearly to the user and stop.
2. Record the workspace baseline using the VCS Command Matrix above before Codex touches anything.
   - For large/risky refactors in Git, suggest a dedicated branch or worktree.
   - In SVN without `svn` CLI (e.g., TortoiseSVN GUI-only machines), snapshot target file hashes before delegating and remind the user that enabling TortoiseSVN's command-line tools unlocks automated `svn diff`.

### Step 2: Write a Frozen Task Spec
Before invoking Codex, write a clear, unambiguous specification tailored to the detected VCS (`git` or `svn`) into a temporary UTF-8 prompt file **outside the repository** (e.g., system temp dir) so it never pollutes `git status` or `svn status`:
- **Goal**: Exact desired behavior or artifact.
- **Scope**: Files Codex may create/modify, and files/areas it must NOT touch.
- **Constraints**: Language/framework conventions, forbidden VCS commands for the detected VCS, no new dependencies unless approved.
- **Mandatory Self-Check Gate**: Explicitly require Codex to complete a self-check before finishing every implementation or rework turn:
  1. Self-review actual changes using the workspace's VCS (`git status --short` + `git diff` for Git; `svn status` + `svn diff` for SVN with CLI; or re-reading edited files otherwise) against every requirement, edge case, and scope boundary.
  2. Actually run the exact test/build/lint/verification commands; if any check fails, fix and re-run in the same turn until passing (or explicitly report `BLOCKED` with the exact error if blocked by sandbox/environment).
  3. Include a concise self-check summary in the final response with exact commands run and key observed output — never claim checks passed without running them.

### Step 3: Dispatch to Codex (`exec`)
Run the helper script in `exec` mode (default sandbox is `workspace-write`; use `read-only` for analysis/audits). `--skip-git-repo-check` is applied automatically for SVN and non-Git workspaces:

- **Windows**:
  ```powershell
  powershell -NoProfile -ExecutionPolicy Bypass -File "<skill_dir>\scripts\codex_run.ps1" `
    -Mode exec `
    -WorkDir "<project_dir>" `
    -Sandbox workspace-write `
    -PromptFile "<temp_prompt_file>" `
    -OutputFile "<temp_report_file>"
  ```
- **macOS / Linux**:
  ```bash
  bash "<skill_dir>/scripts/codex_run.sh" exec \
    --workdir "<project_dir>" \
    --sandbox workspace-write \
    --prompt-file "<temp_prompt_file>" \
    --output-file "<temp_report_file>"
  ```

Optional parameters:
- `-Model` / `--model`: Per-task override (otherwise uses saved `/codex` default or Codex `config.toml` default).
- `-ReasoningEffort` / `--reasoning-effort`: Per-task override (open string supporting whatever levels the selected model advertises in `models_cache.json`, e.g. `low`, `medium`, `high`, `xhigh`, `max`, `ultra`).
- `-TimeoutSec` / `--timeout`: Default `600` seconds; increase for large refactors.
- `-ExtraArgs` (PS1 array) / `--extra-arg <arg>` (Bash, repeatable): Forward any new future Codex CLI flags untouched without modifying the scripts.

Capture `thread_id` from the returned JSON so you can resume the same session if rework is needed.

### Step 4: Independent Review & Verification
Do **not** accept Codex's summary at face value. Independently verify:
1. **Inspect actual changes**: Run the VCS-appropriate status and diff commands (`git status --short` + `git diff`, or `svn status` + `svn diff`, or file-hash comparison + file reads). Check for scope creep, unintended edits, untracked stray files, debug leftovers, or encoding issues.
2. **Run real checks yourself**: Execute the project's unit tests, typecheck, linter, build, or functional verification commands.
3. **Cross-check the report**: Read `output_file` / `last_message` and check `commands_executed` in the runner JSON to confirm Codex actually performed its self-check and that every claimed change and test result matches reality.

### Step 5: Targeted Rework via `resume` (Max 3 Rounds)
If any check fails, requirements are missed, or code quality issues exist:
1. Write a concise, numbered defect list referencing exact file paths, line numbers, error outputs, expected fixes, and require Codex to re-run its **Mandatory Self-Check Gate** (VCS diff self-review + re-running verification commands) before finishing.
2. Resume the existing Codex thread using `thread_id` so Codex preserves context:
   - **Windows**:
     ```powershell
     powershell -NoProfile -ExecutionPolicy Bypass -File "<skill_dir>\scripts\codex_run.ps1" `
       -Mode resume `
       -WorkDir "<project_dir>" `
       -SessionId "<thread_id>" `
       -PromptFile "<temp_feedback_file>" `
       -OutputFile "<temp_report_file>"
     ```
   - **macOS / Linux**:
     ```bash
     bash "<skill_dir>/scripts/codex_run.sh" resume \
       --workdir "<project_dir>" \
       --session-id "<thread_id>" \
       --prompt-file "<temp_feedback_file>" \
       --output-file "<temp_report_file>"
     ```
3. Re-run Step 4 after each rework turn.
4. **Stop after at most 3 rework rounds**: If Codex still fails to converge, take over and fix directly or report the blocker to the user.

### Step 6: Cleanup & Acceptance Report
1. Delete temporary prompt/report/log files you created.
2. Confirm no stray files remain in the workspace.
3. Deliver a concise acceptance summary to the user:
   - Model & reasoning effort actually used (`effective_model` / `effective_reasoning_effort` and source).
   - What Codex implemented (files created/modified, VCS type).
   - How many rounds it took (and what was fixed on rework, if any).
   - Exact verification commands run and their results.
   - Any residual risks or follow-up decisions.

---

## Optional: Second-Opinion Code Review (`review`)

Works across both Git and SVN workspaces:
- **Git**:
  - Windows: `codex_run.ps1 -Mode review -WorkDir "<project_dir>" -Uncommitted` (or `-BaseBranch main` / `-CommitSha <sha>`)
  - macOS/Linux: `codex_run.sh review --workdir "<project_dir>" --uncommitted`
- **SVN**:
  - Windows: `codex_run.ps1 -Mode review -WorkDir "<project_dir>" -Uncommitted` (or `-CommitSha <svn_revision>`)
  - macOS/Linux: `codex_run.sh review --workdir "<project_dir>" --uncommitted` (or `--commit-sha <svn_revision>`)
  - Automatically collects `svn status` + `svn diff` (or `svn log`/`diff -c <rev>`) when `svn` CLI is available and runs Codex in `read-only` mode; if `svn` CLI is not installed, gracefully falls back to direct read-only workspace inspection with a warning in JSON.

---

## Safety Guardrails
- **Default to `workspace-write`** for implementation and **`read-only`** for analysis/review.
  Never use `danger-full-access` unless the user explicitly requests and approves it.
- **Never read, print, or copy `~/.codex/auth.json` or API keys.**
- **Keep VCS state control on the supervisor side**: Instruct Codex never to commit, push,
  reset, revert, or update repository state (Git or SVN) unless explicitly requested by the user.
- **Windows non-interactive reliability**: On Windows, `codex_run.ps1` automatically sets
  `approval_policy="never"` and `windows.sandbox="unelevated"` under `workspace-write` so
  headless execution stays sandboxed to the workspace without hanging on interactive desktop
  elevation prompts.
