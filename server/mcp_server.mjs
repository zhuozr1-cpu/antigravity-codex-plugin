#!/usr/bin/env node
/**
 * Zero-dependency MCP App Stdio Server for the Antigravity `codex` plugin.
 * Speaks JSON-RPC 2.0 over newline-delimited JSON and serves the interactive
 * Codex Console MCP App (`ui://codex-console/app.html`).
 */

import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import readline from 'node:readline';
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const PLUGIN_ROOT = path.resolve(__dirname, '..');
const SKILLS_SCRIPTS_DIR = path.join(PLUGIN_ROOT, 'skills', 'codex', 'scripts');
const PS1_RUNNER = path.join(SKILLS_SCRIPTS_DIR, 'codex_run.ps1');
const SH_RUNNER = path.join(SKILLS_SCRIPTS_DIR, 'codex_run.sh');
const DEFAULT_HTML_PATH = path.join(__dirname, 'app_bundle.html');

const APP_URI = 'ui://codex-console/app.html';
const APP_MIME = 'text/html;profile=mcp-app';
const IS_WIN = process.platform === 'win32';
const WIN_POWERSHELL = (() => {
  if (!IS_WIN) return 'powershell.exe';
  const sysRoot = process.env.SystemRoot || process.env.WINDIR;
  if (sysRoot) {
    const candidate = path.join(sysRoot, 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe');
    if (fs.existsSync(candidate)) return candidate;
  }
  return 'powershell.exe';
})();
const RUNNER_TIMEOUT_MS = Number(process.env.CODEX_CONSOLE_TIMEOUT_MS) > 0
  ? Number(process.env.CODEX_CONSOLE_TIMEOUT_MS)
  : 30000;

function sendJson(msg) {
  process.stdout.write(JSON.stringify(msg) + '\n');
}

function sendResult(id, result) {
  sendJson({ jsonrpc: '2.0', id, result });
}

function sendError(id, code, message, data) {
  const err = { code, message };
  if (data !== undefined) err.data = data;
  sendJson({ jsonrpc: '2.0', id, error: err });
}

function killProcessTree(child) {
  if (!child || !child.pid) return;
  if (IS_WIN) {
    try {
      const killer = spawn('taskkill.exe', ['/PID', String(child.pid), '/T', '/F'], {
        stdio: 'ignore',
        windowsHide: true,
      });
      killer.on('error', () => {
        try { child.kill(); } catch {}
      });
    } catch {
      try { child.kill(); } catch {}
    }
  } else {
    try { child.kill('SIGTERM'); } catch {}
  }
}

function runRunner(mode, options = {}) {
  return new Promise((resolve) => {
    let cmd;
    let args;

    if (IS_WIN) {
      cmd = WIN_POWERSHELL;
      args = ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', PS1_RUNNER, '-Mode', mode];
      if (options.workDir) args.push('-WorkDir', String(options.workDir));
      if (options.includeHidden) args.push('-IncludeHidden');
      if (options.model) args.push('-Model', String(options.model));
      if (options.reasoningEffort) args.push('-ReasoningEffort', String(options.reasoningEffort));
      if (options.scope) args.push('-Scope', String(options.scope));
    } else {
      cmd = 'bash';
      args = [SH_RUNNER, mode];
      if (options.workDir) args.push('--workdir', String(options.workDir));
      if (options.includeHidden) args.push('--include-hidden');
      if (options.model) args.push('--model', String(options.model));
      if (options.reasoningEffort) args.push('--reasoning-effort', String(options.reasoningEffort));
      if (options.scope) args.push('--scope', String(options.scope));
    }

    const child = spawn(cmd, args, {
      stdio: ['ignore', 'pipe', 'pipe'],
      windowsHide: true,
    });

    let stdout = '';
    let stderr = '';
    let timedOut = false;
    let settled = false;
    const finish = (val) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolve(val);
    };

    const timer = setTimeout(() => {
      timedOut = true;
      killProcessTree(child);
    }, RUNNER_TIMEOUT_MS);

    child.stdout.setEncoding('utf8');
    child.stderr.setEncoding('utf8');
    child.stdout.on('data', (chunk) => { stdout += chunk; });
    child.stderr.on('data', (chunk) => { stderr += chunk; });

    child.on('error', (err) => {
      finish({ ok: false, error: `Failed to launch runner (${cmd}): ${err.message}` });
    });

    child.on('close', (code) => {
      if (timedOut) {
        finish({
          ok: false,
          timed_out: true,
          exit_code: 124,
          error: `Runner timed out after ${Math.round(RUNNER_TIMEOUT_MS / 1000)}s`,
        });
        return;
      }
      const trimmed = stdout.trim();
      try {
        const parsed = JSON.parse(trimmed);
        finish(parsed);
      } catch {
        finish({
          ok: false,
          exit_code: code ?? 1,
          error: stderr.trim() || trimmed || `Runner exited with code ${code}`,
        });
      }
    });
  });
}

