# Antigravity Codex 插件（Codex Orchestrator）

[English](README.md) | **简体中文**

一个开箱即用、跨平台的 **Antigravity 插件**，让 Antigravity 担任**架构师 / 监工 / 独立验收官**，调度你本机官方的 **OpenAI Codex CLI**（`codex exec`）完成代码编写、重构、修 Bug 与独立审查。全程通过子进程调用官方 CLI，**不架设反代、不提取或转发任何登录凭据**。

---

## 核心功能

1. **Codex 控制台（MCP App 可视化界面）**
   - 可从 Antigravity **左侧栏**（独立全屏页）、**右侧辅助面板 `+` 菜单**或对话中（`open_codex_console`）直接打开。
   - 实时展示本机 Codex CLI 版本、登录状态、Git / SVN 可用性，以及运行时 `--help` 参数自探测结果。
   - 自动读取 `$CODEX_HOME/models_cache.json`，动态同步最新模型列表及每个模型支持的推理等级（如 `low` / `medium` / `high` / `xhigh` / `max` 以及未来新等级）。
   - 支持保存为 **仅 `/codex` 生效**（写入 `$CODEX_HOME/agy-codex-defaults.json`，不动桌面端）或 **同步 Codex 全局**（写入 `$CODEX_HOME/config.toml`），并支持一键恢复跟随桌面端。
   - 在对话侧边栏打开时，支持直接填写任务并一键派发到 `/codex`。

2. **`/codex` 编排技能（`skills/codex/SKILL.md`）**
   - **6 步质量闭环**：环境侦察与配置解析 → 生成含「强制自检门禁」的任务书 → 跨平台 Runner 调度（`codex_run.ps1` / `codex_run.sh`）→ Codex 沙箱执行并自检 → Antigravity 独立复核 diff 与测试 → 发现问题时基于原 `thread_id` 自动 `resume` 精准返工。
   - **Git + SVN + 普通目录双原生支持**：自动向上探测 `.git`（含 worktree/submodule）与 `.svn`，非 Git 目录自动附加 `--skip-git-repo-check`，`review` 模式同时支持 Git（`codex exec review`）与 SVN（自动采集 `svn status` / `svn diff` / `svn log -c rXXX` 只读审查）。
   - **面向未来版本兼容**：运行时动态探测 `--help` 支持的命令行参数，JSONL 事件容错解析，全目录零硬编码本机路径。

---

## 安装方法

### 前置依赖
1. 已安装并登录 **Codex 桌面端** 或 **Codex CLI**（`npm install -g @openai/codex`）。
2. 系统 `PATH` 中有 **Node.js**（用于运行零依赖的 `server/mcp_server.mjs`，无需 `npm install`）。
3. *（可选，用于 SVN 差异自动化）* 安装 `svn` 命令行工具（如 Windows 下的 `SlikSVN` / `TortoiseSVN` 命令行工具，或 macOS `brew install subversion`）。

### 通过 Git 安装（推荐）
直接克隆到 Antigravity 的全局插件目录（目录名保持为 `codex`）：

- **Windows (PowerShell)**：
  ```powershell
  git clone https://github.com/zhuozr1-cpu/antigravity-codex-plugin.git "$env:USERPROFILE\.gemini\config\plugins\codex"
  ```
- **macOS / Linux**：
  ```bash
  git clone https://github.com/zhuozr1-cpu/antigravity-codex-plugin.git ~/.gemini/config/plugins/codex
  chmod +x ~/.gemini/config/plugins/codex/skills/codex/scripts/codex_run.sh
  ```

### 通过 Release 压缩包安装
前往 [Releases 页面](https://github.com/zhuozr1-cpu/antigravity-codex-plugin/releases) 下载 `antigravity-codex-plugin-v1.0.0.zip`，解压后放到：
- **Windows**：`C:\Users\<你的用户名>\.gemini\config\plugins\codex`
- **macOS / Linux**：`~/.gemini/config/plugins/codex`

---

## 使用方式

- **对话指挥**：直接输入 `/codex 你的任务`（例如：`/codex 修复当前模块 Bug 并跑通单测`、`/codex 审查未提交改动`）。
- **临时切换模型/推理等级**：在 `/codex` 指令里自然说明即可（如 `/codex 用 max 推理等级重构 ...`）。
- **图形控制台**：在 Antigravity 左侧栏或右侧辅助面板 `+` 菜单中打开 **Codex Console**。
