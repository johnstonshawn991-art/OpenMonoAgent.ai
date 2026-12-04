#!/usr/bin/env bash
# Inference desired-state adapter.
#
# settings.json is the only desired state for the shared knobs:
#   llm.api_key and inference.api_key   (one value, always written together)
#   inference.port
#   inference.parallel_slots
#
#   om_persist_*                  write desired state only (safe before a backend exists)
#   om_apply_inference_knobs      materialize key, port, and slots into docker/.env
#                                 (and strata.env when that backend is in use)
#   om_drift_inference_knobs      compare desired vs applied; return 2 on drift
#
# Drift text never includes the API key. Callers (openmono, apply_settings.sh,
# tunnel setup, native Metal) must use this adapter. They must not assign
# llm.api_key, inference.api_key, or LLAMA_API_KEY themselves.
#
# Usage:
#   om_choose_parallel_slots 1     # prompt (interactive) / env / default,
#                                   # persist, and set $OM_PARALLEL_SLOTS
#   om_persist_parallel_slots "$n"
#   om_persist_inference_port 7474
#   om_persist_api_key "$key"
#   om_apply_inference_knobs
#   om_drift_inference_knobs

# jq is required to write settings.json. Fall back to echo-only (best effort):
# apply_settings.sh pins the defaults into settings.json on first start anyway.
_om_settings_file() {
    printf '%s' "${OPENMONO_SETTINGS_FILE:-$HOME/.openmono/settings.json}"
}

_om_settings_set() {
    # $1 = jq filter, rest = jq args
    local filter="$1"; shift
    command -v jq &>/dev/null || return 0
    local settings; settings="$(_om_settings_file)"
    mkdir -p "$(dirname "$settings")"
    [[ -f "$settings" ]] || echo '{}' > "$settings"
    if jq "$@" "$filter" "$settings" > "${settings}.tmp" 2>/dev/null; then
        mv "${settings}.tmp" "$settings"
        chmod 0600 "$settings" 2>/dev/null || true
    else
        rm -f "${settings}.tmp"
        return 1
    fi
}

om_persist_parallel_slots() {
    local n="$1"
    [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 )) || return 0
    _om_settings_set '.inference = (.inference // {}) | .inference.parallel_slots = $n' \
        --argjson n "$n"
}

om_persist_inference_port() {
    local p="$1"
    [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 )) || return 0
    _om_settings_set '.inference = (.inference // {}) | .inference.port = $p' \
        --argjson p "$p"
}

# Ask for the number of parallel slots and set $OM_PARALLEL_SLOTS to a valid
# positive integer.
#
# Same shape as role_prompt (sets $OPENMONO_ROLE) and prompt_model_choice (sets
# $INFERENCE_BACKEND): prompt on stdout, hand the answer back through a
# variable. It deliberately does NOT return the value through a command
# substitution, because that makes stdout two things at once — the display
# channel and the return channel. That single choice is what made this prompt
# hard: either the prompt text was captured into the value ("\n2" instead of
# "2"), or the text moved to stderr where `openmono setup` sends it to the log
# file and the user saw a blank hung input.
#
# Non-interactive installs take $OPENMONO_PARALLEL_SLOTS when set, else the
# default. The answer is always persisted to settings.json.
om_choose_parallel_slots() {
    local default="${1:-1}" n="${OPENMONO_PARALLEL_SLOTS:-}"
    OM_PARALLEL_SLOTS=""
    # Sanitize the default up front so the fallback path always has a valid int.
    if ! [[ "$default" =~ ^[0-9]+$ ]] || [ "$default" -lt 1 ]; then default=1; fi
    if [[ -z "$n" ]] && [[ -t 0 ]]; then
        # Drain keystrokes buffered by earlier prompts/long steps so a stray
        # Enter cannot silently answer this prompt.
        flush_stdin 2>/dev/null || true
        echo ""
        echo "  Parallel slots: how many requests may the model serve at once?"
        echo "  More slots cost memory and can cost speed, but how depends on the"
        echo "  backend:"
        echo "    llama.cpp / native - each slot gets its OWN full-context KV"
        echo "                         cache, so KV memory grows with the slot count."
        echo "    Strata             - each slot keeps its own K/V for the WHOLE"
        echo "                         context (the context is not divided between"
        echo "                         slots), but that K/V is taken from the expert"
        echo "                         cache, and Strata serves at most 8 slots."
        echo "  Use 1 for a single interactive agent; raise it only if you run"
        echo "  several sessions/agents at once."
        echo ""
        printf "  Slots [default: %s]: " "$default"
        read -r n || n=""
    fi
    # Coerce to a valid positive integer; empty, junk or EOF falls back to the
    # default, so OM_PARALLEL_SLOTS is never left empty or non-numeric.
    if ! [[ "${n:-}" =~ ^[0-9]+$ ]] || [ "${n:-0}" -lt 1 ]; then
        n="$default"
    fi
    om_persist_parallel_slots "$n"
    OM_PARALLEL_SLOTS="$n"
    return 0
}