async function collectConsoleState({ includeHidden = false, skipDoctor = false } = {}) {
  const modelsPromise = runRunner('models', { includeHidden: Boolean(includeHidden) });
  const doctorPromise = skipDoctor ? Promise.resolve(null) : runRunner('doctor');
  const [modelsData, doctorData] = await Promise.all([modelsPromise, doctorPromise]);

  if (modelsData && typeof modelsData === 'object') {
    if (!Array.isArray(modelsData.models)) {
      modelsData.models = modelsData.models ? [modelsData.models] : [];
    }
    for (const m of modelsData.models) {
      if (m && typeof m === 'object' && !Array.isArray(m.supported_reasoning_levels)) {
        m.supported_reasoning_levels = m.supported_reasoning_levels ? [m.supported_reasoning_levels] : [];
      }
    }
  }

  return {
    ok: Boolean(modelsData?.ok) && (skipDoctor || Boolean(doctorData)),
    refreshedAt: new Date().toISOString(),
    platform: process.platform,
    pluginRoot: PLUGIN_ROOT,
    codexHome: modelsData?.codex_home || process.env.CODEX_HOME || path.join(os.homedir(), '.codex'),
    includeHidden: Boolean(includeHidden),
    doctor: doctorData,
    modelsData,
  };
}

function summarizeStateText(state) {
  const doc = state.doctor;
  const eff = state.modelsData?.effective_default || {};
  const list = Array.isArray(state.modelsData?.models) ? state.modelsData.models : [];
  const lines = [
    `Codex Console state refreshed (${state.refreshedAt}):`,
    `- Active default: model=${eff.model || '(codex-builtin)'} (${eff.model_source || 'unknown'}), reasoning=${eff.reasoning_effort || '(codex-builtin)'} (${eff.reasoning_effort_source || 'unknown'})`,
    `- Models available (${state.includeHidden ? 'all' : 'visible'}): ${list.map((m) => m.slug).join(', ') || '(none cached yet)'}`,
  ];
  if (doc) {
    lines.push(`- Codex CLI: ${doc.ok ? 'ready' : 'not ready'} (${doc.codex_version || 'not found'}), login=${doc.login_status || (doc.login_status_ok ? 'ok' : 'not verified')}`);
    lines.push(`- VCS tools: git=${doc.git_available ? 'yes' : 'no'}, svn=${doc.svn_available ? 'yes' : 'no'}`);
  }
  return lines.join('\n');
}

