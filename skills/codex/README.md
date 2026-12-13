# codex Skill (`/codex` — Portable, Cross-Platform, Git & SVN Native)

A self-contained Agent Skill that lets a host AI agent (such as Antigravity) act as
**Architect / Supervisor / Reviewer** while delegating implementation, refactoring,
bug-fixing, or second-opinion review tasks to **OpenAI Codex CLI** (`codex exec`).

## Features
- **Git + SVN + Plain Workspace Native**: Automatically detects `.git` or `.svn`
  (walking up parent directories), automatically enables `--skip-git-repo-check` for SVN
  and non-Git workspaces, and supports `review` mode for both Git and SVN (auto-attaching
  `svn status` + `svn diff` when `svn` CLI is installed, or falling back gracefully to
  read-only workspace inspection when only TortoiseSVN GUI is installed).
- **Dynamic model & reasoning effort management**: Reads the live available model
  catalog and per-model supported reasoning levels directly from `$CODEX_HOME/models_cache.json`
  (`models` mode) so new Codex models and effort levels (like `ultra`) appear automatically
  with zero edits. Supports saving defaults via `set-default` (skill-only or global
  `config.toml`) and clearing overrides via `clear-default`, plus per-task overrides.
- **Future-proof against Codex & host upgrades**: Dynamically probes `codex --help`
  at runtime (auto-switching to native flags like `--ask-for-approval`, `resume --sandbox`,
  or `--reasoning-effort` as newer Codex CLI releases introduce them), parses JSONL
  with schema tolerance (`thread_id`/`session_id`/`conversation_id`), supports
  `-ExtraArgs`/`--extra-arg` pass-through for brand-new flags, and sticks strictly to
  the open `SKILL.md` standard with relative paths so Antigravity upgrades never break it.
- **Zero hardcoded paths**: Automatically locates `codex` from `CODEX_BIN`, `PATH`,
  Windows Store Codex Desktop App (`OpenAI.Codex*` wildcard), macOS `/Applications/Codex.app`,
  `~/.codex/config.toml`, or common install directories, and locates `svn` from `SVN_BIN`,
  `PATH`, or standard TortoiseSVN/SlikSVN/VisualSVN install paths.
- **Cross-platform**: Ships both `scripts/codex_run.ps1` (Windows PowerShell 5.1 / 7+)
  and `scripts/codex_run.sh` (macOS / Linux).
- **UTF-8 & multi-line safe**: Sends prompts via stdin bytes instead of fragile shell quoting.
- **Reliable non-interactive execution**: Passes `approval_policy="never"`, preserves
  `sandbox_mode` on `resume`, and sets `windows.sandbox="unelevated"` on Windows under
  `workspace-write` so headless runs stay sandboxed without hanging on approval prompts.
- **Dual-layer quality gate**: Enforces a Mandatory Self-Check Gate inside Codex plus
  independent diff & test verification by the supervising agent, with `thread_id`-based
  `resume` rework loops.

---

## Installing on Other Computers

Because this skill is bundled inside the **Codex Orchestrator** Antigravity plugin,
copy the entire `codex/` **plugin** folder to the target machine:

### 1. Antigravity — Global Plugin (All Projects: Codex Console UI + `/codex`)
- **Windows**: `C:\Users\<YourUser>\.gemini\config\plugins\codex`
- **macOS / Linux**: `~/.gemini/config/plugins/codex`

On macOS / Linux, make the shell helper executable (optional if invoked via `bash`):
```bash
chmod +x ~/.gemini/config/plugins/codex/skills/codex/scripts/codex_run.sh
```

### 2. Project-Scoped Skill Only (Share via Git or SVN)
If you only want the `/codex` skill inside a specific repository (without the plugin UI),
copy this `skills/codex/` folder into `<your-repo>/.agents/skills/codex` and commit.

### 3. Other Agent Skills-Compatible Tools
Because this `skills/codex/` folder follows the open `SKILL.md` standard, it can also be
copied standalone into other compatible skill directories (e.g., `~/.claude/skills/codex`).

---

## Prerequisites on Each Machine
1. Install **Codex Desktop App** OR **Codex CLI** (`npm install -g @openai/codex`).
2. Sign in via Codex Desktop App or run `codex login` (or set `OPENAI_API_KEY`).
3. Ensure **Node.js** is on `PATH` (for the plugin's zero-dependency Codex Console UI).
4. For SVN projects, having `svn` CLI installed (e.g., TortoiseSVN with "command line
   client tools" checked, or SlikSVN, or `brew install subversion` / `apt install subversion`)
   enables full `svn status` / `svn diff` automation. Even without `svn` CLI, `exec` /
   `resume` / `review` still work seamlessly.
5. Verify with the built-in health check:
   - **Windows**:
     ```powershell
     powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\.gemini\config\plugins\codex\skills\codex\scripts\codex_run.ps1" -Mode doctor
     ```
   - **macOS / Linux**:
     ```bash
     bash "$HOME/.gemini/config/plugins/codex/skills/codex/scripts/codex_run.sh" doctor
     ```