# Warn (never clamp) about what the chosen slot count costs on THIS backend.
# Called after om_choose_parallel_slots, where the backend is known.
#   $1 = backend (strata | llama | native-metal)
#   $2 = slots
#   $3 = context tokens, optional — only used to make the llama.cpp note concrete
#
# The two engines behave differently enough that one generic sentence misleads:
#
#   llama.cpp / native: --parallel N allocates N independent KV buffers, each
#   sized for the full --ctx-size. KV memory really is ~N x single-slot.
#
#   Strata: "parallel" is the engine's --batch/--slots. The configured context is
#   NOT divided between slots — every slot owns a full-context K/V session. But
#   that K/V is carved out of the VRAM that would otherwise hold the model's
#   expert cache, so the cost is per-request speed, not a smaller context.
#   Upstream docs/BATCHING.md: 2..8 slots normally (8 per group with a layer
#   split), ~0.56 GiB per slot at a 32K context with 8-bit KV, and the engine
#   "never refuses a count it cannot run" — it logs the real number and serves
#   what fits. So asking for 24 is not an error, it is silently reduced.
om_warn_parallel_slots() {
    local backend="$1" n="${2:-1}" ctx="${3:-}"
    [[ "$n" =~ ^[0-9]+$ ]] || return 0

    if [ "$backend" = "strata" ]; then
        if [ "$n" -gt 8 ]; then
            warn "Strata serves at most 8 batch slots (8 per group with a layer split)."
            warn "  $n will be reduced by the engine at start — it logs 'batch_slots=N'"
            warn "  and GET /v1/status reports the real count under concurrency.serving."
            warn "  Lower it to avoid surprises: openmono config set inference.parallel_slots 8"
        fi
        if [ "$n" -gt 1 ]; then
            info "Strata: the context is NOT split between slots — each slot keeps its own"
            info "  full-context K/V, taken from the expert cache. On a 12/16 GB card that"
            info "  costs roughly 10-25% speed per request; it only pays off for concurrent sessions."
        fi
        return 0
    fi

    # llama.cpp / native-metal
    if [ "$n" -gt 1 ]; then
        if [ -n "$ctx" ] && [[ "$ctx" =~ ^[0-9]+$ ]]; then
            info "llama.cpp: each of the $n slots reserves its own $ctx-token KV cache."
            info "  KV memory is ~${n}x the single-slot cost — lower inference.ctx_size if it will not fit."
        else
            info "llama.cpp: each slot reserves its own full-context KV cache, so KV memory"
            info "  grows with the slot count — watch VRAM/RAM headroom."
        fi
    fi
    return 0
}

# ── Paths (overridable so drift tests never touch a real home or Docker) ────

_om_docker_env() {
    if [[ -n "${OPENMONO_DOCKER_ENV:-}" ]]; then
        printf '%s' "$OPENMONO_DOCKER_ENV"
    elif [[ -n "${DOCKER_ENV:-}" ]]; then
        printf '%s' "$DOCKER_ENV"
    elif [[ -n "${REPO_DIR:-}" ]]; then
        printf '%s' "$REPO_DIR/docker/.env"
    fi
}

