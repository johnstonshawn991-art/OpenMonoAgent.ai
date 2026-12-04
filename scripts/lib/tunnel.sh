#!/usr/bin/env bash
# One tunnel module for the inference box.
#
#   om_tunnel_setup [args]          install or reuse a tunnel
#   om_tunnel_lifecycle start|stop|restart
#   om_tunnel_status
#   om_tunnel_rotate                one key rotation (settings adapter + restart)
#   om_tunnel_resolve               one public endpoint
#
# Adapters, selected by OM_TUNNEL_ADAPTER or by the machine:
#   frp        Linux systemd frpc, or the hosted relay cache
#   native     macOS Metal: Homebrew frpc (same resolve path as frp)
#   tailscale  MagicDNS / 100.x cache, no frp relay
#
# Tests inject state instead of calling brew, systemctl, or the tailscale CLI:
#   OM_TUNNEL_SERVICE_LOG            append "adapter verb" and skip the real service
#   OM_TUNNEL_TAILSCALE_STATUS_FILE  status --json fixture
#   OM_TUNNEL_TAILSCALE_CACHE        cache path (default ~/.openmono/tailscale-tunnel.json)
#   OM_TUNNEL_RELAY_CACHE            relay.json path
#   OM_TUNNEL_FRPC_CONFIG            frpc.toml path
#   OM_TUNNEL_SKIP_RESTART=1         rotate the key without restarting llama
#   OM_TUNNEL_QUIET=1                do not print the key (operator handoff is suppressed)

if ! declare -F info >/dev/null 2>&1; then
    info() { echo "[INFO] $*"; }
fi
if ! declare -F ok >/dev/null 2>&1; then
    ok() { echo "[OK] $*"; }
fi
if ! declare -F warn >/dev/null 2>&1; then
    warn() { echo "[WARN] $*" >&2; }
fi
if ! declare -F err >/dev/null 2>&1; then
    err() { echo "[ERROR] $*" >&2; }
fi

_om_tunnel_lib_dir() {
    cd "$(dirname "${BASH_SOURCE[0]}")" && pwd
}

if ! declare -F om_persist_api_key >/dev/null 2>&1; then
    # shellcheck source=inference-settings.sh
    source "$(_om_tunnel_lib_dir)/inference-settings.sh"
fi

_om_tunnel_root() {
    if [[ -n "${REPO_DIR:-}" ]]; then
        printf '%s' "$REPO_DIR"
        return 0
    fi
    cd "$(_om_tunnel_lib_dir)/../.." && pwd
}

om_tunnel_adapter() {
    if [[ -n "${OM_TUNNEL_ADAPTER:-}" ]]; then
        printf '%s' "$OM_TUNNEL_ADAPTER"
        return 0
    fi
    local cache
    cache="${OM_TUNNEL_TAILSCALE_CACHE:-$HOME/.openmono/tailscale-tunnel.json}"
    if [[ -f "$cache" ]] && command -v jq >/dev/null 2>&1 \
        && jq -e '.mode == "tailscale"' "$cache" >/dev/null 2>&1; then
        printf 'tailscale'
        return 0
    fi
    if [[ "${NATIVE_INFERENCE:-false}" == "true" ]]; then
        printf 'native'
        return 0
    fi
    printf 'frp'
}

_om_tunnel_relay_cache() {
    printf '%s' "${OM_TUNNEL_RELAY_CACHE:-$HOME/.openmono/relay.json}"
}

_om_tunnel_frpc_config() {
    if [[ -n "${OM_TUNNEL_FRPC_CONFIG:-}" ]]; then
        printf '%s' "$OM_TUNNEL_FRPC_CONFIG"
        return 0
    fi
    local brew_cfg="$HOME/.config/frp/frpc.toml"
    if [[ -f "$brew_cfg" ]]; then
        printf '%s' "$brew_cfg"
        return 0
    fi
    if [[ -f /etc/frp/frpc.toml ]]; then
        printf '%s' /etc/frp/frpc.toml
        return 0
    fi
    printf '%s' "$brew_cfg"
}

# Agent-facing host. The hosted relay is always relay.openmonoagent.ai.
# A frpsAddress outside that domain is a self-hosted relay and is used as-is.
om_tunnel_public_host() {
    local addr="$1"
    case "$addr" in
        ""|*openmonoagent.ai) printf '%s' "relay.openmonoagent.ai" ;;
        *) printf '%s' "$addr" ;;
    esac
}