const TOOLS = [
  {
    name: 'open_codex_console',
    title: 'Codex Console',
    description:
      'Open the interactive Codex Console UI to inspect local Codex CLI health (version, login status, Git/SVN, probed capabilities), browse dynamically synced models and per-model reasoning levels, and configure default model/reasoning settings.',
    inputSchema: {
      type: 'object',
      properties: {
        includeHidden: {
          type: 'boolean',
          description: 'Show hidden/preview models from models_cache.json as well as standard listed models.',
        },
      },
      additionalProperties: false,
    },
    _meta: {
      ui: {
        resourceUri: APP_URI,
      },
      'com.google.antigravity/ui': {
        entrypoints: [
          { type: 'aux_pane', title: 'Codex Console' },
          { type: 'global', title: 'Codex Console' },
        ],
      },
    },
  },
  {
    name: 'app_get_state',
    title: 'Refresh Codex Console State',
    description: 'Internal app tool to fetch live Codex CLI doctor health and models catalog.',
    inputSchema: {
      type: 'object',
      properties: {
        includeHidden: { type: 'boolean' },
        skipDoctor: { type: 'boolean' },
      },
      additionalProperties: false,
    },
    _meta: {
      ui: {
        visibility: ['app'],
      },
    },
  },
  {
    name: 'app_save_defaults',
    title: 'Save Default Model & Reasoning Effort',
    description: 'Internal app tool to persist default Codex model and reasoning effort for skill or global scope.',
    inputSchema: {
      type: 'object',
      properties: {
        model: { type: 'string' },
        reasoningEffort: { type: 'string' },
        scope: { type: 'string', enum: ['skill', 'global'] },
        includeHidden: { type: 'boolean' },
      },
      additionalProperties: false,
    },
    _meta: {
      ui: {
        visibility: ['app'],
      },
    },
  },
  {
    name: 'app_clear_defaults',
    title: 'Reset Skill Defaults',
    description: 'Internal app tool to clear /codex skill override so it inherits ~/.codex/config.toml.',
    inputSchema: {
      type: 'object',
      properties: {
        includeHidden: { type: 'boolean' },
      },
      additionalProperties: false,
    },
    _meta: {
      ui: {
        visibility: ['app'],
      },
    },
  },
];

let mutationQueue = Promise.resolve();
function withMutationLock(fn) {
  const next = mutationQueue.then(fn, fn);
  mutationQueue = next.catch(() => {});
  return next;
}

function validateOptionValue(label, raw) {
  if (raw === undefined || raw === null) return { ok: true, value: '' };
  const val = String(raw).trim();
  if (!val) return { ok: true, value: '' };
  if (/[\r\n\0]/.test(val)) {
    return { ok: false, error: `${label} cannot contain newline or control characters.` };
  }
  if (val.startsWith('-')) {
    return { ok: false, error: `${label} cannot start with '-'.` };
  }
  return { ok: true, value: val };
}

async function handleToolCall(name, rawArgs) {
  const args = (rawArgs && typeof rawArgs === 'object') ? rawArgs : {};

  if (name === 'open_codex_console') {
    const state = await collectConsoleState({
      includeHidden: Boolean(args.includeHidden),
      skipDoctor: false,
    });
    return {
      content: [{ type: 'text', text: summarizeStateText(state) }],
      structuredContent: state,
    };
  }

  if (name === 'app_get_state') {
    const state = await collectConsoleState({
      includeHidden: Boolean(args.includeHidden),
      skipDoctor: Boolean(args.skipDoctor),
    });
    return {
      content: [{ type: 'text', text: summarizeStateText(state) }],
      structuredContent: state,
    };
  }

  if (name === 'app_save_defaults') {
    return withMutationLock(async () => {
      const scope = args.scope === 'global' ? 'global' : 'skill';
      const vModel = validateOptionValue('model', args.model);
      const vEffort = validateOptionValue('reasoningEffort', args.reasoningEffort);
      if (!vModel.ok || !vEffort.ok) {
        const errMsg = !vModel.ok ? vModel.error : vEffort.error;
        const state = await collectConsoleState({
          includeHidden: Boolean(args.includeHidden),
          skipDoctor: true,
        });
        return {
          isError: true,
          content: [{ type: 'text', text: `Invalid input: ${errMsg}` }],
          structuredContent: { ...state, actionResult: { ok: false, error: errMsg } },
        };
      }
      const saveRes = await runRunner('set-default', {
        model: vModel.value,
        reasoningEffort: vEffort.value,
        scope,
      });
      const state = await collectConsoleState({
        includeHidden: Boolean(args.includeHidden),
        skipDoctor: true,
      });
      const payload = {
        ...state,
        actionResult: saveRes,
      };
      return {
        isError: !saveRes?.ok,
        content: [
          {
            type: 'text',
            text: saveRes?.ok
              ? `Saved ${scope} default: model=${saveRes.effective_default?.model}, reasoning=${saveRes.effective_default?.reasoning_effort}`
              : `Failed to save defaults: ${saveRes?.error || 'unknown error'}`,
          },
        ],
        structuredContent: payload,
      };
    });
  }

  if (name === 'app_clear_defaults') {
    return withMutationLock(async () => {
      const clearRes = await runRunner('clear-default');
      const state = await collectConsoleState({
        includeHidden: Boolean(args.includeHidden),
        skipDoctor: true,
      });
      const payload = {
        ...state,
        actionResult: clearRes,
      };
      return {
        isError: !clearRes?.ok,
        content: [
          {
            type: 'text',
            text: clearRes?.ok
              ? `Cleared /codex skill override; now inheriting ${clearRes.effective_default?.model || '(codex-builtin)'} / ${clearRes.effective_default?.reasoning_effort || '(codex-builtin)'}`
              : `Failed to clear defaults: ${clearRes?.error || 'unknown error'}`,
          },
        ],
        structuredContent: payload,
      };
    });
  }

  throw { code: -32601, message: `Unknown tool: ${name}` };
}