_om_state_dir() {
    printf '%s' "${OPENMONO_STATE_DIR:-${STATE_DIR:-$HOME/.openmono}}"
}

_om_strata_env() {
    printf '%s' "$(_om_state_dir)/strata.env"
}

_om_env_get() {
    local key="$1" file="$2" val
    [[ -n "$file" && -f "$file" ]] || return 0
    val="$(sed -n "s/^${key}=//p" "$file" 2>/dev/null | head -1 || true)"
    val="${val%\"}"; val="${val#\"}"
    val="${val%"${val##*[![:space:]]}"}"
    printf '%s' "$val"
}

_om_env_set() {
    local key="$1" val="$2" file="$3" tmp
    [[ -n "$file" ]] || return 1
    mkdir -p "$(dirname "$file")"
    touch "$file"
    tmp="$(mktemp "${file}.tmp.XXXXXX")"
    grep -v "^${key}=" "$file" > "$tmp" 2>/dev/null || true
    printf '%s=%s\n' "$key" "$val" >> "$tmp"
    mv "$tmp" "$file"
    chmod 0600 "$file" 2>/dev/null || true
}

_om_env_unset() {
    local key="$1" file="$2" tmp
    [[ -n "$file" && -f "$file" ]] || return 0
    tmp="$(mktemp "${file}.tmp.XXXXXX")"
    grep -v "^${key}=" "$file" > "$tmp" 2>/dev/null || true
    mv "$tmp" "$file"
    chmod 0600 "$file" 2>/dev/null || true
}

_om_settings_raw() {
    local expr="$1"
    local settings; settings="$(_om_settings_file)"
    [[ -f "$settings" ]] || return 0
    command -v jq >/dev/null 2>&1 || return 0
    jq -r "$expr // empty" "$settings" 2>/dev/null || true
}

# llm.api_key is the canonical desired key (the agent dials it). inference.api_key
# is the same value. A legacy file that only has one of them is promoted; a file
# that has both and they differ keeps llm.api_key and drift reports the split
# until apply rewrites inference.api_key.
om_canonical_api_key() {
    local llm inf envf
    llm="$(_om_settings_raw '.llm.api_key')"
    if [[ -n "$llm" ]]; then
        printf '%s' "$llm"
        return 0
    fi
    inf="$(_om_settings_raw '.inference.api_key')"
    if [[ -n "$inf" ]]; then
        printf '%s' "$inf"
        return 0
    fi
    envf="$(_om_docker_env)"
    _om_env_get LLAMA_API_KEY "$envf"
}

om_applied_api_key() {
    _om_env_get LLAMA_API_KEY "$(_om_docker_env)"
}

om_generate_api_key() {
    local key=""
    if command -v openssl >/dev/null 2>&1; then
        key="$(openssl rand -hex 24 2>/dev/null || true)"
    fi
    if [[ -z "$key" ]]; then
        key="$(od -An -tx1 -N 24 /dev/urandom 2>/dev/null | tr -d ' \n' || true)"
    fi
    printf '%s' "$key"
}

# Write the same secret to llm.api_key and inference.api_key. Does not touch
# docker/.env (that is apply). Prints nothing.
om_persist_api_key() {
    local key="$1"
    [[ -n "$key" ]] || return 1
    [[ "$key" != *$'\n'* && "$key" != *$'\r'* ]] || return 1
    command -v jq >/dev/null 2>&1 || return 1
    _om_settings_set \
        '.llm = (.llm // {}) | .llm.api_key = $k | .inference = (.inference // {}) | .inference.api_key = $k' \
        --arg k "$key"
}

om_materialize_api_key() {
    local key="${1:-}"
    [[ -n "$key" ]] || key="$(om_canonical_api_key)"
    [[ -n "$key" ]] || return 0
    local envf; envf="$(_om_docker_env)"
    [[ -n "$envf" ]] || return 1
    _om_env_set LLAMA_API_KEY "$key" "$envf"
}

om_inference_backend() {
    if [[ -n "${OPENMONO_FORCE_BACKEND:-}" ]]; then
        printf '%s' "$OPENMONO_FORCE_BACKEND"
        return 0
    fi
    if [[ "$(uname -s)" == "Darwin" && "$(uname -m)" == "arm64" ]]; then
        printf 'native-metal'
        return 0
    fi
    local b envf
    envf="$(_om_docker_env)"
    b="$(_om_env_get INFERENCE_BACKEND "$envf")"
    case "$b" in
        strata|llama) printf '%s' "$b"; return 0 ;;
    esac
    if [[ -f "$(_om_strata_env)" ]]; then
        printf 'strata'
    else
        printf 'llama'
    fi
}

