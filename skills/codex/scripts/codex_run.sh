#!/usr/bin/env bash
# Portable, future-proof macOS / Linux / Git-Bash runner for OpenAI Codex CLI (`codex exec`)
# with native Git, SVN, non-VCS workspace support, and dynamic model/reasoning management.
# Dynamically probes supported CLI flags via `--help` and reads available models from
# `$CODEX_HOME/models_cache.json`. Compatible with macOS default Bash 3.2+ and Linux Bash 4+/5+.
# Mirrors scripts/codex_run.ps1 so the /codex skill works identically across OSes.

set -euo pipefail

HAS_PYTHON3=0
if command -v python3 >/dev/null 2>&1 && python3 -c 'import json' >/dev/null 2>&1; then
  HAS_PYTHON3=1
fi

HAS_NODE=0
if command -v node >/dev/null 2>&1 && node -e 'process.exit(0)' >/dev/null 2>&1; then
  HAS_NODE=1
fi

json_escape() {
  if [[ "$HAS_PYTHON3" -eq 1 ]]; then
    python3 -c 'import json,sys; print(json.dumps(sys.stdin.read(), ensure_ascii=False))'
  else
    awk '
      BEGIN { first = 1; printf "\"" }
      {
        gsub(/\\/, "\\\\")
        gsub(/"/, "\\\"")
        gsub(/\r/, "\\r")
        gsub(/\t/, "\\t")
        if (!first) printf "\\n"
        printf "%s", $0
        first = 0
      }
      END { printf "\"" }
    '
  fi
}

fail_json() {
  local msg="$1"
  local code="${2:-2}"
  printf '{"ok":false,"exit_code":%s,"error":%s}\n' "$code" "$(printf '%s' "$msg" | json_escape)"
  exit "$code"
}

MODE="${1:-}"
if [[ -z "$MODE" ]]; then
  fail_json "Usage: codex_run.sh <doctor|models|set-default|clear-default|exec|resume|review> [options]" 2
fi
shift || true

WORKDIR="$(pwd)"
SANDBOX="workspace-write"
PROMPT=""
PROMPT_FILE=""
SESSION_ID=""
LAST_SESSION=0
MODEL=""
REASONING_EFFORT=""
SCOPE="skill"
INCLUDE_HIDDEN=0
OUTPUT_FILE=""
JSON_LOG_FILE=""
SKIP_GIT_REPO_CHECK=0
EPHEMERAL=0
UNCOMMITTED=0
BASE_BRANCH=""
COMMIT_SHA=""
TIMEOUT_SEC=600
IMAGES=()
EXTRA_ARGS=()

need_arg() {
  if [[ "$2" -lt 2 ]]; then
    fail_json "Option '$1' requires a value." 2
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --workdir|-C) need_arg "$1" "$#"; WORKDIR="$2"; shift 2 ;;
    --sandbox|-s) need_arg "$1" "$#"; SANDBOX="$2"; shift 2 ;;
    --prompt) need_arg "$1" "$#"; PROMPT="$2"; shift 2 ;;
    --prompt-file) need_arg "$1" "$#"; PROMPT_FILE="$2"; shift 2 ;;
    --session-id) need_arg "$1" "$#"; SESSION_ID="$2"; shift 2 ;;
    --last) LAST_SESSION=1; shift ;;
    --model|-m) need_arg "$1" "$#"; MODEL="$2"; shift 2 ;;
    --reasoning-effort) need_arg "$1" "$#"; REASONING_EFFORT="$2"; shift 2 ;;
    --scope) need_arg "$1" "$#"; SCOPE="$2"; shift 2 ;;
    --include-hidden) INCLUDE_HIDDEN=1; shift ;;
    --output-file|-o) need_arg "$1" "$#"; OUTPUT_FILE="$2"; shift 2 ;;
    --json-log-file) need_arg "$1" "$#"; JSON_LOG_FILE="$2"; shift 2 ;;
    --image|-i) need_arg "$1" "$#"; IMAGES+=("$2"); shift 2 ;;
    --extra-arg) need_arg "$1" "$#"; EXTRA_ARGS+=("$2"); shift 2 ;;
    --skip-git-repo-check) SKIP_GIT_REPO_CHECK=1; shift ;;
    --ephemeral) EPHEMERAL=1; shift ;;
    --uncommitted) UNCOMMITTED=1; shift ;;
    --base-branch) need_arg "$1" "$#"; BASE_BRANCH="$2"; shift 2 ;;
    --commit-sha) need_arg "$1" "$#"; COMMIT_SHA="$2"; shift 2 ;;
    --timeout) need_arg "$1" "$#"; TIMEOUT_SEC="$2"; shift 2 ;;
    *)
      fail_json "Unknown argument: $1" 2
      ;;
  esac
done

case "$SANDBOX" in
  read-only|workspace-write|danger-full-access) ;;
  *) fail_json "Invalid --sandbox '$SANDBOX'. Use 'read-only', 'workspace-write', or 'danger-full-access'." 2 ;;
esac

if ! printf '%s' "$TIMEOUT_SEC" | grep -Eq '^[0-9]+$' || [[ "$TIMEOUT_SEC" -le 0 ]]; then
  fail_json "Invalid --timeout '$TIMEOUT_SEC'. Must be a positive integer." 2
fi

CODEX_HOME_DIR="${CODEX_HOME:-$HOME/.codex}"
SKILL_DEFAULTS_PATH="$CODEX_HOME_DIR/agy-codex-defaults.json"
CONFIG_TOML_PATH="$CODEX_HOME_DIR/config.toml"
MODELS_CACHE_PATH="$CODEX_HOME_DIR/models_cache.json"

