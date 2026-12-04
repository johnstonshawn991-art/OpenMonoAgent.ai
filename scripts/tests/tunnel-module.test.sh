#!/usr/bin/env bash
# Tunnel module tests. No Docker, no Tailscale CLI, no frpc.
# Generated keys are compared in files and must not appear in quiet output.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../lib/tunnel.sh
source "$ROOT/scripts/lib/tunnel.sh"

PASS=0
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { PASS=$((PASS + 1)); echo "PASS: $*"; }

assert_silent() {
    local blob="$1" secret="$2" label="$3"
    if [[ -n "$secret" ]] && grep -F -q -- "$secret" <<<"$blob"; then
        fail "$label leaked a secret into command output"
    fi
}

setup_fixture() {
    FIX_DIR="$(mktemp -d)"
    export OPENMONO_SETTINGS_FILE="$FIX_DIR/settings.json"
    export OPENMONO_DOCKER_ENV="$FIX_DIR/docker.env"
    export OPENMONO_STATE_DIR="$FIX_DIR/state"
    export OPENMONO_FORCE_BACKEND=llama
    export OM_TUNNEL_RELAY_CACHE="$FIX_DIR/relay.json"
    export OM_TUNNEL_FRPC_CONFIG="$FIX_DIR/frpc.toml"
    export OM_TUNNEL_TAILSCALE_CACHE="$FIX_DIR/tailscale.json"
    export OM_TUNNEL_TAILSCALE_STATUS_FILE="$FIX_DIR/status.json"
    export OM_TUNNEL_SERVICE_LOG="$FIX_DIR/service.log"
    export OM_TUNNEL_SKIP_RESTART=1
    export OM_TUNNEL_QUIET=1
    unset OM_TUNNEL_ADAPTER || true
    mkdir -p "$FIX_DIR/state"
    echo '{}' > "$OPENMONO_SETTINGS_FILE"
    : > "$OPENMONO_DOCKER_ENV"
    : > "$OM_TUNNEL_SERVICE_LOG"
}

# ── 1. One frp resolve path: hosted relay, self-hosted, toml fallback ───────
setup_fixture
jq -n '{frpsAddress:"frps-1.openmonoagent.ai", remotePort:17474}' > "$OM_TUNNEL_RELAY_CACHE"
export OM_TUNNEL_ADAPTER=frp
[[ "$(om_tunnel_resolve)" == "http://relay.openmonoagent.ai:17474" ]] \
    || fail "hosted relay did not resolve to relay.openmonoagent.ai"
jq -n '{frpsAddress:"203.0.113.10", remotePort:18080}' > "$OM_TUNNEL_RELAY_CACHE"
[[ "$(om_tunnel_resolve)" == "http://203.0.113.10:18080" ]] \
    || fail "self-hosted frpsAddress was rewritten"
rm -f "$OM_TUNNEL_RELAY_CACHE"
printf 'serverAddr = "10.9.8.7"\nremotePort = 19090\n' > "$OM_TUNNEL_FRPC_CONFIG"
[[ "$(om_tunnel_resolve)" == "http://10.9.8.7:19090" ]] \
    || fail "frpc.toml was not the resolve fallback"
ok "frp resolve is one path for relay.json and frpc.toml"

# ── 2. Tailscale adapter: fixture in, endpoint and one key out ──────────────
setup_fixture
export OM_TUNNEL_ADAPTER=tailscale
jq -n '{Self:{DNSName:"mini.tailnet.ts.net.", TailscaleIPs:["100.64.0.8","fd7a::1"]}}' \
    > "$OM_TUNNEL_TAILSCALE_STATUS_FILE"
out="$(om_tunnel_setup_tailscale 2>&1)" || fail "tailscale setup failed"
[[ "$(om_tunnel_resolve)" == "http://mini.tailnet.ts.net:7474" ]] \
    || fail "tailscale resolve did not use the MagicDNS endpoint"
llm="$(jq -r '.llm.api_key' "$OPENMONO_SETTINGS_FILE")"
inf="$(jq -r '.inference.api_key' "$OPENMONO_SETTINGS_FILE")"
envk="$(sed -n 's/^LLAMA_API_KEY=//p' "$OPENMONO_DOCKER_ENV")"
[[ -n "$llm" && "$llm" == "$inf" && "$llm" == "$envk" ]] || fail "tailscale setup left the key split"
assert_silent "$out" "$llm" "tailscale setup"
jq -e '.mode == "tailscale" and .endpoint == "http://mini.tailnet.ts.net:7474"' \
    "$OM_TUNNEL_TAILSCALE_CACHE" >/dev/null || fail "tailscale cache was not written"
