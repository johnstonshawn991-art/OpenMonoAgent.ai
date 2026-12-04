#!/usr/bin/env bash
set -euo pipefail

# ──────────────────────────────────────────────────────────────────────────────
# OpenMono.ai — apply ~/.openmono/settings.json to the active inference backend.
#
# settings.json is the desired state. This script materializes only the shared
# runtime knobs into the files the backend actually reads:
#
#   inference.port           -> INFERENCE_PORT (docker/.env, strata.env), Caddy
#   inference.parallel_slots -> INFERENCE_PARALLEL, Strata config
#   llm.api_key              -> LLAMA_API_KEY, Strata config api_key
#                               (same value as inference.api_key; generated when
#                               missing; never rotated)
#
# Key, port, and slots go through scripts/lib/inference-settings.sh. This
# script does not write those three on its own. It still materializes context,
# vision, the local endpoint, and the Caddy upstream.
#   inference.ctx_size       -> CTX_SIZE (llama/native), Strata --max-context
#   inference.vision_enabled -> OPENMONO_VISION_ENABLED
#   llm.endpoint             -> local endpoint (remote/relay endpoints untouched)
#
# Everything else in docker/.env, strata.env, strata-*.json and run-*.sh is
# install-time state and is deliberately preserved.
#
# Usage:
#   apply_settings.sh --check [--quiet]   # report drift; exit 2 when out of sync
#   apply_settings.sh --apply [--quiet]   # write the derived files
# ──────────────────────────────────────────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

SETTINGS_FILE="${OPENMONO_SETTINGS_FILE:-$HOME/.openmono/settings.json}"
STATE_DIR="${OPENMONO_STATE_DIR:-$HOME/.openmono}"
DOCKER_ENV="${OPENMONO_DOCKER_ENV:-$REPO_DIR/docker/.env}"
STRATA_ENV="$STATE_DIR/strata.env"
export OPENMONO_SETTINGS_FILE="$SETTINGS_FILE"
export OPENMONO_DOCKER_ENV="$DOCKER_ENV"
export OPENMONO_STATE_DIR="$STATE_DIR"
# shellcheck source=lib/inference-settings.sh
source "$SCRIPT_DIR/lib/inference-settings.sh"
DEFAULT_PORT=7474
DEFAULT_PARALLEL=1

MODE="check"
QUIET=0

for arg in "$@"; do
    case "$arg" in
        --apply)   MODE="apply" ;;
        --check)   MODE="check" ;;
        --quiet|-q) QUIET=1 ;;
        --help|-h)
            awk 'NR>4 { if ($0 ~ /^# ─/) exit; sub(/^# ?/, ""); print }' "$0"
            exit 0
            ;;
        *)
            echo "apply_settings.sh: unknown argument: $arg" >&2
            exit 1
            ;;
    esac
done

info() { [[ "$QUIET" == "1" ]] || echo -e "${BLUE:-}[settings]${NC:-} $*"; }
warn() { echo -e "${YELLOW:-}[settings]${NC:-} $*" >&2; }
err()  { echo -e "${RED:-}[settings]${NC:-} $*" >&2; }
BLUE=$'\033[38;2;163;255;102m'
YELLOW=$'\033[1;33m'
RED=$'\033[0;31m'
NC=$'\033[0m'

_need_jq() {
    command -v jq >/dev/null 2>&1 || { err "jq is required."; exit 1; }
}

_env_get() {
    local key="$1" file="$2" val
    [[ -f "$file" ]] || return 0
    val="$(sed -n "s/^${key}=//p" "$file" 2>/dev/null | head -1 || true)"
    # strata.env quotes values; docker/.env does not. Normalize for comparison.
    val="${val%\"}"; val="${val#\"}"
    printf '%s' "$val"
}

_env_set() {
    local key="$1" val="$2" file="$3" tmp
    mkdir -p "$(dirname "$file")"
    touch "$file"
    tmp="$(mktemp "${file}.tmp.XXXXXX")"
    grep -v "^${key}=" "$file" > "$tmp" 2>/dev/null || true
    printf '%s=%s\n' "$key" "$val" >> "$tmp"
    mv "$tmp" "$file"
    chmod 0600 "$file" 2>/dev/null || true
}

_env_unset() {
    local key="$1" file="$2" tmp
    [[ -f "$file" ]] || return 0
    tmp="$(mktemp "${file}.tmp.XXXXXX")"
    grep -v "^${key}=" "$file" > "$tmp" 2>/dev/null || true
    mv "$tmp" "$file"
    chmod 0600 "$file" 2>/dev/null || true
}