# Read top-level defaults from config.toml (before first [table]) and skill defaults JSON
GLOBAL_MODEL=""
GLOBAL_EFFORT=""
if [[ -f "$CONFIG_TOML_PATH" ]]; then
  GLOBAL_MODEL="$(awk '
    NR == 1 { sub(/^\357\273\277/, "") }
    /^[[:space:]]*\[/ { exit }
    /^[[:space:]]*model[[:space:]]*=/ {
      sub(/^[^=]+=[[:space:]]*["\047]/, "")
      sub(/["\047].*$/, "")
      gsub(/\r/, "")
      print; exit
    }
  ' "$CONFIG_TOML_PATH" || true)"
  GLOBAL_EFFORT="$(awk '
    NR == 1 { sub(/^\357\273\277/, "") }
    /^[[:space:]]*\[/ { exit }
    /^[[:space:]]*model_reasoning_effort[[:space:]]*=/ {
      sub(/^[^=]+=[[:space:]]*["\047]/, "")
      sub(/["\047].*$/, "")
      gsub(/\r/, "")
      print; exit
    }
  ' "$CONFIG_TOML_PATH" || true)"
fi

SKILL_MODEL=""
SKILL_EFFORT=""
read_skill_defaults() {
  SKILL_MODEL=""
  SKILL_EFFORT=""
  [[ -f "$SKILL_DEFAULTS_PATH" ]] || return 0
  if [[ "$HAS_PYTHON3" -eq 1 ]]; then
    SKILL_MODEL="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1],encoding="utf-8")); print(d.get("model") or "")' "$SKILL_DEFAULTS_PATH" 2>/dev/null || true)"
    SKILL_EFFORT="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1],encoding="utf-8")); print(d.get("reasoning_effort") or "")' "$SKILL_DEFAULTS_PATH" 2>/dev/null || true)"
  else
    SKILL_MODEL="$(awk '/"model"[[:space:]]*:[[:space:]]*"/ { if (match($0, /"model"[[:space:]]*:[[:space:]]*"[^"]+"/)) { s=substr($0,RSTART,RLENGTH); sub(/^[^:]+:[[:space:]]*"/,"",s); sub(/"$/,"",s); print s; exit } }' "$SKILL_DEFAULTS_PATH" || true)"
    SKILL_EFFORT="$(awk '/"reasoning_effort"[[:space:]]*:[[:space:]]*"/ { if (match($0, /"reasoning_effort"[[:space:]]*:[[:space:]]*"[^"]+"/)) { s=substr($0,RSTART,RLENGTH); sub(/^[^:]+:[[:space:]]*"/,"",s); sub(/"$/,"",s); print s; exit } }' "$SKILL_DEFAULTS_PATH" || true)"
  fi
}

compute_effective_defaults() {
  read_skill_defaults
  EFF_DEF_MODEL="$GLOBAL_MODEL"
  EFF_DEF_MODEL_SRC="codex-global"
  if [[ -n "$SKILL_MODEL" ]]; then
    EFF_DEF_MODEL="$SKILL_MODEL"
    EFF_DEF_MODEL_SRC="skill"
  elif [[ -z "$GLOBAL_MODEL" ]]; then
    EFF_DEF_MODEL_SRC="codex-builtin"
  fi

  EFF_DEF_EFFORT="$GLOBAL_EFFORT"
  EFF_DEF_EFFORT_SRC="codex-global"
  if [[ -n "$SKILL_EFFORT" ]]; then
    EFF_DEF_EFFORT="$SKILL_EFFORT"
    EFF_DEF_EFFORT_SRC="skill"
  elif [[ -z "$GLOBAL_EFFORT" ]]; then
    EFF_DEF_EFFORT_SRC="codex-builtin"
  fi
}

compute_effective_defaults

# === MODE: models ===
if [[ "$MODE" == "models" ]]; then
  if [[ "$HAS_PYTHON3" -eq 1 ]]; then
    python3 - "$CODEX_HOME_DIR" "$MODELS_CACHE_PATH" "$INCLUDE_HIDDEN" "$EFF_DEF_MODEL" "$EFF_DEF_MODEL_SRC" "$EFF_DEF_EFFORT" "$EFF_DEF_EFFORT_SRC" "$SKILL_MODEL" "$SKILL_EFFORT" "$GLOBAL_MODEL" "$GLOBAL_EFFORT" <<'PY'
import json, os, sys
codex_home, cache_path, inc_hidden, eff_m, eff_ms, eff_e, eff_es, sk_m, sk_e, gl_m, gl_e = sys.argv[1:]
inc_hidden = (inc_hidden == "1")
cache_found = os.path.isfile(cache_path)
fetched_at = None
total = 0
models_out = []
if cache_found:
    try:
        with open(cache_path, "r", encoding="utf-8", errors="replace") as f:
            data = json.load(f)
        fetched_at = data.get("fetched_at")
        raw_models = data.get("models") or []
        total = len(raw_models)
        for m in raw_models:
            if not isinstance(m, dict) or not m.get("slug"):
                continue
            vis = m.get("visibility") or "list"
            if not inc_hidden and vis != "list":
                continue
            efforts = []
            for lv in (m.get("supported_reasoning_levels") or []):
                if isinstance(lv, str):
                    efforts.append({"effort": lv, "description": ""})
                elif isinstance(lv, dict) and lv.get("effort"):
                    efforts.append({"effort": str(lv["effort"]), "description": str(lv.get("description") or "")})
            models_out.append({
                "slug": str(m.get("slug") or ""),
                "display_name": str(m.get("display_name") or m.get("slug") or ""),
                "description": str(m.get("description") or ""),
                "visibility": vis,
                "priority": int(m.get("priority") if m.get("priority") is not None else 999),
                "default_reasoning_level": m.get("default_reasoning_level"),
                "supported_reasoning_levels": efforts,
            })
        models_out.sort(key=lambda x: (x["priority"], x["slug"]))
    except Exception:
        pass

out = {
    "ok": True,
    "mode": "models",
    "codex_home": codex_home,
    "cache_found": cache_found,
    "fetched_at": fetched_at,
    "include_hidden": inc_hidden,
    "total_cached": total,
    "effective_default": {
        "model": eff_m or None,
        "model_source": eff_ms,
        "reasoning_effort": eff_e or None,
        "reasoning_effort_source": eff_es,
    },
    "skill_defaults": {"exists": bool(sk_m or sk_e), "model": sk_m or None, "reasoning_effort": sk_e or None},
    "global_defaults": {"exists": bool(gl_m or gl_e), "model": gl_m or None, "reasoning_effort": gl_e or None},
    "models": models_out,
    "note": None if cache_found else "models_cache.json not found yet; open Codex Desktop or run one `codex exec` turn to populate the live model list.",
}
print(json.dumps(out, ensure_ascii=False, indent=2))
PY
  elif [[ "$HAS_NODE" -eq 1 ]]; then
    node - "$CODEX_HOME_DIR" "$MODELS_CACHE_PATH" "$INCLUDE_HIDDEN" "$EFF_DEF_MODEL" "$EFF_DEF_MODEL_SRC" "$EFF_DEF_EFFORT" "$EFF_DEF_EFFORT_SRC" "$SKILL_MODEL" "$SKILL_EFFORT" "$GLOBAL_MODEL" "$GLOBAL_EFFORT" <<'JS'
const fs = require('node:fs');
const [codexHome, cachePath, incHiddenArg, effM, effMs, effE, effEs, skM, skE, glM, glE] = process.argv.slice(2);
const incHidden = incHiddenArg === '1';
const cacheFound = fs.existsSync(cachePath);
let fetchedAt = null;
let total = 0;
const modelsOut = [];
if (cacheFound) {
  try {
    const data = JSON.parse(fs.readFileSync(cachePath, 'utf8'));
    fetchedAt = data.fetched_at ?? null;
    const rawModels = Array.isArray(data.models) ? data.models : [];
    total = rawModels.length;
    for (const m of rawModels) {
      if (!m || typeof m !== 'object' || !m.slug) continue;
      const vis = m.visibility || 'list';
      if (!incHidden && vis !== 'list') continue;
      const efforts = [];
      for (const lv of (Array.isArray(m.supported_reasoning_levels) ? m.supported_reasoning_levels : [])) {
        if (typeof lv === 'string') {
          efforts.push({ effort: lv, description: '' });
        } else if (lv && typeof lv === 'object' && lv.effort) {
          efforts.push({ effort: String(lv.effort), description: String(lv.description || '') });
        }
      }
      modelsOut.push({
        slug: String(m.slug),
        display_name: String(m.display_name || m.slug),
        description: String(m.description || ''),
        visibility: String(vis),
        priority: m.priority != null ? Number(m.priority) : 999,
        default_reasoning_level: m.default_reasoning_level ?? null,
        supported_reasoning_levels: efforts,
      });
    }
    modelsOut.sort((a, b) => (a.priority - b.priority) || a.slug.localeCompare(b.slug));
  } catch {}
}
const out = {
  ok: true,
  mode: 'models',
  codex_home: codexHome,
  cache_found: cacheFound,
  fetched_at: fetchedAt,
  include_hidden: incHidden,
  total_cached: total,
  effective_default: {
    model: effM || null,
    model_source: effMs,
    reasoning_effort: effE || null,
    reasoning_effort_source: effEs,
  },
  skill_defaults: { exists: Boolean(skM || skE), model: skM || null, reasoning_effort: skE || null },
  global_defaults: { exists: Boolean(glM || glE), model: glM || null, reasoning_effort: glE || null },
  models: modelsOut,
  note: cacheFound ? null : 'models_cache.json not found yet; open Codex Desktop or run one `codex exec` turn to populate the live model list.',
};
process.stdout.write(JSON.stringify(out, null, 2) + '\n');
JS
  elif command -v jq >/dev/null 2>&1 && [[ -f "$MODELS_CACHE_PATH" ]]; then
    FETCHED_AT="$(jq -r '.fetched_at // empty' "$MODELS_CACHE_PATH" 2>/dev/null || true)"
    TOTAL_CACHED="$(jq '.models | length' "$MODELS_CACHE_PATH" 2>/dev/null || echo 0)"
    MODELS_JSON="$(jq --argjson inc "$INCLUDE_HIDDEN" '[.models[] | select(.slug != null) | select($inc == 1 or (.visibility // "list") == "list") | {slug, display_name: (.display_name // .slug), description: (.description // ""), visibility: (.visibility // "list"), priority: (.priority // 999), default_reasoning_level: (.default_reasoning_level // null), supported_reasoning_levels: [(.supported_reasoning_levels // [])[] | if type == "string" then {effort: ., description: ""} else {effort: .effort, description: (.description // "")} end]}] | sort_by(.priority, .slug)' "$MODELS_CACHE_PATH" 2>/dev/null || echo '[]')"
    cat <<EOF
{
  "ok": true,
  "mode": "models",
  "codex_home": $(printf '%s' "$CODEX_HOME_DIR" | json_escape),
  "cache_found": true,
  "fetched_at": $(if [[ -n "$FETCHED_AT" ]]; then printf '%s' "$FETCHED_AT" | json_escape; else echo "null"; fi),
  "include_hidden": $([[ "$INCLUDE_HIDDEN" -eq 1 ]] && echo "true" || echo "false"),
  "total_cached": $TOTAL_CACHED,
  "effective_default": {
    "model": $(if [[ -n "$EFF_DEF_MODEL" ]]; then printf '%s' "$EFF_DEF_MODEL" | json_escape; else echo "null"; fi),
    "model_source": $(printf '%s' "$EFF_DEF_MODEL_SRC" | json_escape),
    "reasoning_effort": $(if [[ -n "$EFF_DEF_EFFORT" ]]; then printf '%s' "$EFF_DEF_EFFORT" | json_escape; else echo "null"; fi),
    "reasoning_effort_source": $(printf '%s' "$EFF_DEF_EFFORT_SRC" | json_escape)
  },
  "skill_defaults": {
    "exists": $([[ -n "$SKILL_MODEL" || -n "$SKILL_EFFORT" ]] && echo "true" || echo "false"),
    "model": $(if [[ -n "$SKILL_MODEL" ]]; then printf '%s' "$SKILL_MODEL" | json_escape; else echo "null"; fi),
    "reasoning_effort": $(if [[ -n "$SKILL_EFFORT" ]]; then printf '%s' "$SKILL_EFFORT" | json_escape; else echo "null"; fi)
  },
  "global_defaults": {
    "exists": $([[ -n "$GLOBAL_MODEL" || -n "$GLOBAL_EFFORT" ]] && echo "true" || echo "false"),
    "model": $(if [[ -n "$GLOBAL_MODEL" ]]; then printf '%s' "$GLOBAL_MODEL" | json_escape; else echo "null"; fi),
    "reasoning_effort": $(if [[ -n "$GLOBAL_EFFORT" ]]; then printf '%s' "$GLOBAL_EFFORT" | json_escape; else echo "null"; fi)
  },
  "models": $MODELS_JSON,
  "note": null
}
EOF
  else
    # Pure POSIX/BSD-awk fallback without python3, node, or jq (avoids GNU-only multi-char RS)
    CACHE_FOUND="false"
    [[ -f "$MODELS_CACHE_PATH" ]] && CACHE_FOUND="true"
    MODELS_JSON="[]"
    FETCHED_AT=""
    TOTAL_CACHED="0"
    if [[ "$CACHE_FOUND" == "true" ]]; then
      FETCHED_AT="$(awk '{ if (match($0, /"fetched_at"[[:space:]]*:[[:space:]]*"[^"]+"/)) { s=substr($0,RSTART,RLENGTH); sub(/^[^:]+:[[:space:]]*"/,"",s); sub(/"$/,"",s); print s; exit } }' "$MODELS_CACHE_PATH" || true)"
      MODELS_JSON="$(awk -v inc="$INCLUDE_HIDDEN" '
        { buf = buf " " $0 }
        END {
          printf "["
          first = 1
          rem = buf
          while (match(rem, /"slug"[[:space:]]*:[[:space:]]*"[^"]+"/)) {
            slug_tok = substr(rem, RSTART, RLENGTH)
            slug = slug_tok; sub(/^[^:]+:[[:space:]]*"/, "", slug); sub(/"$/, "", slug)
            after = substr(rem, RSTART + RLENGTH)
            next_pos = match(after, /"slug"[[:space:]]*:[[:space:]]*"[^"]+"/)
            if (next_pos > 0) {
              rec = substr(after, 1, next_pos - 1)
              rem = substr(after, next_pos)
            } else {
              rec = after
              rem = ""
            }
            disp = slug
            if (match(rec, /"display_name"[[:space:]]*:[[:space:]]*"[^"]+"/)) {
              disp = substr(rec, RSTART, RLENGTH); sub(/^[^:]+:[[:space:]]*"/, "", disp); sub(/"$/, "", disp)
            }
            vis = "list"
            if (match(rec, /"visibility"[[:space:]]*:[[:space:]]*"[^"]+"/)) {
              vis = substr(rec, RSTART, RLENGTH); sub(/^[^:]+:[[:space:]]*"/, "", vis); sub(/"$/, "", vis)
            }
            defl = ""
            if (match(rec, /"default_reasoning_level"[[:space:]]*:[[:space:]]*"[^"]+"/)) {
              defl = substr(rec, RSTART, RLENGTH); sub(/^[^:]+:[[:space:]]*"/, "", defl); sub(/"$/, "", defl)
            }
            effs = ""
            erem = rec
            while (match(erem, /"effort"[[:space:]]*:[[:space:]]*"[^"]+"/)) {
              e = substr(erem, RSTART, RLENGTH); sub(/^[^:]+:[[:space:]]*"/, "", e); sub(/"$/, "", e)
              if (effs != "") effs = effs ","
              effs = effs "{\"effort\":\"" e "\"}"
              erem = substr(erem, RSTART + RLENGTH)
            }
            if (slug != "" && (inc == 1 || vis == "list")) {
              if (!first) printf ","
              printf "{\"slug\":\"%s\",\"display_name\":\"%s\",\"visibility\":\"%s\",\"default_reasoning_level\":\"%s\",\"supported_reasoning_levels\":[%s]}", slug, disp, vis, defl, effs
              first = 0
            }
          }
          printf "]"
        }
      ' "$MODELS_CACHE_PATH" || echo '[]')"
      TOTAL_CACHED="$(awk '{ buf = buf " " $0 } END { c = 0; while (match(buf, /"slug"[[:space:]]*:[[:space:]]*"[^"]+"/)) { c++; buf = substr(buf, RSTART + RLENGTH) } print c }' "$MODELS_CACHE_PATH" || echo 0)"
    fi
    NOTE_JSON="null"
    if [[ "$CACHE_FOUND" != "true" ]]; then
      NOTE_JSON="$(printf '%s' 'models_cache.json not found yet; open Codex Desktop or run one `codex exec` turn to populate the live model list.' | json_escape)"
    fi
    cat <<EOF
{
  "ok": true,
  "mode": "models",
  "codex_home": $(printf '%s' "$CODEX_HOME_DIR" | json_escape),
  "cache_found": $CACHE_FOUND,
  "fetched_at": $(if [[ -n "$FETCHED_AT" ]]; then printf '%s' "$FETCHED_AT" | json_escape; else echo "null"; fi),
  "include_hidden": $([[ "$INCLUDE_HIDDEN" -eq 1 ]] && echo "true" || echo "false"),
  "total_cached": $TOTAL_CACHED,
  "effective_default": {
    "model": $(if [[ -n "$EFF_DEF_MODEL" ]]; then printf '%s' "$EFF_DEF_MODEL" | json_escape; else echo "null"; fi),
    "model_source": $(printf '%s' "$EFF_DEF_MODEL_SRC" | json_escape),
    "reasoning_effort": $(if [[ -n "$EFF_DEF_EFFORT" ]]; then printf '%s' "$EFF_DEF_EFFORT" | json_escape; else echo "null"; fi),
    "reasoning_effort_source": $(printf '%s' "$EFF_DEF_EFFORT_SRC" | json_escape)
  },
  "skill_defaults": {
    "exists": $([[ -n "$SKILL_MODEL" || -n "$SKILL_EFFORT" ]] && echo "true" || echo "false"),
    "model": $(if [[ -n "$SKILL_MODEL" ]]; then printf '%s' "$SKILL_MODEL" | json_escape; else echo "null"; fi),
    "reasoning_effort": $(if [[ -n "$SKILL_EFFORT" ]]; then printf '%s' "$SKILL_EFFORT" | json_escape; else echo "null"; fi)
  },
  "global_defaults": {
    "exists": $([[ -n "$GLOBAL_MODEL" || -n "$GLOBAL_EFFORT" ]] && echo "true" || echo "false"),
    "model": $(if [[ -n "$GLOBAL_MODEL" ]]; then printf '%s' "$GLOBAL_MODEL" | json_escape; else echo "null"; fi),
    "reasoning_effort": $(if [[ -n "$GLOBAL_EFFORT" ]]; then printf '%s' "$GLOBAL_EFFORT" | json_escape; else echo "null"; fi)
  },
  "models": $MODELS_JSON,
  "note": $NOTE_JSON
}
EOF
  fi
  exit 0
fi

# === MODE: set-default ===
if [[ "$MODE" == "set-default" ]]; then
  MODEL="$(printf '%s' "$MODEL" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
  REASONING_EFFORT="$(printf '%s' "$REASONING_EFFORT" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
  if [[ -z "$MODEL" && -z "$REASONING_EFFORT" ]]; then
    fail_json "Mode 'set-default' requires at least --model or --reasoning-effort." 2
  fi
  if [[ "$SCOPE" != "skill" && "$SCOPE" != "global" ]]; then
    fail_json "Invalid --scope '$SCOPE'. Use 'skill' or 'global'." 2
  fi

  WARNINGS_JSON="[]"
  if [[ -f "$MODELS_CACHE_PATH" ]]; then
    TARGET_M="${MODEL:-$EFF_DEF_MODEL}"
    if [[ "$HAS_PYTHON3" -eq 1 ]]; then
      WARNINGS_JSON="$(python3 - "$MODELS_CACHE_PATH" "$MODEL" "$TARGET_M" "$REASONING_EFFORT" <<'PY' 2>/dev/null || echo '[]'
import json, sys
cache_path, new_m, target_m, new_e = sys.argv[1:]
warnings = []
data = json.load(open(cache_path, "r", encoding="utf-8", errors="replace"))
models = data.get("models") or []
fetched = data.get("fetched_at")
matched = next((m for m in models if isinstance(m, dict) and m.get("slug") == target_m), None)
if new_m and not matched:
    warnings.append(f"Model '{new_m}' is not in current models_cache.json (fetched_at={fetched}). Saved anyway in case it is newly released.")
if new_e and matched:
    sup = [lv if isinstance(lv, str) else lv.get("effort") for lv in (matched.get("supported_reasoning_levels") or []) if lv]
    if sup and new_e not in sup:
        warnings.append(f"Reasoning effort '{new_e}' is not listed for model '{matched.get('slug')}' (supported: {', '.join(sup)}). Saved anyway.")
print(json.dumps(warnings, ensure_ascii=False))
PY
)"
    elif [[ "$HAS_NODE" -eq 1 ]]; then
      WARNINGS_JSON="$(node - "$MODELS_CACHE_PATH" "$MODEL" "$TARGET_M" "$REASONING_EFFORT" <<'JS' 2>/dev/null || echo '[]'
const fs = require('node:fs');
const [cachePath, newM, targetM, newE] = process.argv.slice(2);
const warnings = [];
const data = JSON.parse(fs.readFileSync(cachePath, 'utf8'));
const models = Array.isArray(data.models) ? data.models : [];
const matched = models.find((m) => m && m.slug === targetM);
if (newM && !matched) {
  warnings.push(`Model '${newM}' is not in current models_cache.json (fetched_at=${data.fetched_at}). Saved anyway in case it is newly released.`);
}
if (newE && matched) {
  const sup = (Array.isArray(matched.supported_reasoning_levels) ? matched.supported_reasoning_levels : [])
    .map((lv) => (typeof lv === 'string' ? lv : lv && lv.effort)).filter(Boolean);
  if (sup.length > 0 && !sup.includes(newE)) {
    warnings.push(`Reasoning effort '${newE}' is not listed for model '${matched.slug}' (supported: ${sup.join(', ')}). Saved anyway.`);
  }
}
process.stdout.write(JSON.stringify(warnings));
JS
)"
    fi
  fi

  mkdir -p "$CODEX_HOME_DIR"
  SAVED_PATH=""
  NOW_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  if [[ "$SCOPE" == "global" ]]; then
    SAVED_PATH="$CONFIG_TOML_PATH"
    TMP_CFG="$(mktemp "$CODEX_HOME_DIR/.config.toml.tmp.XXXXXX")"
    trap 'rm -f "$TMP_CFG"' EXIT
    CFG_IN="/dev/null"
    [[ -f "$CONFIG_TOML_PATH" ]] && CFG_IN="$CONFIG_TOML_PATH"
    NEW_M="$MODEL" NEW_E="$REASONING_EFFORT" awk '
      function toml_esc(s) {
        gsub(/\\/, "\\\\", s)
        gsub(/"/, "\\\"", s)
        return s
      }
      BEGIN {
        in_sec=0; done_m=0; done_e=0
        new_m = ENVIRON["NEW_M"]
        new_e = ENVIRON["NEW_E"]
        esc_m = toml_esc(new_m)
        esc_e = toml_esc(new_e)
      }
      NR == 1 { sub(/^\357\273\277/, "") }
      /^[[:space:]]*\[/ {
        if (!in_sec) {
          if (new_m != "" && !done_m) { print "model = \"" esc_m "\""; done_m=1 }
          if (new_e != "" && !done_e) { print "model_reasoning_effort = \"" esc_e "\""; done_e=1 }
          in_sec=1
        }
        print; next
      }
      !in_sec && new_m != "" && /^[[:space:]]*model[[:space:]]*=/ {
        print "model = \"" esc_m "\""; done_m=1; next
      }
      !in_sec && new_e != "" && /^[[:space:]]*model_reasoning_effort[[:space:]]*=/ {
        print "model_reasoning_effort = \"" esc_e "\""; done_e=1; next
      }
      { print }
      END {
        if (!in_sec) {
          if (new_m != "" && !done_m) print "model = \"" esc_m "\""
          if (new_e != "" && !done_e) print "model_reasoning_effort = \"" esc_e "\""
        }
      }
    ' "$CFG_IN" > "$TMP_CFG"
    mv "$TMP_CFG" "$CONFIG_TOML_PATH"
    trap - EXIT
    [[ -n "$MODEL" ]] && GLOBAL_MODEL="$MODEL"
    [[ -n "$REASONING_EFFORT" ]] && GLOBAL_EFFORT="$REASONING_EFFORT"
    # Clear overlapping skill-level override so global default takes effect immediately
    if [[ -f "$SKILL_DEFAULTS_PATH" ]]; then
      REM_M="$SKILL_MODEL"; [[ -n "$MODEL" ]] && REM_M=""
      REM_E="$SKILL_EFFORT"; [[ -n "$REASONING_EFFORT" ]] && REM_E=""
      if [[ -z "$REM_M" && -z "$REM_E" ]]; then
        rm -f "$SKILL_DEFAULTS_PATH"
      else
        cat > "$SKILL_DEFAULTS_PATH" <<EOF
{
  "model": $(if [[ -n "$REM_M" ]]; then printf '%s' "$REM_M" | json_escape; else echo "null"; fi),
  "reasoning_effort": $(if [[ -n "$REM_E" ]]; then printf '%s' "$REM_E" | json_escape; else echo "null"; fi),
  "updated_at": $(printf '%s' "$NOW_UTC" | json_escape)
}
EOF
      fi
    fi
  else
    SAVED_PATH="$SKILL_DEFAULTS_PATH"
    NEXT_M="${MODEL:-$SKILL_MODEL}"
    NEXT_E="${REASONING_EFFORT:-$SKILL_EFFORT}"
    cat > "$SKILL_DEFAULTS_PATH" <<EOF
{
  "model": $(if [[ -n "$NEXT_M" ]]; then printf '%s' "$NEXT_M" | json_escape; else echo "null"; fi),
  "reasoning_effort": $(if [[ -n "$NEXT_E" ]]; then printf '%s' "$NEXT_E" | json_escape; else echo "null"; fi),
  "updated_at": $(printf '%s' "$NOW_UTC" | json_escape)
}
EOF
  fi
  compute_effective_defaults
  cat <<EOF
{
  "ok": true,
  "mode": "set-default",
  "scope": $(printf '%s' "$SCOPE" | json_escape),
  "saved_path": $(printf '%s' "$SAVED_PATH" | json_escape),
  "effective_default": {
    "model": $(if [[ -n "$EFF_DEF_MODEL" ]]; then printf '%s' "$EFF_DEF_MODEL" | json_escape; else echo "null"; fi),
    "model_source": $(printf '%s' "$EFF_DEF_MODEL_SRC" | json_escape),
    "reasoning_effort": $(if [[ -n "$EFF_DEF_EFFORT" ]]; then printf '%s' "$EFF_DEF_EFFORT" | json_escape; else echo "null"; fi),
    "reasoning_effort_source": $(printf '%s' "$EFF_DEF_EFFORT_SRC" | json_escape)
  },
  "warnings": $WARNINGS_JSON
}
EOF
  exit 0
fi

# === MODE: clear-default ===
if [[ "$MODE" == "clear-default" ]]; then
  REMOVED="false"
  if [[ -f "$SKILL_DEFAULTS_PATH" ]]; then
    rm -f "$SKILL_DEFAULTS_PATH"
    REMOVED="true"
  fi
  compute_effective_defaults
  cat <<EOF
{
  "ok": true,
  "mode": "clear-default",
  "removed": $REMOVED,
  "effective_default": {
    "model": $(if [[ -n "$EFF_DEF_MODEL" ]]; then printf '%s' "$EFF_DEF_MODEL" | json_escape; else echo "null"; fi),
    "model_source": $(printf '%s' "$EFF_DEF_MODEL_SRC" | json_escape),
    "reasoning_effort": $(if [[ -n "$EFF_DEF_EFFORT" ]]; then printf '%s' "$EFF_DEF_EFFORT" | json_escape; else echo "null"; fi),
    "reasoning_effort_source": $(printf '%s' "$EFF_DEF_EFFORT_SRC" | json_escape)
  }
}
EOF
  exit 0
fi

find_codex_binary() {
  if [[ -n "${CODEX_BIN:-}" && -x "${CODEX_BIN}" ]]; then
    echo "${CODEX_BIN}|env:CODEX_BIN"
    return 0
  fi
  if command -v codex >/dev/null 2>&1; then
    echo "$(command -v codex)|PATH:codex"
    return 0
  fi
  local candidates=(
    "/Applications/Codex.app/Contents/Resources/codex"
    "/Applications/Codex.app/Contents/Resources/bin/codex"
    "$HOME/Applications/Codex.app/Contents/Resources/codex"
    "$HOME/Applications/Codex.app/Contents/Resources/bin/codex"
    "/opt/homebrew/bin/codex"
    "/usr/local/bin/codex"
    "$HOME/.local/bin/codex"
    "$HOME/.cargo/bin/codex"
    "$HOME/.npm-global/bin/codex"
    "$CODEX_HOME_DIR/plugins/.plugin-appserver/codex"
  )
  for c in "${candidates[@]}"; do
    if [[ -x "$c" ]]; then
      echo "$c|fallback"
      return 0
    fi
  done
  return 1
}

find_svn_binary() {
  if [[ -n "${SVN_BIN:-}" && -x "${SVN_BIN}" ]]; then
    echo "${SVN_BIN}"
    return 0
  fi
  if command -v svn >/dev/null 2>&1; then
    command -v svn
    return 0
  fi
  for c in "/opt/homebrew/bin/svn" "/usr/local/bin/svn" "/usr/bin/svn"; do
    if [[ -x "$c" ]]; then
      echo "$c"
      return 0
    fi
  done
  return 1
}

detect_vcs() {
  local cur="$1"
  if [[ ! -d "$cur" ]]; then
    echo "none|"
    return 0
  fi
  cur="$(cd "$cur" && pwd)"
  while [[ -n "$cur" ]]; do
    if [[ -e "$cur/.git" ]]; then
      echo "git|$cur"
      return 0
    fi
    if [[ -e "$cur/.svn" ]]; then
      echo "svn|$cur"
      return 0
    fi
    local parent
    parent="$(dirname "$cur")"
    [[ "$parent" == "$cur" ]] && break
    cur="$parent"
  done
  echo "none|"
}

CAP_PROBED=0
CAP_HAS_CONFIG=1
CAP_HAS_ASK_FOR_APPROVAL=0
CAP_HAS_APPROVAL_POLICY=0
CAP_HAS_SANDBOX=1
CAP_HAS_REASONING_EFFORT=0
CAP_HAS_COLOR=1
CAP_HAS_SKIP_GIT_CHECK=1
CAP_HAS_EPHEMERAL=1
CAP_HAS_JSON=1
CAP_HAS_OUTPUT_LAST_MSG=1
CAP_HAS_IMAGE=1

probe_help_capabilities() {
  local sub="$1"
  CAP_PROBED=0
  CAP_HAS_CONFIG=1
  CAP_HAS_ASK_FOR_APPROVAL=0
  CAP_HAS_APPROVAL_POLICY=0
  CAP_HAS_SANDBOX=1
  CAP_HAS_REASONING_EFFORT=0
  CAP_HAS_COLOR=0
  CAP_HAS_SKIP_GIT_CHECK=1
  CAP_HAS_EPHEMERAL=1
  CAP_HAS_JSON=1
  CAP_HAS_OUTPUT_LAST_MSG=1
  CAP_HAS_IMAGE=1

  if [[ "$sub" == "exec" ]]; then
    CAP_HAS_COLOR=1
  elif [[ "$sub" == "resume" ]]; then
    CAP_HAS_SANDBOX=0
  elif [[ "$sub" == "review" ]]; then
    CAP_HAS_IMAGE=0
  fi

  local help_txt=""
  local help_rc=0
  local probe_to=5
  if [[ "$TIMEOUT_SEC" -lt 5 && "$TIMEOUT_SEC" -gt 0 ]]; then probe_to="$TIMEOUT_SEC"; fi
  if command -v timeout >/dev/null 2>&1; then
    if [[ "$sub" == "exec" ]]; then
      help_txt="$(timeout -k 2 "$probe_to" "$CODEX_PATH" exec --help 2>&1)" || help_rc=$?
    else
      help_txt="$(timeout -k 2 "$probe_to" "$CODEX_PATH" exec "$sub" --help 2>&1)" || help_rc=$?
    fi
  else
    if [[ "$sub" == "exec" ]]; then
      help_txt="$("$CODEX_PATH" exec --help 2>&1)" || help_rc=$?
    else
      help_txt="$("$CODEX_PATH" exec "$sub" --help 2>&1)" || help_rc=$?
    fi
  fi

  if [[ "$help_rc" -eq 0 ]] && printf '%s' "$help_txt" | grep -Eiq 'Usage:|Options:'; then
    CAP_PROBED=1
    printf '%s' "$help_txt" | grep -Eq '(^|[[:space:]])(-c,[[:space:]]*)?--config([[:space:]]|=|<|$)' && CAP_HAS_CONFIG=1 || CAP_HAS_CONFIG=0
    printf '%s' "$help_txt" | grep -Eq '(^|[[:space:]])(-a,[[:space:]]*)?--ask-for-approval([[:space:]]|=|<|$)' && CAP_HAS_ASK_FOR_APPROVAL=1 || CAP_HAS_ASK_FOR_APPROVAL=0
    printf '%s' "$help_txt" | grep -Eq '(^|[[:space:]])--approval-policy([[:space:]]|=|<|$)' && CAP_HAS_APPROVAL_POLICY=1 || CAP_HAS_APPROVAL_POLICY=0
    printf '%s' "$help_txt" | grep -Eq '(^|[[:space:]])(-s,[[:space:]]*)?--sandbox([[:space:]]|=|<|$)' && CAP_HAS_SANDBOX=1 || CAP_HAS_SANDBOX=0
    printf '%s' "$help_txt" | grep -Eq '(^|[[:space:]])--reasoning-effort([[:space:]]|=|<|$)' && CAP_HAS_REASONING_EFFORT=1 || CAP_HAS_REASONING_EFFORT=0
    printf '%s' "$help_txt" | grep -Eq '(^|[[:space:]])--color([[:space:]]|=|<|$)' && CAP_HAS_COLOR=1 || CAP_HAS_COLOR=0
    printf '%s' "$help_txt" | grep -Eq '(^|[[:space:]])--skip-git-repo-check([[:space:]]|$)' && CAP_HAS_SKIP_GIT_CHECK=1 || CAP_HAS_SKIP_GIT_CHECK=0
    printf '%s' "$help_txt" | grep -Eq '(^|[[:space:]])--ephemeral([[:space:]]|$)' && CAP_HAS_EPHEMERAL=1 || CAP_HAS_EPHEMERAL=0
    printf '%s' "$help_txt" | grep -Eq '(^|[[:space:]])--json([[:space:]]|$)' && CAP_HAS_JSON=1 || CAP_HAS_JSON=0
    printf '%s' "$help_txt" | grep -Eq '(^|[[:space:]])(-o,[[:space:]]*)?--output-last-message([[:space:]]|=|<|$)' && CAP_HAS_OUTPUT_LAST_MSG=1 || CAP_HAS_OUTPUT_LAST_MSG=0
    printf '%s' "$help_txt" | grep -Eq '(^|[[:space:]])(-i,[[:space:]]*)?--image([[:space:]]|=|<|$)' && CAP_HAS_IMAGE=1 || CAP_HAS_IMAGE=0
  fi
}

bool_str() {
  [[ "$1" -eq 1 ]] && echo "true" || echo "false"
}

FOUND_RAW="$(find_codex_binary || true)"
CODEX_PATH="${FOUND_RAW%%|*}"
CODEX_SOURCE="${FOUND_RAW#*|}"
SVN_PATH="$(find_svn_binary || true)"

VCS_RAW="$(detect_vcs "$WORKDIR")"
VCS_TYPE="${VCS_RAW%%|*}"
VCS_ROOT="${VCS_RAW#*|}"

if [[ "$MODE" == "doctor" ]]; then
  HAS_AUTH_FILE="false"
  [[ -f "$CODEX_HOME_DIR/auth.json" ]] && HAS_AUTH_FILE="true"
  HAS_API_KEY="false"
  [[ -n "${OPENAI_API_KEY:-}" ]] && HAS_API_KEY="true"
  LOGIN_STATUS_OK="false"
  LOGIN_STATUS_TEXT=""
  GIT_OK="false"
  command -v git >/dev/null 2>&1 && GIT_OK="true"
  SVN_OK="false"
  [[ -n "$SVN_PATH" ]] && SVN_OK="true"

  OK="false"
  VERSION=""
  ERR=""
  CAPS_JSON="null"
  if [[ -n "$CODEX_PATH" ]]; then
    if VERSION="$("$CODEX_PATH" --version 2>&1 | tr -d '\r')"; then
      if LOGIN_STATUS_TEXT="$("$CODEX_PATH" login status 2>&1 | tr -d '\r')"; then
        LOGIN_STATUS_OK="true"
      elif LOGIN_STATUS_TEXT="$("$CODEX_PATH" auth status 2>&1 | tr -d '\r')"; then
        LOGIN_STATUS_OK="true"
      else
        LOGIN_STATUS_TEXT=""
      fi
      probe_help_capabilities "exec"
      EX_PROBED=$CAP_PROBED; EX_CFG=$CAP_HAS_CONFIG; EX_ASK=$CAP_HAS_ASK_FOR_APPROVAL; EX_AP=$CAP_HAS_APPROVAL_POLICY; EX_SB=$CAP_HAS_SANDBOX; EX_RE=$CAP_HAS_REASONING_EFFORT
      EX_CLR=$CAP_HAS_COLOR; EX_SG=$CAP_HAS_SKIP_GIT_CHECK; EX_EPH=$CAP_HAS_EPHEMERAL; EX_JS=$CAP_HAS_JSON; EX_OLM=$CAP_HAS_OUTPUT_LAST_MSG; EX_IMG=$CAP_HAS_IMAGE
      probe_help_capabilities "resume"
      RS_PROBED=$CAP_PROBED; RS_CFG=$CAP_HAS_CONFIG; RS_ASK=$CAP_HAS_ASK_FOR_APPROVAL; RS_AP=$CAP_HAS_APPROVAL_POLICY; RS_SB=$CAP_HAS_SANDBOX; RS_RE=$CAP_HAS_REASONING_EFFORT
      RS_CLR=$CAP_HAS_COLOR; RS_SG=$CAP_HAS_SKIP_GIT_CHECK; RS_EPH=$CAP_HAS_EPHEMERAL; RS_JS=$CAP_HAS_JSON; RS_OLM=$CAP_HAS_OUTPUT_LAST_MSG; RS_IMG=$CAP_HAS_IMAGE
      CAPS_JSON="{\"exec\":{\"probed\":$(bool_str $EX_PROBED),\"has_config\":$(bool_str $EX_CFG),\"has_ask_for_approval\":$(bool_str $EX_ASK),\"has_approval_policy\":$(bool_str $EX_AP),\"has_sandbox\":$(bool_str $EX_SB),\"has_reasoning_effort\":$(bool_str $EX_RE),\"has_color\":$(bool_str $EX_CLR),\"has_skip_git_check\":$(bool_str $EX_SG),\"has_ephemeral\":$(bool_str $EX_EPH),\"has_json\":$(bool_str $EX_JS),\"has_output_last_msg\":$(bool_str $EX_OLM),\"has_image\":$(bool_str $EX_IMG)},\"resume\":{\"probed\":$(bool_str $RS_PROBED),\"has_config\":$(bool_str $RS_CFG),\"has_ask_for_approval\":$(bool_str $RS_ASK),\"has_approval_policy\":$(bool_str $RS_AP),\"has_sandbox\":$(bool_str $RS_SB),\"has_reasoning_effort\":$(bool_str $RS_RE),\"has_color\":$(bool_str $RS_CLR),\"has_skip_git_check\":$(bool_str $RS_SG),\"has_ephemeral\":$(bool_str $RS_EPH),\"has_json\":$(bool_str $RS_JS),\"has_output_last_msg\":$(bool_str $RS_OLM),\"has_image\":$(bool_str $RS_IMG)}}"
      if [[ "$LOGIN_STATUS_OK" == "true" || "$HAS_AUTH_FILE" == "true" || "$HAS_API_KEY" == "true" ]]; then
        OK="true"
      else
        ERR="Codex binary found, but not authenticated (login status failed and neither ~/.codex/auth.json nor OPENAI_API_KEY was found). Run 'codex login'."
      fi
    else
      ERR="Failed to query codex version: $VERSION"
      VERSION=""
    fi
  else
    ERR="Codex CLI not found. Install Codex CLI (npm install -g @openai/codex) or Codex Desktop App, or set CODEX_BIN."
  fi

  OS_NAME="$(uname -s | tr '[:upper:]' '[:lower:]')"
  cat <<EOF
{
  "ok": $OK,
  "os": $(printf '%s' "$OS_NAME" | json_escape),
  "codex_bin": $(if [[ -n "$CODEX_PATH" ]]; then printf '%s' "$CODEX_PATH" | json_escape; else echo "null"; fi),
  "codex_source": $(if [[ -n "$CODEX_PATH" ]]; then printf '%s' "$CODEX_SOURCE" | json_escape; else echo "null"; fi),
  "codex_version": $(if [[ -n "$VERSION" ]]; then printf '%s' "$VERSION" | json_escape; else echo "null"; fi),
  "login_status_ok": $LOGIN_STATUS_OK,
  "login_status": $(if [[ -n "$LOGIN_STATUS_TEXT" ]]; then printf '%s' "$LOGIN_STATUS_TEXT" | json_escape; else echo "null"; fi),
  "auth_file_found": $HAS_AUTH_FILE,
  "api_key_env_set": $HAS_API_KEY,
  "git_available": $GIT_OK,
  "svn_available": $SVN_OK,
  "svn_bin": $(if [[ -n "$SVN_PATH" ]]; then printf '%s' "$SVN_PATH" | json_escape; else echo "null"; fi),
  "workdir_vcs": $(printf '%s' "$VCS_TYPE" | json_escape),
  "workdir_vcs_root": $(if [[ -n "$VCS_ROOT" ]]; then printf '%s' "$VCS_ROOT" | json_escape; else echo "null"; fi),
  "effective_default": {
    "model": $(if [[ -n "$EFF_DEF_MODEL" ]]; then printf '%s' "$EFF_DEF_MODEL" | json_escape; else echo "null"; fi),
    "model_source": $(printf '%s' "$EFF_DEF_MODEL_SRC" | json_escape),
    "reasoning_effort": $(if [[ -n "$EFF_DEF_EFFORT" ]]; then printf '%s' "$EFF_DEF_EFFORT" | json_escape; else echo "null"; fi),
    "reasoning_effort_source": $(printf '%s' "$EFF_DEF_EFFORT_SRC" | json_escape)
  },
  "capabilities": $CAPS_JSON,
  "error": $(if [[ -n "$ERR" ]]; then printf '%s' "$ERR" | json_escape; else echo "null"; fi)
}
EOF
  [[ "$OK" == "true" ]] && exit 0 || exit 1
fi

if [[ -z "$CODEX_PATH" ]]; then
  fail_json "Codex CLI binary not found. Run doctor mode for details." 127
fi

if [[ ! -d "$WORKDIR" ]]; then
  fail_json "WorkDir does not exist: $WORKDIR" 2
fi
WORKDIR="$(cd "$WORKDIR" && pwd)"
VCS_RAW="$(detect_vcs "$WORKDIR")"
VCS_TYPE="${VCS_RAW%%|*}"
VCS_ROOT="${VCS_RAW#*|}"

# Auto-enable --skip-git-repo-check for SVN and non-Git workspaces
EFFECTIVE_SKIP_GIT=0
if [[ "$SKIP_GIT_REPO_CHECK" -eq 1 || "$VCS_TYPE" != "git" ]]; then
  EFFECTIVE_SKIP_GIT=1
fi

# Resolve effective model & reasoning effort: Explicit CLI arg > Skill default > Codex global config.toml
PASS_MODEL=""
EFF_MODEL="$EFF_DEF_MODEL"
EFF_MODEL_SRC="$EFF_DEF_MODEL_SRC"
if [[ -n "$MODEL" ]]; then
  PASS_MODEL="$MODEL"
  EFF_MODEL="$MODEL"
  EFF_MODEL_SRC="explicit"
elif [[ -n "$SKILL_MODEL" ]]; then
  PASS_MODEL="$SKILL_MODEL"
fi

PASS_EFFORT=""
EFF_EFFORT="$EFF_DEF_EFFORT"
EFF_EFFORT_SRC="$EFF_DEF_EFFORT_SRC"
if [[ -n "$REASONING_EFFORT" ]]; then
  PASS_EFFORT="$REASONING_EFFORT"
  EFF_EFFORT="$REASONING_EFFORT"
  EFF_EFFORT_SRC="explicit"
elif [[ -n "$SKILL_EFFORT" ]]; then
  PASS_EFFORT="$SKILL_EFFORT"
fi

TMP_DIR="$(mktemp -d)"
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT

PROMPT_TMP="$TMP_DIR/prompt.txt"
HAS_PROMPT=0
if [[ -n "$PROMPT_FILE" ]]; then
  if [[ ! -f "$PROMPT_FILE" ]]; then
    fail_json "PromptFile does not exist: $PROMPT_FILE" 2
  fi
  cp "$PROMPT_FILE" "$PROMPT_TMP"
  HAS_PROMPT=1
elif [[ -n "$PROMPT" ]]; then
  printf '%s' "$PROMPT" > "$PROMPT_TMP"
  HAS_PROMPT=1
elif [[ "$MODE" != "review" ]]; then
  fail_json "Mode '$MODE' requires --prompt or --prompt-file." 2
fi

TEMP_OUTPUT=0
if [[ -z "$OUTPUT_FILE" ]]; then
  OUTPUT_FILE="$TMP_DIR/last_message.md"
  TEMP_OUTPUT=1
else
  mkdir -p "$(dirname "$OUTPUT_FILE")"
fi

ARGS=(exec)
EFFECTIVE_MODE="$MODE"
WARNING_MSG=""
add_warning() {
  WARNING_MSG="${WARNING_MSG:+$WARNING_MSG; }$1"
}

if [[ "$MODE" == "review" && "$VCS_TYPE" != "git" ]]; then
  if [[ -n "$BASE_BRANCH" ]]; then
    fail_json "--base-branch is only supported for Git repositories (detected VCS: $VCS_TYPE). For SVN use --uncommitted or --commit-sha <revision>." 2
  fi
  SANDBOX="read-only"
  EFFECTIVE_MODE="review-via-exec"
  probe_help_capabilities "exec"
  ARGS+=(-C "$WORKDIR")
  [[ "$CAP_HAS_SANDBOX" -eq 1 ]] && ARGS+=(--sandbox read-only)
  [[ "$CAP_HAS_COLOR" -eq 1 ]] && ARGS+=(--color never)

  CUSTOM_PROMPT=""
  [[ "$HAS_PROMPT" -eq 1 ]] && CUSTOM_PROMPT="$(cat "$PROMPT_TMP")"

  SVN_BLOCK_TMP="$TMP_DIR/svn_block.txt"
  : > "$SVN_BLOCK_TMP"

  if [[ "$VCS_TYPE" == "svn" ]]; then
    if [[ -n "$SVN_PATH" ]]; then
      if [[ -n "$COMMIT_SHA" ]]; then
        REV="${COMMIT_SHA#r}"
        REV="${REV#R}"
        SVN_LOG_OUT="$TMP_DIR/svn_log.out"
        SVN_LOG_ERR="$TMP_DIR/svn_log.err"
        SVN_DIFF_OUT="$TMP_DIR/svn_diff.out"
        SVN_DIFF_ERR="$TMP_DIR/svn_diff.err"
        LOG_RC=0
        DIFF_RC=0
        (cd "$WORKDIR" && "$SVN_PATH" log -v -c "$REV" > "$SVN_LOG_OUT" 2> "$SVN_LOG_ERR") || LOG_RC=$?
        (cd "$WORKDIR" && "$SVN_PATH" diff -c "$REV" > "$SVN_DIFF_OUT" 2> "$SVN_DIFF_ERR") || DIFF_RC=$?
        if [[ "$LOG_RC" -ne 0 || "$DIFF_RC" -ne 0 ]]; then
          fail_json "Failed to fetch SVN revision r${REV}: log exit=${LOG_RC} ($(cat "$SVN_LOG_ERR")); diff exit=${DIFF_RC} ($(cat "$SVN_DIFF_ERR"))" 1
        fi
        {
          printf '\n## SVN Revision r%s Log\n```text\n' "$REV"
          cat "$SVN_LOG_OUT"
          printf '\n```\n\n## SVN Revision r%s Diff\n```diff\n' "$REV"
          head -c 120000 "$SVN_DIFF_OUT"
          printf '\n```\n'
        } > "$SVN_BLOCK_TMP"
      else
        SVN_ST_OUT="$TMP_DIR/svn_st.out"
        SVN_ST_ERR="$TMP_DIR/svn_st.err"
        SVN_DIFF_OUT="$TMP_DIR/svn_diff.out"
        SVN_DIFF_ERR="$TMP_DIR/svn_diff.err"
        ST_RC=0
        DIFF_RC=0
        (cd "$WORKDIR" && "$SVN_PATH" status > "$SVN_ST_OUT" 2> "$SVN_ST_ERR") || ST_RC=$?
        (cd "$WORKDIR" && "$SVN_PATH" diff > "$SVN_DIFF_OUT" 2> "$SVN_DIFF_ERR") || DIFF_RC=$?
        if [[ "$ST_RC" -ne 0 || "$DIFF_RC" -ne 0 ]]; then
          SVN_ERR_SUMMARY="svn status exit=${ST_RC} ($(cat "$SVN_ST_ERR")); svn diff exit=${DIFF_RC} ($(cat "$SVN_DIFF_ERR"))"
          add_warning "SVN CLI returned an error while collecting uncommitted diff (${SVN_ERR_SUMMARY}); Codex will inspect workspace files directly."
          printf '\nWARNING: Failed to collect SVN status/diff (%s). Do NOT assume there are no changes — inspect workspace files directly in read-only mode.\n' "$SVN_ERR_SUMMARY" > "$SVN_BLOCK_TMP"
        else
          {
            printf '\n## SVN Status\n```text\n'
            cat "$SVN_ST_OUT"
            printf '\n```\n\n## SVN Uncommitted Diff\n```diff\n'
            head -c 120000 "$SVN_DIFF_OUT"
            printf '\n```\n\nAlso inspect any untracked (? status) files listed in SVN Status directly in the workspace.\n'
          } > "$SVN_BLOCK_TMP"
        fi
      fi
    else
      if [[ -n "$COMMIT_SHA" ]]; then
        fail_json "Review option --commit-sha <revision> on an SVN working copy requires the svn CLI." 2
      fi
      add_warning "SVN working copy detected, but svn CLI was not found; Codex will inspect workspace files directly in read-only mode."
      printf '\nNote: This is an SVN working copy, but the svn CLI is not installed on this machine. Inspect the relevant workspace files directly in read-only mode.\n' > "$SVN_BLOCK_TMP"
    fi
  else
    printf '\nNote: This directory is not under Git or SVN. Inspect the workspace files directly in read-only mode.\n' > "$SVN_BLOCK_TMP"
  fi

  {
    printf '# Independent Read-Only Code Review (%s Workspace)\n\n' "$(printf '%s' "$VCS_TYPE" | tr '[:lower:]' '[:upper:]')"
    printf 'Do NOT modify any files. Review critically for correctness, edge cases, regressions, security, and error handling. Group findings by severity (Critical / Major / Minor) with file paths and line numbers; if no blocking issues exist, state NO_BLOCKING_ISSUES.\n'
    if [[ -n "$CUSTOM_PROMPT" ]]; then
      printf '\n## Custom Review Instructions\n%s\n' "$CUSTOM_PROMPT"
    fi
    cat "$SVN_BLOCK_TMP"
  } > "$PROMPT_TMP"
  HAS_PROMPT=1
else
  case "$MODE" in
    exec)
      probe_help_capabilities "exec"
      ARGS+=(-C "$WORKDIR")
      if [[ "$CAP_HAS_SANDBOX" -eq 1 ]]; then
        ARGS+=(--sandbox "$SANDBOX")
      elif [[ "$CAP_HAS_CONFIG" -eq 1 ]]; then
        ARGS+=(-c "sandbox_mode=\"$SANDBOX\"")
      fi
      [[ "$CAP_HAS_COLOR" -eq 1 ]] && ARGS+=(--color never)
      ;;
    resume)
      probe_help_capabilities "resume"
      ARGS+=(resume)
      if [[ "$CAP_HAS_SANDBOX" -eq 1 ]]; then
        ARGS+=(--sandbox "$SANDBOX")
      elif [[ "$CAP_HAS_CONFIG" -eq 1 ]]; then
        ARGS+=(-c "sandbox_mode=\"$SANDBOX\"")
      fi
      if [[ "$LAST_SESSION" -eq 1 ]]; then
        ARGS+=(--last)
      elif [[ -z "$SESSION_ID" ]]; then
        fail_json "Mode resume requires --session-id or --last." 2
      fi
      ;;
    review)
      SANDBOX="read-only"
      probe_help_capabilities "review"
      ARGS+=(review)
      [[ "$UNCOMMITTED" -eq 1 ]] && ARGS+=(--uncommitted)
      [[ -n "$BASE_BRANCH" ]] && ARGS+=(--base "$BASE_BRANCH")
      [[ -n "$COMMIT_SHA" ]] && ARGS+=(--commit "$COMMIT_SHA")
      ;;
    *)
      fail_json "Unsupported mode: $MODE" 2
      ;;
  esac
fi

# Adaptive non-interactive approval & Windows Git-Bash sandbox flags
if [[ "$CAP_HAS_ASK_FOR_APPROVAL" -eq 1 ]]; then
  ARGS+=(--ask-for-approval never)
elif [[ "$CAP_HAS_APPROVAL_POLICY" -eq 1 ]]; then
  ARGS+=(--approval-policy never)
elif [[ "$CAP_HAS_CONFIG" -eq 1 ]]; then
  ARGS+=(-c 'approval_policy="never"')
else
  add_warning "Could not detect --ask-for-approval, --approval-policy, or -c/--config on this Codex CLI; relying on default approval settings."
fi

case "$(uname -s | tr '[:upper:]' '[:lower:]')" in
  mingw*|msys*|cygwin*)
    if [[ "$SANDBOX" != "danger-full-access" && "$CAP_HAS_CONFIG" -eq 1 ]]; then
      ARGS+=(-c 'windows.sandbox="unelevated"')
    fi
    ;;
esac

[[ -n "$PASS_MODEL" ]] && ARGS+=(-m "$PASS_MODEL")
if [[ -n "$PASS_EFFORT" ]]; then
  if [[ "$CAP_HAS_REASONING_EFFORT" -eq 1 ]]; then
    ARGS+=(--reasoning-effort "$PASS_EFFORT")
  elif [[ "$CAP_HAS_CONFIG" -eq 1 ]]; then
    ARGS+=(-c "model_reasoning_effort=\"$PASS_EFFORT\"")
  else
    add_warning "Codex CLI does not advertise --reasoning-effort or -c/--config; ignoring reasoning effort '$PASS_EFFORT'."
  fi
fi

[[ "$EFFECTIVE_SKIP_GIT" -eq 1 && "$CAP_HAS_SKIP_GIT_CHECK" -eq 1 ]] && ARGS+=(--skip-git-repo-check)
[[ "$EPHEMERAL" -eq 1 && "$CAP_HAS_EPHEMERAL" -eq 1 ]] && ARGS+=(--ephemeral)

if [[ "${#IMAGES[@]}" -gt 0 ]]; then
  if [[ "$CAP_HAS_IMAGE" -eq 0 || "$EFFECTIVE_MODE" == "review" ]]; then
    add_warning "Current Codex subcommand does not support --image; ignoring image attachments."
  else
    for img in "${IMAGES[@]}"; do
      ARGS+=(-i "$img")
    done
  fi
fi

[[ "$CAP_HAS_JSON" -eq 1 ]] && ARGS+=(--json)
[[ "$CAP_HAS_OUTPUT_LAST_MSG" -eq 1 ]] && ARGS+=(-o "$OUTPUT_FILE")

if [[ "${#EXTRA_ARGS[@]}" -gt 0 ]]; then
  for ea in "${EXTRA_ARGS[@]}"; do
    ARGS+=("$ea")
  done
fi

if [[ "$MODE" == "resume" && "$LAST_SESSION" -eq 0 ]]; then
  ARGS+=("$SESSION_ID")
fi
if [[ "$HAS_PROMPT" -eq 1 ]]; then
  ARGS+=(-)
fi

STDOUT_TMP="$TMP_DIR/stdout.jsonl"
STDERR_TMP="$TMP_DIR/stderr.log"

START_TS="$(date +%s)"
EXIT_CODE=0
TIMED_OUT="false"

run_cmd() {
  if [[ "$HAS_PROMPT" -eq 1 ]]; then
    (cd "$WORKDIR" && "$CODEX_PATH" "${ARGS[@]}" < "$PROMPT_TMP" > "$STDOUT_TMP" 2> "$STDERR_TMP")
  else
    (cd "$WORKDIR" && "$CODEX_PATH" "${ARGS[@]}" > "$STDOUT_TMP" 2> "$STDERR_TMP")
  fi
}

if command -v timeout >/dev/null 2>&1; then
  if [[ "$HAS_PROMPT" -eq 1 ]]; then
    (cd "$WORKDIR" && timeout -k 5 "$TIMEOUT_SEC" "$CODEX_PATH" "${ARGS[@]}" < "$PROMPT_TMP" > "$STDOUT_TMP" 2> "$STDERR_TMP") || EXIT_CODE=$?
  else
    (cd "$WORKDIR" && timeout -k 5 "$TIMEOUT_SEC" "$CODEX_PATH" "${ARGS[@]}" > "$STDOUT_TMP" 2> "$STDERR_TMP") || EXIT_CODE=$?
  fi
  [[ "$EXIT_CODE" -eq 124 || "$EXIT_CODE" -eq 137 ]] && TIMED_OUT="true"
elif command -v gtimeout >/dev/null 2>&1; then
  if [[ "$HAS_PROMPT" -eq 1 ]]; then
    (cd "$WORKDIR" && gtimeout -k 5 "$TIMEOUT_SEC" "$CODEX_PATH" "${ARGS[@]}" < "$PROMPT_TMP" > "$STDOUT_TMP" 2> "$STDERR_TMP") || EXIT_CODE=$?
  else
    (cd "$WORKDIR" && gtimeout -k 5 "$TIMEOUT_SEC" "$CODEX_PATH" "${ARGS[@]}" > "$STDOUT_TMP" 2> "$STDERR_TMP") || EXIT_CODE=$?
  fi
  [[ "$EXIT_CODE" -eq 124 || "$EXIT_CODE" -eq 137 ]] && TIMED_OUT="true"
else
  run_cmd || EXIT_CODE=$?
fi

END_TS="$(date +%s)"
DURATION_SEC=$((END_TS - START_TS))

if [[ -n "$JSON_LOG_FILE" ]]; then
  mkdir -p "$(dirname "$JSON_LOG_FILE")"
  cp "$STDOUT_TMP" "$JSON_LOG_FILE"
fi

REPORT_OUT_FILE="$OUTPUT_FILE"
[[ "$TEMP_OUTPUT" -eq 1 ]] && REPORT_OUT_FILE=""

if [[ "$HAS_PYTHON3" -eq 1 ]]; then
  PY_RC=0
  python3 - "$MODE" "$EFFECTIVE_MODE" "$EFF_MODEL" "$EFF_MODEL_SRC" "$EFF_EFFORT" "$EFF_EFFORT_SRC" "$VCS_TYPE" "$VCS_ROOT" "$EFFECTIVE_SKIP_GIT" "$EXIT_CODE" "$TIMED_OUT" "$DURATION_SEC" "$CODEX_PATH" "$WORKDIR" "$SANDBOX" "$SESSION_ID" "$OUTPUT_FILE" "$REPORT_OUT_FILE" "$JSON_LOG_FILE" "$STDOUT_TMP" "$STDERR_TMP" "$WARNING_MSG" <<'PY' || PY_RC=$?
import json, os, sys
mode, eff_mode, eff_m, eff_ms, eff_e, eff_es, vcs_type, vcs_root, skip_git, exit_code, timed_out, duration, codex_bin, workdir, sandbox, init_sid, out_path, report_out, json_log, stdout_path, stderr_path, warning_msg = sys.argv[1:]
exit_code = int(exit_code)
timed_out = (timed_out == "true")
duration = int(duration)
skip_git_bool = (skip_git == "1")

thread_id = init_sid or None
commands_executed = 0
usage = None
errors = []
warnings = [warning_msg] if warning_msg else []
turn_failed = False
last_agent_msg = None
saw_json = False
raw_stdout = ""

if os.path.exists(stdout_path):
    with open(stdout_path, "r", encoding="utf-8", errors="replace") as f:
        raw_stdout = f.read()
    for line in raw_stdout.splitlines():
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            ev = json.loads(line)
        except Exception:
            continue
        saw_json = True
        if not thread_id:
            for k in ("thread_id", "session_id", "conversation_id"):
                if ev.get(k):
                    thread_id = str(ev[k])
                    break
            if not thread_id and isinstance(ev.get("thread"), dict) and ev["thread"].get("id"):
                thread_id = str(ev["thread"]["id"])
            elif not thread_id and isinstance(ev.get("session"), dict) and ev["session"].get("id"):
                thread_id = str(ev["session"]["id"])

        t = ev.get("type", "")
        if t == "item.completed" and isinstance(ev.get("item"), dict):
            it = ev["item"]
            it_type = it.get("type", "")
            if it_type in ("command_execution", "shell_call", "tool_call"):
                commands_executed += 1
            elif it_type in ("agent_message", "assistant_message", "message"):
                if it.get("text"):
                    last_agent_msg = str(it["text"])
                elif it.get("content"):
                    last_agent_msg = str(it["content"])
        elif t in ("turn.completed", "session.completed", "run.completed") and ev.get("usage"):
            usage = ev["usage"]
        elif t == "error" and ev.get("message"):
            errors.append(str(ev["message"]))
        elif t in ("turn.failed", "session.failed", "run.failed"):
            turn_failed = True
            if isinstance(ev.get("error"), dict) and ev["error"].get("message"):
                errors.append(str(ev["error"]["message"]))
            elif ev.get("message"):
                errors.append(str(ev["message"]))
            else:
                errors.append(f"Codex {t} event received.")

last_message = None
if out_path and os.path.exists(out_path):
    with open(out_path, "r", encoding="utf-8", errors="replace") as f:
        last_message = f.read().strip()
if not last_message and last_agent_msg:
    last_message = last_agent_msg.strip()
if not last_message and not saw_json and raw_stdout.strip():
    last_message = raw_stdout.strip()

stderr_text = ""
if os.path.exists(stderr_path):
    with open(stderr_path, "r", encoding="utf-8", errors="replace") as f:
        stderr_text = f.read().strip()
if len(stderr_text) > 2000:
    stderr_text = stderr_text[:2000] + "... [truncated]"

is_ok = (exit_code == 0 and not timed_out and not turn_failed)
eff_exit = 1 if (turn_failed and exit_code == 0) else exit_code
summary = {
    "ok": is_ok,
    "mode": mode,
    "effective_mode": eff_mode,
    "effective_model": eff_m or None,
    "effective_model_source": eff_ms,
    "effective_reasoning_effort": eff_e or None,
    "effective_reasoning_source": eff_es,
    "vcs": vcs_type,
    "vcs_root": vcs_root or None,
    "skip_git_check": skip_git_bool,
    "exit_code": eff_exit,
    "timed_out": timed_out,
    "duration_sec": duration,
    "codex_bin": codex_bin,
    "workdir": workdir,
    "sandbox": sandbox,
    "thread_id": thread_id,
    "commands_executed": commands_executed,
    "output_file": report_out or None,
    "json_log_file": json_log or None,
    "last_message": last_message,
    "usage": usage,
    "warnings": warnings,
    "errors": errors,
    "stderr": stderr_text,
}
print(json.dumps(summary, ensure_ascii=False, indent=2))
sys.exit(0 if is_ok else max(1, eff_exit))
PY
  exit "$PY_RC"
else
  TURN_FAILED=0
  if [[ -f "$STDOUT_TMP" ]] && grep -Eq '^[[:space:]]*\{[[:space:]]*"type"[[:space:]]*:[[:space:]]*"(turn|session|run)\.failed"' "$STDOUT_TMP" 2>/dev/null; then
    TURN_FAILED=1
  fi
  LAST_MSG=""
  [[ -f "$OUTPUT_FILE" ]] && LAST_MSG="$(cat "$OUTPUT_FILE")"
  if [[ -z "$LAST_MSG" && -f "$STDOUT_TMP" ]]; then
    if ! grep -q '^{' "$STDOUT_TMP" 2>/dev/null; then
      LAST_MSG="$(cat "$STDOUT_TMP")"
    fi
  fi
  STDERR_TXT="$(head -c 2000 "$STDERR_TMP" || true)"
  DETECTED_TID="$SESSION_ID"
  if [[ -z "$DETECTED_TID" && -f "$STDOUT_TMP" ]]; then
    DETECTED_TID="$(awk '
      /"(thread_id|session_id|conversation_id)"[[:space:]]*:[[:space:]]*"/ {
        if (match($0, /"(thread_id|session_id|conversation_id)"[[:space:]]*:[[:space:]]*"[^"]+"/)) {
          s = substr($0, RSTART, RLENGTH)
          sub(/^[^:]+:[[:space:]]*"/, "", s)
          sub(/"$/, "", s)
          print s
          exit
        }
      }
    ' "$STDOUT_TMP" || true)"
  fi
  OK_FLAG="false"
  EFF_EXIT="$EXIT_CODE"
  if [[ "$EXIT_CODE" -eq 0 && "$TIMED_OUT" == "false" && "$TURN_FAILED" -eq 0 ]]; then
    OK_FLAG="true"
  elif [[ "$TURN_FAILED" -eq 1 && "$EXIT_CODE" -eq 0 ]]; then
    EFF_EXIT=1
  fi
  SKIP_GIT_FLAG="false"
  [[ "$EFFECTIVE_SKIP_GIT" -eq 1 ]] && SKIP_GIT_FLAG="true"
  WARN_JSON="[]"
  [[ -n "$WARNING_MSG" ]] && WARN_JSON="[$(printf '%s' "$WARNING_MSG" | json_escape)]"
  cat <<EOF
{
  "ok": $OK_FLAG,
  "mode": $(printf '%s' "$MODE" | json_escape),
  "effective_mode": $(printf '%s' "$EFFECTIVE_MODE" | json_escape),
  "effective_model": $(if [[ -n "$EFF_MODEL" ]]; then printf '%s' "$EFF_MODEL" | json_escape; else echo "null"; fi),
  "effective_model_source": $(printf '%s' "$EFF_MODEL_SRC" | json_escape),
  "effective_reasoning_effort": $(if [[ -n "$EFF_EFFORT" ]]; then printf '%s' "$EFF_EFFORT" | json_escape; else echo "null"; fi),
  "effective_reasoning_source": $(printf '%s' "$EFF_EFFORT_SRC" | json_escape),
  "vcs": $(printf '%s' "$VCS_TYPE" | json_escape),
  "vcs_root": $(if [[ -n "$VCS_ROOT" ]]; then printf '%s' "$VCS_ROOT" | json_escape; else echo "null"; fi),
  "skip_git_check": $SKIP_GIT_FLAG,
  "exit_code": $EFF_EXIT,
  "timed_out": $TIMED_OUT,
  "duration_sec": $DURATION_SEC,
  "codex_bin": $(printf '%s' "$CODEX_PATH" | json_escape),
  "workdir": $(printf '%s' "$WORKDIR" | json_escape),
  "sandbox": $(printf '%s' "$SANDBOX" | json_escape),
  "thread_id": $(if [[ -n "$DETECTED_TID" ]]; then printf '%s' "$DETECTED_TID" | json_escape; else echo "null"; fi),
  "last_message": $(printf '%s' "$LAST_MSG" | json_escape),
  "warnings": $WARN_JSON,
  "stderr": $(printf '%s' "$STDERR_TXT" | json_escape)
}
EOF
  if [[ "$EXIT_CODE" -ne 0 || "$TIMED_OUT" == "true" || "$TURN_FAILED" -eq 1 ]]; then
    if [[ "$EXIT_CODE" -ne 0 ]]; then exit "$EXIT_CODE"; else exit 1; fi
  fi
  exit 0
fi