function readAppHtml() {
  const htmlPath = process.env.CODEX_CONSOLE_HTML || DEFAULT_HTML_PATH;
  if (!fs.existsSync(htmlPath)) {
    throw { code: -32002, message: `MCP App bundle not found at ${htmlPath}` };
  }
  return fs.readFileSync(htmlPath, 'utf8');
}

async function handleRequest(msg) {
  if (!msg || typeof msg !== 'object' || Array.isArray(msg)) {
    sendError(null, -32600, 'Invalid Request');
    return;
  }
  const { id, method, params } = msg;

  // Notifications have no id and must not receive a response
  if (id === undefined || id === null) {
    return;
  }

  try {
    switch (method) {
      case 'initialize': {
        const clientVersion = params?.protocolVersion || '2025-03-26';
        sendResult(id, {
          protocolVersion: clientVersion,
          capabilities: {
            tools: {},
            resources: {},
          },
          serverInfo: {
            name: 'codex-console',
            version: '1.0.0',
          },
        });
        return;
      }

      case 'ping': {
        sendResult(id, {});
        return;
      }

      case 'tools/list': {
        sendResult(id, { tools: TOOLS });
        return;
      }

      case 'tools/call': {
        const result = await handleToolCall(params?.name, params?.arguments);
        sendResult(id, result);
        return;
      }

      case 'resources/list': {
        sendResult(id, {
          resources: [
            {
              uri: APP_URI,
              name: 'Codex Console',
              description: 'Interactive Codex CLI control panel for models, reasoning effort, and environment health.',
              mimeType: APP_MIME,
              _meta: {
                ui: { prefersBorder: false },
              },
            },
          ],
        });
        return;
      }

      case 'resources/read': {
        if (params?.uri !== APP_URI) {
          sendError(id, -32002, `Resource not found: ${params?.uri}`);
          return;
        }
        const html = readAppHtml();
        sendResult(id, {
          contents: [
            {
              uri: APP_URI,
              mimeType: APP_MIME,
              text: html,
              _meta: {
                ui: { prefersBorder: false },
              },
            },
          ],
        });
        return;
      }

      default:
        sendError(id, -32601, `Method not found: ${method}`);
    }
  } catch (err) {
    if (err && typeof err === 'object' && typeof err.code === 'number') {
      sendError(id, err.code, err.message || 'Server error');
    } else {
      sendError(id, -32603, err instanceof Error ? err.message : String(err));
    }
  }
}

let inFlight = 0;
let stdinClosed = false;

function maybeExit() {
  if (stdinClosed && inFlight === 0) {
    process.exit(0);
  }
}

const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on('line', (line) => {
  const trimmed = line.trim();
  if (!trimmed) return;
  let parsed;
  try {
    parsed = JSON.parse(trimmed);
  } catch (err) {
    process.stderr.write(`[codex-console] Invalid JSON line: ${err.message}\n`);
    return;
  }
  inFlight++;
  handleRequest(parsed)
    .catch((err) => {
      process.stderr.write(`[codex-console] Unhandled error: ${err?.stack || err}\n`);
    })
    .finally(() => {
      inFlight--;
      maybeExit();
    });
});

rl.on('close', () => {
  stdinClosed = true;
  maybeExit();
});