_settings_get() {
    [[ -f "$SETTINGS_FILE" ]] || return 0
    jq -r "$1 // empty" "$SETTINGS_FILE" 2>/dev/null || true
}

_settings_update() {
    # $1 = jq filter; rest = jq args
    local filter="$1"; shift
    local tmp
    mkdir -p "$(dirname "$SETTINGS_FILE")"
    [[ -f "$SETTINGS_FILE" ]] || echo '{}' > "$SETTINGS_FILE"
    tmp="$(mktemp "${SETTINGS_FILE}.tmp.XXXXXX")"
    if jq "$@" "$filter" "$SETTINGS_FILE" > "$tmp" 2>/dev/null; then
        mv "$tmp" "$SETTINGS_FILE"
        chmod 0600 "$SETTINGS_FILE" 2>/dev/null || true
    else
        rm -f "$tmp"
        warn "Could not update $SETTINGS_FILE"
        return 1
    fi
}

_is_native() {
    [[ "$(uname -s)" == "Darwin" && "$(uname -m)" == "arm64" ]]
}

_backend() { om_inference_backend; }

# Agent-only boxes mount settings.json too; never invent a local inference
# endpoint or rewrite docker/.env on those.
_is_inference_box() {
    [[ -n "${OPENMONO_FORCE_BACKEND:-}" ]] && return 0
    if _is_native; then
        # A macOS agent-only install has no native model recorded; don't invent
        # a local endpoint or rewrite its docker/.env.
        [[ -n "$(_settings_get '.inference.model_name')" ]] && return 0
        return 1
    fi
    [[ -f "$STRATA_ENV" ]] && return 0
    [[ -n "$(_env_get INFERENCE_BACKEND "$DOCKER_ENV")" ]] && return 0
    [[ -n "$(_env_get MODEL_NAME "$DOCKER_ENV")" ]] && return 0
    [[ -n "$(_env_get INFERENCE_PORT "$DOCKER_ENV")" ]] && return 0
    [[ -n "$(_env_get LLAMA_PORT "$DOCKER_ENV")" ]] && return 0
    [[ -n "$(_env_get STRATA_PORT "$DOCKER_ENV")" ]] && return 0
    [[ -n "$(_settings_get '.inference.port')" ]] && return 0
    [[ -n "$(_settings_get '.inference.parallel_slots')" ]] && return 0
    return 1
}

_desired_port() { om_desired_port; }
_desired_parallel() { om_desired_slots; }
_desired_api_key() { om_canonical_api_key; }

_desired_ctx() {
    local ctx
    ctx="$(_settings_get '.inference.ctx_size')"
    if [[ "$ctx" =~ ^[0-9]+$ ]] && (( ctx > 0 )); then
        printf '%s' "$ctx"
    fi
}

_desired_vision() {
    local v
    v="$(_settings_get '.inference.vision_enabled')"
    case "$v" in
        true|false) printf '%s' "$v" ;;
    esac
}

_desired_endpoint() {
    local port="$1" ep
    ep="$(_settings_get '.llm.endpoint')"
    case "$ep" in
        ""|http://localhost|http://localhost:*|http://localhost/*|\
        http://127.0.0.1|http://127.0.0.1:*|http://127.0.0.1/*|\
        http://host.docker.internal|http://host.docker.internal:*|http://host.docker.internal/*)
            # ConfigLoader strips a trailing /v1; keep the base URL canonical.
            printf 'http://127.0.0.1:%s' "$port"
            ;;
        *)
            printf '%s' "$ep"
            ;;
    esac
}

_caddy_upstream() {
    local port="$1"
    case "$(_backend)" in
        strata|native-metal) printf 'host.docker.internal:%s' "$port" ;;
        *)                   printf 'llama-server:7474' ;;
    esac
}

_find_run_script() {
    local dir="$1"
    ls -t "$dir"/run-*.sh 2>/dev/null | head -1 || true
}