om_applied_port() {
    local p="" envf strata
    envf="$(_om_docker_env)"
    strata="$(_om_strata_env)"
    p="$(_om_env_get INFERENCE_PORT "$envf")"
    if [[ -z "$p" ]]; then
        case "$(om_inference_backend)" in
            strata)
                p="$(_om_env_get INFERENCE_PORT "$strata")"
                [[ -n "$p" ]] || p="$(_om_env_get STRATA_PORT "$strata")"
                [[ -n "$p" ]] || p="$(_om_env_get STRATA_PORT "$envf")"
                ;;
            native-metal)
                p="$(_om_settings_raw '.inference.port')"
                [[ -n "$p" ]] || p="$(_om_env_get LLAMA_PORT "$envf")"
                ;;
            *)
                p="$(_om_env_get LLAMA_PORT "$envf")"
                ;;
        esac
    fi
    printf '%s' "${p:-7474}"
}

om_applied_slots() {
    local p="" envf strata
    envf="$(_om_docker_env)"
    strata="$(_om_strata_env)"
    case "$(om_inference_backend)" in
        strata)
            p="$(_om_env_get INFERENCE_PARALLEL "$envf")"
            [[ -n "$p" ]] || p="$(_om_env_get INFERENCE_PARALLEL "$strata")"
            [[ -n "$p" ]] || p="$(_om_env_get STRATA_PARALLEL "$strata")"
            [[ -n "$p" ]] || p="$(_om_env_get STRATA_PARALLEL "$envf")"
            ;;
        native-metal)
            p="$(_om_settings_raw '.inference.parallel_slots')"
            ;;
        *)
            p="$(_om_env_get INFERENCE_PARALLEL "$envf")"
            [[ -n "$p" ]] || p="$(_om_env_get LLAMA_PARALLEL "$envf")"
            ;;
    esac
    printf '%s' "${p:-1}"
}

om_desired_port() {
    local p
    p="$(_om_settings_raw '.inference.port')"
    if [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 )); then
        printf '%s' "$p"
        return 0
    fi
    p="$(om_applied_port)"
    if [[ "$p" == "8080" ]]; then
        p="7474"
    fi
    printf '%s' "${p:-7474}"
}

om_desired_slots() {
    local n
    n="$(_om_settings_raw '.inference.parallel_slots')"
    if [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 )); then
        printf '%s' "$n"
        return 0
    fi
    n="$(om_applied_slots)"
    printf '%s' "${n:-1}"
}

# Port/slots currently written for the process. INFERENCE_* wins when present;
# otherwise the legacy applied value (including the 7474 / 1 default).
om_env_port() {
    local p envf
    envf="$(_om_docker_env)"
    p="$(_om_env_get INFERENCE_PORT "$envf")"
    if [[ -n "$p" ]]; then
        printf '%s' "$p"
        return 0
    fi
    om_applied_port
}

om_env_slots() {
    local n envf
    envf="$(_om_docker_env)"
    n="$(_om_env_get INFERENCE_PARALLEL "$envf")"
    if [[ -n "$n" ]]; then
        printf '%s' "$n"
        return 0
    fi
    om_applied_slots
}