om_tunnel_resolve_frp() {
    local cache addr port host cfg
    cache="$(_om_tunnel_relay_cache)"
    if [[ -f "$cache" ]] && command -v jq >/dev/null 2>&1; then
        addr="$(jq -r '.frpsAddress // empty' "$cache" 2>/dev/null || true)"
        port="$(jq -r '.remotePort // empty' "$cache" 2>/dev/null || true)"
        if [[ "$port" =~ ^[0-9]+$ ]]; then
            host="$(om_tunnel_public_host "$addr")"
            printf 'http://%s:%s' "$host" "$port"
            return 0
        fi
    fi
    cfg="$(_om_tunnel_frpc_config)"
    if [[ -f "$cfg" ]]; then
        addr="$(awk -F'"' '/^serverAddr/{print $2; exit}' "$cfg" 2>/dev/null || true)"
        port="$(awk -F'= *' '/^remotePort/{print $2; exit}' "$cfg" 2>/dev/null | tr -d ' \"' || true)"
        if [[ -n "$addr" && "$port" =~ ^[0-9]+$ ]]; then
            host="$(om_tunnel_public_host "$addr")"
            printf 'http://%s:%s' "$host" "$port"
            return 0
        fi
    fi
    return 1
}

om_tunnel_resolve_tailscale() {
    local cache endpoint
    cache="${OM_TUNNEL_TAILSCALE_CACHE:-$HOME/.openmono/tailscale-tunnel.json}"
    [[ -f "$cache" ]] || return 1
    command -v jq >/dev/null 2>&1 || return 1
    endpoint="$(jq -r '.endpoint // empty' "$cache" 2>/dev/null || true)"
    [[ -n "$endpoint" ]] || return 1
    printf '%s' "$endpoint"
}

# One resolve path. Native Metal uses the frp relay when that is how the box
# is published, and the tailscale cache when that adapter is selected.
om_tunnel_resolve() {
    case "$(om_tunnel_adapter)" in
        tailscale) om_tunnel_resolve_tailscale ;;
        *) om_tunnel_resolve_frp ;;
    esac
}

_om_tunnel_tailscale_status_json() {
    if [[ -n "${OM_TUNNEL_TAILSCALE_STATUS_FILE:-}" ]]; then
        [[ -f "$OM_TUNNEL_TAILSCALE_STATUS_FILE" ]] || return 1
        cat "$OM_TUNNEL_TAILSCALE_STATUS_FILE"
        return 0
    fi
    local bin=""
    if command -v tailscale >/dev/null 2>&1; then
        bin="tailscale"
    elif [[ -x /Applications/Tailscale.app/Contents/MacOS/Tailscale ]]; then
        bin="/Applications/Tailscale.app/Contents/MacOS/Tailscale"
    fi
    [[ -n "$bin" ]] || return 1
    "$bin" status --json
}

# Record a tailscale endpoint from `tailscale status --json` (or a fixture)
# and persist the inference key through the settings adapter.
om_tunnel_setup_tailscale() {
    local json dns ip host port endpoint key cache
    json="$(_om_tunnel_tailscale_status_json)" || {
        err "Tailscale status is not available."
        err "Install Tailscale, join the tailnet, then re-run: openmono tunnel setup --tailscale"
        return 1
    }
    command -v jq >/dev/null 2>&1 || { err "jq is required"; return 1; }
    dns="$(jq -r '.Self.DNSName // empty' <<<"$json" | sed 's/\.$//')"
    ip="$(jq -r '.Self.TailscaleIPs[]? // empty' <<<"$json" | grep -E '^[0-9]+\.' | head -1 || true)"
    if [[ -z "$dns" && -z "$ip" ]]; then
        err "Tailscale status has no MagicDNS name or IPv4"
        return 1
    fi
    if [[ -n "$dns" ]]; then host="$dns"; else host="$ip"; fi
    if declare -F om_desired_port >/dev/null 2>&1; then
        port="$(om_desired_port)"
    else
        port="7474"
    fi
    [[ "$port" =~ ^[0-9]+$ ]] || port="7474"
    endpoint="http://${host}:${port}"
    key="$(om_canonical_api_key)"
    if [[ -z "$key" ]]; then
        key="$(om_generate_api_key)"
        [[ -n "$key" ]] || { err "could not generate an inference API key"; return 1; }
    fi
    om_persist_api_key "$key" || return 1
    om_materialize_api_key "$key" || return 1
    cache="${OM_TUNNEL_TAILSCALE_CACHE:-$HOME/.openmono/tailscale-tunnel.json}"
    mkdir -p "$(dirname "$cache")"
    jq -n \
        --arg hostname "$dns" \
        --arg ip "$ip" \
        --arg endpoint "$endpoint" \
        --arg port "$port" \
        --arg updated "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '{mode:"tailscale", hostname:$hostname, ip:$ip, endpoint:$endpoint, port:($port|tonumber), updatedAt:$updated}' \
        > "$cache"
    chmod 0600 "$cache" 2>/dev/null || true
    ok "Tailscale endpoint recorded"
    if [[ "${OM_TUNNEL_QUIET:-0}" != "1" ]]; then
        _om_tunnel_print_agent_instructions "$key"
    fi
    return 0
}

