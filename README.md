# Antigravity Codex Plugin

**English** | [简体中文](README.zh-CN.md)

A self-contained, cross-platform **Antigravity plugin** (`Codex Orchestrator`) that lets Antigravity act as **Architect / Supervisor / Independent Reviewer** while delegating implementation, refactoring, bug-fixing, and second-opinion code review to your local **OpenAI Codex CLI** (`codex exec`) — with zero reverse-proxy or token extraction.

---

## Key Features

1. **Codex Console (MCP App UI)**
   - Open from the **left sidebar** (full page), the **right auxiliary pane `+` menu**, or chat (`open_codex_console`).
   - Displays live Codex CLI version, authentication status, Git/SVN availability, and runtime `--help` capability detection.
   - Dynamically syncs available models and per-model reasoning levels (e.g. `low`, `medium`, `high`, `xhigh`, `max`, or future levels) from `$CODEX_HOME/models_cache.json`.
   - Persists defaults either for **`/codex` only** (`$CODEX_HOME/agy-codex-defaults.json`) or **Codex global** (`$CODEX_HOME/config.toml`), plus one-click reset.
   - Includes a quick `/codex` task dispatcher when opened in a conversation side pane.

2. **`/codex` Skill (`skills/codex/SKILL.md`)**
   - **6-step closed-loop workflow**: Reconnaissance → Task Spec with Mandatory Self-Check Gate → Cross-platform Runner (`codex_run.ps1` / `codex_run.sh`) → Codex execution + self-check → Independent diff/test verification → `thread_id`-based `resume` rework loop.
   - **Git + SVN + Plain Workspace Native**: Auto-detects `.git` (including worktrees/submodules) and `.svn`, automatically enables `--skip-git-repo-check` for SVN/non-Git directories, and supports read-only `review` for both Git (`codex exec review`) and SVN (`svn status` / `svn diff` / `svn log -c rXXX`).
   - **Future-proof**: Probes `codex --help` at runtime, parses JSONL with schema tolerance, and requires zero hardcoded user/machine paths.

---

## Installation

### Prerequisites
1. **OpenAI Codex Desktop App** or **Codex CLI** (`npm install -g @openai/codex`), signed in (`codex login` or Desktop App login).
2. **Node.js** on `PATH` (runs the zero-dependency `server/mcp_server.mjs` — no `npm install` needed).
3. *(Optional, for SVN diff automation)* `svn` CLI (`SlikSVN`, `TortoiseSVN` command-line tools, or `brew install subversion`).

### Install via Git
Clone directly into Antigravity's global plugins directory as `codex`:

- **Windows (PowerShell)**:
  ```powershell
  git clone https://github.com/zhuozr1-cpu/antigravity-codex-plugin.git "$env:USERPROFILE\.gemini\config\plugins\codex"
  ```
- **macOS / Linux**:
  ```bash
  git clone https://github.com/zhuozr1-cpu/antigravity-codex-plugin.git ~/.gemini/config/plugins/codex
  chmod +x ~/.gemini/config/plugins/codex/skills/codex/scripts/codex_run.sh
  ```

### Install via Release Archive
Download `antigravity-codex-plugin-v1.0.0.zip` from [Releases](https://github.com/zhuozr1-cpu/antigravity-codex-plugin/releases) and extract it to:
- **Windows**: `C:\Users\<YourUser>\.gemini\config\plugins\codex`
- **macOS / Linux**: `~/.gemini/config/plugins/codex`

---

## Usage

- **In chat**: Type `/codex <your task>` (e.g., `/codex fix the bug in module X and run unit tests`, `/codex review uncommitted changes`).
- **Temporary model/reasoning override**: Mention it naturally in `/codex`, e.g., `/codex use high reasoning to refactor ...`.
- **Visual console**: Click **Codex Console** in the Antigravity sidebar or auxiliary pane `+` menu.
