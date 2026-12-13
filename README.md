# Codex Orchestrator Plugin for Antigravity

A self-contained, cross-platform Antigravity plugin bundling:
1. **Codex Console (MCP App UI)**: An interactive dashboard openable from the **left sidebar** (full page), the **right auxiliary pane "+" menu**, or chat (`open_codex_console`), featuring:
   - Live Codex CLI health, version, login status, Git/SVN availability, and runtime CLI capability detection.
   - Live model & per-model reasoning effort configurator automatically synced from `$CODEX_HOME/models_cache.json` (new OpenAI models and effort levels like `ultra` appear automatically with zero edits).
   - Default persistence for either `/codex`-only (`$CODEX_HOME/agy-codex-defaults.json`) or Codex global (`$CODEX_HOME/config.toml`), plus one-click reset.
   - Quick `/codex` task dispatcher (when opened inside a conversation side pane).
2. **`/codex` Skill (`skills/codex/SKILL.md`)**: Full 6-step Architect/Supervisor/Reviewer SOP with Git & SVN native support, Mandatory Self-Check Gate inside Codex, independent diff & test verification, `thread_id` rework loops, and runtime `--help` forward compatibility.

## Cross-Computer Migration (Windows / macOS / Linux)

Copy this entire `codex/` folder to the target machine's global plugins directory:
- **Windows**: `C:\Users\<YourUser>\.gemini\config\plugins\codex`
- **macOS / Linux**: `~/.gemini/config/plugins/codex`

Prerequisites on the target machine:
1. **Codex Desktop App** or **Codex CLI** (`npm install -g @openai/codex`), signed in.
2. **Node.js** on `PATH` (for the zero-dependency `server/mcp_server.mjs` MCP App UI server — no `npm install` needed!).
3. *(Optional, for SVN diff automation)* `svn` CLI (e.g., SlikSVN / TortoiseSVN command-line tools / `brew install subversion`).
4. On macOS / Linux, make the shell runner executable if desired:
   ```bash
   chmod +x ~/.gemini/config/plugins/codex/skills/codex/scripts/codex_run.sh
   ```
