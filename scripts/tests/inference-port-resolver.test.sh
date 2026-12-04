#!/usr/bin/env bash
# Table-driven tests for the one inference-port resolver. No Docker.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../lib/inference-port.sh
source "$ROOT/scripts/lib/inference-port.sh"

PASS=0
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { PASS=$((PASS + 1)); echo "PASS: $*"; }

unset OPENMONO_PORT INFERENCE_PORT LLAMA_PORT STRATA_PORT GATEWAY_ENABLED WEB_SEARCH_ENABLED WEB_SCRAPE_ENABLED GATEWAY_PORT || true

setup_fixture() {
    FIX_DIR="$(mktemp -d)"
    export OPENMONO_SETTINGS_FILE="$FIX_DIR/settings.json"
    export OPENMONO_DOCKER_ENV="$FIX_DIR/docker.env"
    export OPENMONO_STATE_DIR="$FIX_DIR/state"
    mkdir -p "$FIX_DIR/state"
    echo '{}' > "$OPENMONO_SETTINGS_FILE"
    : > "$OPENMONO_DOCKER_ENV"
    unset OPENMONO_PORT INFERENCE_PORT LLAMA_PORT STRATA_PORT || true
}

# settings_port | inference | llama | strata | gateway | gw_port | openmono_port | want_desired | want_applied | want_tunnel | name
table=(
    "7500|7474|1111|2222|off|| |7500|7474|7500|settings wins over every env key"
    "|7600|1111|2222|off|| |7600|7600|7600|INFERENCE_PORT before LLAMA_PORT and STRATA_PORT"
    "| |7700|2222|off|| |7700|7700|7700|LLAMA_PORT before STRATA_PORT"
    "| | |7800|off|| |7800|7800|7800|STRATA_PORT before the default"
    "| | | |off|| |7474|7474|7474|default 7474"
    "|8080| | |off|| |7474|8080|7474|legacy 8080 migrates only the desired port"
    "7500|7474| | |on|47481| |7500|7474|47481|gateway enabled uses GATEWAY_PORT as tunnel_target"
    "7500|7474| | |off|| |7500|7474|7500|gateway off tunnels the desired port"
    "nope|7475| | |off|| |7475|7475|7475|a non-numeric settings port is ignored"
    "7500|7474| | |off||7601|7601|7474|7601|OPENMONO_PORT overrides settings"
)

for row in "${table[@]}"; do
    IFS='|' read -r settings_port inf llama strata gateway gw_port override want_d want_a want_t name <<<"$row"
    setup_fixture
    if [[ -n "$settings_port" ]]; then
        jq -n --arg p "$settings_port" '{inference:{port:(if ($p|test("^[0-9]+$")) then ($p|tonumber) else $p end)}}' \
            > "$OPENMONO_SETTINGS_FILE"
    fi
    {
        [[ -n "$inf" ]] && printf 'INFERENCE_PORT=%s\n' "$inf"
        [[ -n "$llama" ]] && printf 'LLAMA_PORT=%s\n' "$llama"
        [[ -n "$strata" ]] && printf 'STRATA_PORT=%s\n' "$strata"
        if [[ "$gateway" == "on" ]]; then
            printf 'GATEWAY_ENABLED=true\n'
            [[ -n "$gw_port" ]] && printf 'GATEWAY_PORT=%s\n' "$gw_port"
        fi
    } > "$OPENMONO_DOCKER_ENV"
    if [[ -n "${override// /}" ]]; then
        export OPENMONO_PORT="$override"
    else
        unset OPENMONO_PORT || true
    fi
    # Trim the placeholder spaces used to keep empty columns.
    want_d="${want_d// /}"
    want_a="${want_a// /}"
    want_t="${want_t// /}"
    out="$(om_resolve_inference_port)"
    got_d="$(awk '/^desired /{print $2}' <<<"$out")"
    got_a="$(awk '/^applied /{print $2}' <<<"$out")"
    got_t="$(awk '/^tunnel_target /{print $2}' <<<"$out")"
    if [[ "$got_d" != "$want_d" || "$got_a" != "$want_a" || "$got_t" != "$want_t" ]]; then
        fail "$name: got desired=$got_d applied=$got_a tunnel_target=$got_t want $want_d $want_a $want_t"
    fi
    ok "$name"
done

# Call sites no longer reimplement the chain. The resolver is the only reader
# of the four legacy names together.
if grep -n 'LLAMA_PORT:-${STRATA_PORT\|STRATA_PORT:-7474' \
    "$ROOT/openmono" "$ROOT/scripts/healthcheck.sh" "$ROOT/scripts/setup-tunnel-inference.sh" \
    "$ROOT/scripts/install.sh" "$ROOT/scripts/install_macos.sh" >/dev/null; then
    fail "a caller still nests LLAMA_PORT and STRATA_PORT"
fi
ok "callers use om_resolve_inference_port"

echo ""
echo "$PASS passed"