_apply_strata() {
    local port="$1" parallel="$2" key="$3" ctx="$4" run_script cfg_path
    run_script="$(_find_run_script "$HOME/strata")"
    if [[ -z "$run_script" && -f "$STRATA_ENV" ]]; then
        # shellcheck source=/dev/null
        local sdir
        sdir="$(bash -c 'source "$1" 2>/dev/null; printf "%s" "${STRATA_DIR:-}"' _ "$STRATA_ENV")"
        [[ -n "$sdir" ]] && run_script="$(_find_run_script "$sdir")"
    fi
    if [[ -z "$run_script" ]]; then
        warn "No run-*.sh found — Strata config/port will be applied on the next install/start."
        return 0
    fi
    cfg_path="$(sed -n -E 's/.*--config\"?[[:space:]]*\"([^\"]*)\".*/\1/p' "$run_script" 2>/dev/null | head -1)"
    [[ -n "$cfg_path" ]] || cfg_path="$(sed -n -E 's/.*--config[[:space:]]+([^[:space:]]+).*/\1/p' "$run_script" 2>/dev/null | head -1)"
    [[ -n "$cfg_path" && -f "$cfg_path" ]] || cfg_path=""

    # Rewrite the port in the generated run script. Upstream quotes the flag
    # and value ("--port" "8080"), but hand-edited scripts may not.
    local old
    old="$(sed -n -E 's/.*"--port"[[:space:]]*"?([0-9]+)"?.*/\1/p' "$run_script" 2>/dev/null | head -1)"
    [[ -n "$old" ]] || old="$(sed -n -E 's/.*--port[[:space:]]+"?([0-9]+)"?.*/\1/p' "$run_script" 2>/dev/null | head -1)"
    if [[ -n "$old" && "$old" != "$port" ]]; then
        local tmp
        tmp="$(mktemp "${run_script}.tmp.XXXXXX")"
        sed -E \
            -e "s/(\"--port\"[[:space:]]*\")[0-9]+(\")/\1${port}\2/" \
            -e "s/(--port[[:space:]]*\")[0-9]+(\")/\1${port}\2/" \
            -e "s/(--port[[:space:]]+)[0-9]+/\1${port}/" \
            "$run_script" > "$tmp"
        mv "$tmp" "$run_script"
        chmod +x "$run_script" 2>/dev/null || true
        info "run script port: $old -> $port"
    fi

    if [[ -n "$cfg_path" ]] && command -v python3 >/dev/null 2>&1; then
        python3 - "$cfg_path" "$port" "$parallel" "$key" "$ctx" "${STRATA_HOST:-0.0.0.0}" <<'PY'
import json, sys
path, port, parallel, key, ctx, host = sys.argv[1:7]
try:
    with open(path) as f:
        cfg = json.load(f)
except Exception:
    sys.exit(0)
changed = []
if host and cfg.get("host") != host:
    cfg["host"] = host; changed.append("host")
if key and cfg.get("api_key") != key:
    cfg["api_key"] = key; changed.append("api_key")
p = int(port)
if cfg.get("port") != p:
    cfg["port"] = p; changed.append("port")
n = int(parallel)
if cfg.get("parallel") != n:
    cfg["parallel"] = n; changed.append("parallel")
if ctx:
    args = cfg.get("args") or []
    for flag in ("--max-context", "--ctx-size"):
        if flag in args:
            i = args.index(flag)
            if i + 1 < len(args) and args[i + 1] != str(ctx):
                args[i + 1] = str(ctx); changed.append("context")
            break
if changed:
    with open(path, "w") as f:
        json.dump(cfg, f, indent=1)
    print("[settings] strata config updated (" + ", ".join(changed) + "): " + path)
PY
    elif [[ -n "$cfg_path" ]]; then
        warn "python3 not found — Strata config was not updated."
    fi
}