ok "tailscale setup records one endpoint and one key"

# ── 3. Rotate is one function for every adapter ─────────────────────────────
setup_fixture
export OM_TUNNEL_ADAPTER=frp
jq -n '{frpsAddress:"203.0.113.9", remotePort:17474}' > "$OM_TUNNEL_RELAY_CACHE"
# Seed a split so rotate has something to heal.
jq -n --arg a 'old-llm' --arg b 'old-inf' '{llm:{api_key:$a}, inference:{api_key:$b, port:7474, parallel_slots:1}}' \
    > "$OPENMONO_SETTINGS_FILE"
printf 'LLAMA_API_KEY=%s\n' 'old-env' > "$OPENMONO_DOCKER_ENV"
out="$(om_tunnel_rotate 2>&1)" || fail "rotate failed"
llm="$(jq -r '.llm.api_key' "$OPENMONO_SETTINGS_FILE")"
inf="$(jq -r '.inference.api_key' "$OPENMONO_SETTINGS_FILE")"
envk="$(sed -n 's/^LLAMA_API_KEY=//p' "$OPENMONO_DOCKER_ENV")"
[[ -n "$llm" && "$llm" == "$inf" && "$llm" == "$envk" && "$llm" != "old-llm" ]] \
    || fail "rotate did not replace the split key with one new value"
assert_silent "$out" "$llm" "rotate"
assert_silent "$out" "old-llm" "rotate"
ok "rotate writes one key and does not print it when quiet"

# ── 4. Lifecycle seam records the adapter and does not require systemd ──────
setup_fixture
export OM_TUNNEL_ADAPTER=frp
om_tunnel_lifecycle start
export OM_TUNNEL_ADAPTER=native
om_tunnel_lifecycle restart
export OM_TUNNEL_ADAPTER=tailscale
om_tunnel_lifecycle stop
grep -qx 'frp start' "$OM_TUNNEL_SERVICE_LOG" || fail "frp start was not recorded"
grep -qx 'native restart' "$OM_TUNNEL_SERVICE_LOG" || fail "native restart was not recorded"
grep -qx 'tailscale stop' "$OM_TUNNEL_SERVICE_LOG" || fail "tailscale stop was not recorded"
status="$(OM_TUNNEL_ADAPTER=tailscale om_tunnel_status)"
grep -q 'adapter: tailscale' <<<"$status" || fail "status did not name the adapter"
grep -q 'endpoint: (not configured)' <<<"$status" || fail "empty tailscale cache should say not configured"
ok "lifecycle and status go through the module"

# ── 5. The duplicate rotate bodies are gone ─────────────────────────────────
if grep -n 'native_cmd_tunnel_rotate_key' "$ROOT/openmono" "$ROOT/scripts/macos/inference.sh" >/dev/null; then
    fail "native_cmd_tunnel_rotate_key still exists"
fi
if grep -n 'LLAMA_API_KEY=$new_key\|native_cmd_tunnel_rotate_key' \
    "$ROOT/openmono" "$ROOT/scripts/macos/inference.sh" >/dev/null; then
    fail "openmono or native inference still has its own rotate-key body"
fi
# The frp endpoint parser lives in the module. Callers may call the function.
if grep -n '\.frpsAddress' "$ROOT/openmono" "$ROOT/scripts/macos/inference.sh" "$ROOT/scripts/macos/tunnel.sh" >/dev/null; then
    fail "a caller still parses frpsAddress; resolve belongs to the tunnel module"
fi
defs="$(grep -c '^om_tunnel_rotate()' "$ROOT/scripts/lib/tunnel.sh")"
[[ "$defs" == "1" ]] || fail "expected one om_tunnel_rotate, found $defs"
if ! grep -n 'rotate-key)' -A 3 "$ROOT/openmono" | grep -q 'om_tunnel_rotate'; then
    fail "openmono tunnel rotate-key does not call om_tunnel_rotate"
fi
ok "rotate-key has a single implementation"

echo ""
echo "$PASS passed"