# Materialize key, port, and slots. Sets OM_API_KEY_GENERATED=1 when a key
# had to be created. Never prints the key.
om_apply_inference_knobs() {
    local key port slots envf strata backend
    command -v jq >/dev/null 2>&1 || return 1
    envf="$(_om_docker_env)"
    [[ -n "$envf" ]] || return 1
    OM_API_KEY_GENERATED=0
    key="$(om_canonical_api_key)"
    if [[ -z "$key" ]]; then
        key="$(om_generate_api_key)"
        [[ -n "$key" ]] || return 1
        OM_API_KEY_GENERATED=1
    fi
    om_persist_api_key "$key" || return 1
    port="$(om_desired_port)"
    slots="$(om_desired_slots)"
    om_persist_inference_port "$port"
    om_persist_parallel_slots "$slots"
    _om_env_set INFERENCE_PORT "$port" "$envf"
    _om_env_unset LLAMA_PORT "$envf"
    _om_env_unset STRATA_PORT "$envf"
    _om_env_set INFERENCE_PARALLEL "$slots" "$envf"
    _om_env_unset LLAMA_PARALLEL "$envf"
    _om_env_unset STRATA_PARALLEL "$envf"
    _om_env_set LLAMA_API_KEY "$key" "$envf"
    backend="$(om_inference_backend)"
    if [[ "$backend" == "strata" ]]; then
        strata="$(_om_strata_env)"
        if [[ -f "$strata" ]]; then
            _om_env_set INFERENCE_PORT "$port" "$strata"
            _om_env_unset STRATA_PORT "$strata"
            _om_env_set INFERENCE_PARALLEL "$slots" "$strata"
            _om_env_unset STRATA_PARALLEL "$strata"
        fi
    fi
    return 0
}

# Print drift lines to stderr. Return 0 when key, port, and slots match;
# return 2 when they do not. The API key value is never printed.
om_drift_inference_knobs() {
    local llm inf applied key port slots want_port want_slots envf strata backend drift=0 got
    llm="$(_om_settings_raw '.llm.api_key')"
    inf="$(_om_settings_raw '.inference.api_key')"
    if [[ -n "$llm" && -n "$inf" && "$llm" != "$inf" ]]; then
        echo "  drift: llm.api_key and inference.api_key differ" >&2
        drift=1
    fi
    key="$(om_canonical_api_key)"
    applied="$(om_applied_api_key)"
    if [[ -z "$key" ]]; then
        echo "  drift: inference API key is empty" >&2
        drift=1
    elif [[ "$applied" != "$key" ]]; then
        echo "  drift: applied API key differs from settings" >&2
        drift=1
    fi
    want_port="$(om_desired_port)"
    want_slots="$(om_desired_slots)"
    port="$(om_env_port)"
    slots="$(om_env_slots)"
    if [[ "$port" != "$want_port" ]]; then
        echo "  drift: port applied=$port want=$want_port" >&2
        drift=1
    fi
    if [[ "$slots" != "$want_slots" ]]; then
        echo "  drift: slots applied=$slots want=$want_slots" >&2
        drift=1
    fi
    envf="$(_om_docker_env)"
    for got in LLAMA_PORT STRATA_PORT LLAMA_PARALLEL STRATA_PARALLEL; do
        if [[ -n "$(_om_env_get "$got" "$envf")" ]]; then
            echo "  stale: $got is set (superseded by the shared INFERENCE_* key) [$envf]" >&2
            drift=1
        fi
    done
    backend="$(om_inference_backend)"
    if [[ "$backend" == "strata" ]]; then
        strata="$(_om_strata_env)"
        if [[ -f "$strata" ]]; then
            got="$(_om_env_get INFERENCE_PORT "$strata")"
            if [[ "$got" != "$want_port" ]]; then
                echo "  drift: strata INFERENCE_PORT=$got want=$want_port" >&2
                drift=1
            fi
            if [[ -n "$(_om_env_get STRATA_PORT "$strata")" ]]; then
                echo "  stale: STRATA_PORT is set [$strata]" >&2
                drift=1
            fi
            got="$(_om_env_get INFERENCE_PARALLEL "$strata")"
            if [[ "$got" != "$want_slots" ]]; then
                echo "  drift: strata slots applied=$got want=$want_slots" >&2
                drift=1
            fi
        fi
    fi
    [[ "$drift" == "0" ]] && return 0
    return 2
}