_check() {
    local backend port parallel key ctx vision ep upstream drift=0 vision_env=""
    backend="$(_backend)"
    port="$(_desired_port)"
    parallel="$(_desired_parallel)"
    key="$(_desired_api_key)"
    ctx="$(_desired_ctx)"
    vision="$(_desired_vision)"
    ep="$(_desired_endpoint "$port")"
    upstream="$(_caddy_upstream "$port")"
    case "$vision" in
        true)  vision_env=1 ;;
        false) vision_env=0 ;;
    esac

    info "desired: backend=$backend port=$port slots=$parallel"
    if [[ -n "$ctx" ]]; then info "desired: ctx=$ctx"; fi
    if [[ -n "$vision" ]]; then info "desired: vision=$vision"; fi

    _check_env() {
        local file="$1" key="$2" want="$3" got
        [[ -n "$want" ]] || return 0
        got="$(_env_get "$key" "$file")"
        if [[ "$got" != "$want" ]]; then
            echo "  drift: $key=$got (want $want)  [$file]" >&2
            drift=1
        fi
    }

    # Backend-specific legacy keys are migration-only; apply removes them.
    _check_absent() {
        local file="$1" key="$2" got
        got="$(_env_get "$key" "$file")"
        if [[ -n "$got" ]]; then
            echo "  stale: $key=$got (superseded by the shared INFERENCE_* key)  [$file]" >&2
            drift=1
        fi
    }

    # Key, port, and slots: the adapter is the only comparison. Its text
    # never includes the API key. A non-zero return is drift, not a crash.
    if ! om_drift_inference_knobs; then
        drift=1
    fi
    _check_env "$DOCKER_ENV" LLAMA_UPSTREAM "$upstream"
    _check_env "$DOCKER_ENV" CTX_SIZE "$ctx"
    _check_env "$DOCKER_ENV" OPENMONO_VISION_ENABLED "$vision_env"

    # The local endpoint is part of the applied state for single-box installs.
    local cur_ep
    cur_ep="$(_settings_get '.llm.endpoint')"
    if [[ -n "$cur_ep" && "$cur_ep" != "$ep" ]]; then
        case "$cur_ep" in
            http://localhost|http://localhost:*|http://localhost/*|\
            http://127.0.0.1|http://127.0.0.1:*|http://127.0.0.1/*|\
            http://host.docker.internal|http://host.docker.internal:*|http://host.docker.internal/*)
                echo "  drift: llm.endpoint=$cur_ep (want $ep)" >&2
                drift=1
                ;;
        esac
    fi

    if [[ "$drift" == "1" ]]; then
        return 2
    fi
    info "applied state matches settings."
    return 0
}

_apply() {
    local backend port parallel key ctx vision ep upstream
    backend="$(_backend)"
    port="$(_desired_port)"
    parallel="$(_desired_parallel)"
    key="$(_desired_api_key)"
    ctx="$(_desired_ctx)"
    vision="$(_desired_vision)"
    ep="$(_desired_endpoint "$port")"
    upstream="$(_caddy_upstream "$port")"

    _need_jq
    mkdir -p "$STATE_DIR"
    [[ -f "$SETTINGS_FILE" ]] || echo '{}' > "$SETTINGS_FILE"

    # Key, port, and slots: one adapter. It writes llm.api_key and
    # inference.api_key to the same value and materializes docker/.env.
    OM_API_KEY_GENERATED=0
    om_apply_inference_knobs || { err "could not apply inference key, port, and slots"; return 1; }
    if [[ "${OM_API_KEY_GENERATED:-0}" == "1" ]]; then
        info "generated an inference API key"
    fi
    port="$(om_desired_port)"
    parallel="$(om_desired_slots)"
    key="$(om_canonical_api_key)"
    ep="$(_desired_endpoint "$port")"
    upstream="$(_caddy_upstream "$port")"

    if [[ -n "$ep" ]]; then
        _settings_update '.llm = (.llm // {}) | .llm.endpoint = $e' --arg e "$ep" || true
    fi

    _env_set LLAMA_UPSTREAM "$upstream" "$DOCKER_ENV"
    if [[ -n "$ctx" ]]; then
        _env_set CTX_SIZE "$ctx" "$DOCKER_ENV"
    fi
    case "$vision" in
        true)  _env_set OPENMONO_VISION_ENABLED 1 "$DOCKER_ENV" ;;
        false) _env_set OPENMONO_VISION_ENABLED 0 "$DOCKER_ENV" ;;
    esac
    case "$backend" in
        strata) _env_set INFERENCE_BACKEND strata "$DOCKER_ENV" ;;
        llama)  _env_set INFERENCE_BACKEND llama "$DOCKER_ENV" ;;
    esac

    if [[ "$backend" == "strata" ]]; then
        if [[ -f "$STRATA_ENV" ]]; then
            if [[ -n "$ctx" ]]; then
                _env_set STRATA_CONTEXT "$ctx" "$STRATA_ENV"
            fi
        else
            warn "Strata state file not found: $STRATA_ENV (run scripts/strata.sh install)"
        fi
        _apply_strata "$port" "$parallel" "$key" "$ctx"
    fi

    info "applied: backend=$backend port=$port slots=$parallel upstream=$upstream"
    [[ -n "$ep" ]] && info "local endpoint: $ep"
}

if [[ ! -f "$SETTINGS_FILE" ]]; then
    info "no settings file at $SETTINGS_FILE — nothing to apply."
    exit 0
fi

if ! _is_inference_box; then
    info "no local inference backend on this box — nothing to apply."
    exit 0
fi

case "$MODE" in
    check) _check ;;
    apply) _apply ;;
esac
