#!/usr/bin/env bash
# One inference-port resolver.
#
#   om_resolve_inference_port
#     sets OM_PORT_DESIRED, OM_PORT_APPLIED, OM_PORT_TUNNEL
#     and prints three lines: desired, applied, tunnel_target
#
# desired (what settings and installers want), first valid port:
#   OPENMONO_PORT           explicit installer override
#   settings.inference.port
#   INFERENCE_PORT          docker/.env, then strata.env, then the process
#   LLAMA_PORT              same places
#   STRATA_PORT             same places
#   7474
# A legacy 8080 that did not come from settings or OPENMONO_PORT becomes 7474.
#
# applied is the same chain without settings and without OPENMONO_PORT, and
# without the 8080 migration. It is the port written for the running server.
#
# tunnel_target is GATEWAY_PORT (default 47480) when the gateway or a web
# service is enabled, otherwise desired.

_om_port_ok() {
    local p="$1"
    [[ "$p" =~ ^[0-9]+$ ]] || return 1
    [ "$p" -ge 1 ] && [ "$p" -le 65535 ]
}

_om_port_clean() {
    local val="$1"
    val="${val%\"}"
    val="${val#\"}"
    printf '%s' "$val" | tr -d '[:space:]'
}

_om_port_file_get() {
    local key="$1" file="$2" val
    [[ -n "$file" && -f "$file" ]] || return 0
    val="$(sed -n "s/^${key}=//p" "$file" 2>/dev/null | head -1 || true)"
    _om_port_clean "$val"
}

_om_port_settings() {
    local settings="${OPENMONO_SETTINGS_FILE:-$HOME/.openmono/settings.json}"
    [[ -f "$settings" ]] || return 0
    command -v jq >/dev/null 2>&1 || return 0
    jq -r '.inference.port // empty' "$settings" 2>/dev/null || true
}

_om_port_lookup() {
    local key="$1" val docker strata
    docker="${OPENMONO_DOCKER_ENV:-}"
    if [[ -z "$docker" && -n "${REPO_DIR:-}" ]]; then
        docker="$REPO_DIR/docker/.env"
    fi
    strata="${OPENMONO_STATE_DIR:-$HOME/.openmono}/strata.env"
    val="$(_om_port_file_get "$key" "$docker")"
    if [[ -z "$val" ]]; then
        val="$(_om_port_file_get "$key" "$strata")"
    fi
    if [[ -z "$val" && -n "${!key+x}" ]]; then
        val="$(_om_port_clean "${!key}")"
    fi
    printf '%s' "$val"
}

_om_port_chain() {
    local key val
    for key in INFERENCE_PORT LLAMA_PORT STRATA_PORT; do
        val="$(_om_port_lookup "$key")"
        if _om_port_ok "$val"; then
            printf '%s' "$val"
            return 0
        fi
    done
    return 1
}

_om_port_gateway_on() {
    local flag
    flag="$(_om_port_lookup GATEWAY_ENABLED)"
    [[ "$flag" == "true" || "$flag" == "1" ]] && return 0
    flag="$(_om_port_lookup WEB_SEARCH_ENABLED)"
    [[ "$flag" == "true" ]] && return 0
    flag="$(_om_port_lookup WEB_SCRAPE_ENABLED)"
    [[ "$flag" == "true" ]] && return 0
    return 1
}

# Resolve desired, applied, and tunnel_target. Safe to call repeatedly.
om_resolve_inference_port() {
    local from_settings="" from_override="" chained="" desired applied tunnel gw
    from_override="${OPENMONO_PORT:-}"
    from_settings="$(_om_port_settings)"
    if _om_port_ok "$from_override"; then
        desired="$from_override"
    elif _om_port_ok "$from_settings"; then
        desired="$from_settings"
    elif chained="$(_om_port_chain)"; then
        if [[ "$chained" == "8080" ]]; then
            desired="7474"
        else
            desired="$chained"
        fi
    else
        desired="7474"
    fi

    if chained="$(_om_port_chain)"; then
        applied="$chained"
    else
        applied="7474"
    fi

    if _om_port_gateway_on; then
        gw="$(_om_port_lookup GATEWAY_PORT)"
        if _om_port_ok "$gw"; then
            tunnel="$gw"
        else
            tunnel="47480"
        fi
    else
        tunnel="$desired"
    fi

    OM_PORT_DESIRED="$desired"
    OM_PORT_APPLIED="$applied"
    OM_PORT_TUNNEL="$tunnel"
    printf 'desired %s\napplied %s\ntunnel_target %s\n' "$desired" "$applied" "$tunnel"
}