om_tunnel_setup() {
    local arg adapter="frp"
    for arg in "$@"; do
        case "$arg" in
            --tailscale) adapter="tailscale" ;;
        esac
    done
    if [[ "${OM_TUNNEL_ADAPTER:-}" == "tailscale" ]]; then
        adapter="tailscale"
    fi
    if [[ "$adapter" == "tailscale" ]]; then
        om_tunnel_setup_tailscale
        return $?
    fi
    local setup
    setup="$(_om_tunnel_root)/scripts/setup-tunnel-inference.sh"
    [[ -f "$setup" ]] || { err "missing $setup"; return 1; }
    bash "$setup" "$@"
}

_om_tunnel_lifecycle_frp() {
    local verb="$1"
    case "$verb" in
        start|stop|restart) ;;
        *) err "unknown lifecycle verb: $verb"; return 1 ;;
    esac
    if [[ "${NATIVE_INFERENCE:-false}" == "true" || "$(om_tunnel_adapter)" == "native" ]]; then
        if ! declare -F macos_tunnel_cmd_start >/dev/null 2>&1; then
            err "native tunnel helpers are not loaded"
            return 1
        fi
        "macos_tunnel_cmd_${verb}"
        return $?
    fi
    if ! command -v systemctl >/dev/null 2>&1; then
        err "systemctl not available. On macOS this command uses Homebrew frpc."
        return 1
    fi
    info "${verb} frpc tunnel..."
    sudo systemctl "$verb" frpc || return 1
    if [[ "$verb" == "stop" ]]; then
        ok "Stopped"
        return 0
    fi
    sleep 1
    if systemctl is-active --quiet frpc; then
        ok "frpc is active"
        return 0
    fi
    err "frpc failed to ${verb}. Check: openmono tunnel logs"
    return 1
}

om_tunnel_lifecycle() {
    local verb="$1"
    case "$verb" in
        start|stop|restart) ;;
        *) err "Usage: openmono tunnel start|stop|restart"; return 1 ;;
    esac
    if [[ -n "${OM_TUNNEL_SERVICE_LOG:-}" ]]; then
        printf '%s %s\n' "$(om_tunnel_adapter)" "$verb" >> "$OM_TUNNEL_SERVICE_LOG"
        return 0
    fi
    case "$(om_tunnel_adapter)" in
        tailscale)
            info "Tailscale runs as its own daemon (tailscaled), not as frpc."
            info "Join or leave the tailnet from the Tailscale app. Check: openmono tunnel status"
            return 0
            ;;
        *)
            _om_tunnel_lifecycle_frp "$verb"
            ;;
    esac
}

om_tunnel_status() {
    local adapter endpoint
    adapter="$(om_tunnel_adapter)"
    echo "adapter: $adapter"
    if endpoint="$(om_tunnel_resolve)"; then
        echo "endpoint: $endpoint"
    else
        echo "endpoint: (not configured)"
    fi
    case "$adapter" in
        tailscale)
            info "Tailscale is its own daemon. This status is the recorded endpoint."
            ;;
        native)
            if [[ -z "${OM_TUNNEL_SERVICE_LOG:-}" ]] && declare -F macos_tunnel_cmd_status >/dev/null 2>&1; then
                macos_tunnel_cmd_status
            fi
            ;;
        *)
            if [[ -z "${OM_TUNNEL_SERVICE_LOG:-}" ]] && command -v systemctl >/dev/null 2>&1 \
                && systemctl list-unit-files 2>/dev/null | grep -q '^frpc\.service'; then
                if systemctl is-active --quiet frpc; then
                    ok "frpc.service is active"
                else
                    warn "frpc.service is inactive"
                fi
            fi
            ;;
    esac
}

om_tunnel_logs() {
    if [[ -n "${OM_TUNNEL_SERVICE_LOG:-}" ]]; then
        echo "logs suppressed under OM_TUNNEL_SERVICE_LOG"
        return 0
    fi
    case "$(om_tunnel_adapter)" in
        tailscale)
            info "Tailscale logs are not frpc logs. On macOS: log stream --predicate 'process == \"Tailscale\"'"
            ;;
        native)
            if declare -F macos_tunnel_cmd_logs >/dev/null 2>&1; then
                macos_tunnel_cmd_logs
            fi
            ;;
        *)
            if command -v systemctl >/dev/null 2>&1; then
                sudo journalctl -u frpc -f
            else
                err "systemctl not available"
                return 1
            fi
            ;;
    esac
}

_om_tunnel_print_agent_instructions() {
    local key="$1" endpoint=""
    endpoint="$(om_tunnel_resolve || true)"
    echo ""
    echo "API key rotated. On the other Mac (agent box), run:"
    echo ""
    if [[ -n "$endpoint" ]]; then
        printf '  openmono config set llm.endpoint  %s\n' "$endpoint"
    fi
    printf '  openmono config set llm.api_key   %s\n' "$key"
    echo ""
    echo "This machine's settings.json was updated. Do not commit the key."
    echo ""
}

om_tunnel_restart_inference() {
    [[ "${OM_TUNNEL_SKIP_RESTART:-0}" == "1" ]] && return 0
    if [[ "${NATIVE_INFERENCE:-false}" == "true" ]] && declare -F native_cmd_restart >/dev/null 2>&1; then
        native_cmd_restart || warn "Restart inference manually: openmono restart"
        return 0
    fi
    local root backend
    root="$(_om_tunnel_root)"
    if declare -F _inference_backend >/dev/null 2>&1; then
        backend="$(_inference_backend)"
    else
        backend="$(om_inference_backend 2>/dev/null || echo llama)"
    fi
    if [[ "$backend" == "strata" && -f "$HOME/.openmono/strata.env" && -f "$root/scripts/strata.sh" ]]; then
        info "Restarting Strata with the rotated API key..."
        bash "$root/scripts/strata.sh" stop || true
        bash "$root/scripts/strata.sh" start || warn "Strata restart failed. Run: openmono restart"
        return 0
    fi
    if command -v docker >/dev/null 2>&1 && [[ -d "$root/docker" ]]; then
        if (cd "$root/docker" && docker compose ps --services 2>/dev/null | grep -q '^llama-server$'); then
            info "Recreating llama-server with the rotated API key..."
            (cd "$root/docker" && docker compose up -d --force-recreate llama-server) \
                || warn "Restart failed. Run: openmono restart"
            return 0
        fi
    fi
    warn "Inference backend was not restarted. Start it with: openmono restart"
    return 0
}

# The only rotate path. Native Metal and the Docker/frp box both call this.
om_tunnel_rotate() {
    local new_key
    new_key="$(om_generate_api_key)"
    [[ -n "$new_key" ]] || { err "could not generate an inference API key"; return 1; }
    om_persist_api_key "$new_key" || { err "could not persist inference API key"; return 1; }
    om_materialize_api_key "$new_key" || { err "could not write the applied inference API key"; return 1; }
    if declare -F _apply_inference_settings >/dev/null 2>&1; then
        _apply_inference_settings || true
    fi
    om_tunnel_restart_inference || true
    ok "inference API key rotated (settings.json + docker/.env)"
    if [[ "${OM_TUNNEL_QUIET:-0}" != "1" ]]; then
        _om_tunnel_print_agent_instructions "$new_key"
    fi
    return 0
}
