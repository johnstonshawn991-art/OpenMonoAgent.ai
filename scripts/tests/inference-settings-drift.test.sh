#!/usr/bin/env bash
# Drift tests for the inference desired-state adapter. No Docker.
# The API key is never printed: failures say "diverged" or "leaked".
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../lib/inference-settings.sh
source "$ROOT/scripts/lib/inference-settings.sh"

PASS=0
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { PASS=$((PASS + 1)); echo "PASS: $*"; }

assert_silent() {
    local blob="$1" secret="$2" label="$3"
    if [[ -n "$secret" ]] && grep -F -q -- "$secret" <<<"$blob"; then
        fail "$label leaked a secret into command output"
    fi
}

keys_match() {
    local settings="$1" envf="$2" llm inf envk
    llm="$(jq -r '.llm.api_key // empty' "$settings")"
    inf="$(jq -r '.inference.api_key // empty' "$settings")"
    envk="$(sed -n 's/^LLAMA_API_KEY=//p' "$envf" | head -1)"
    [[ -n "$llm" && "$llm" == "$inf" && "$llm" == "$envk" ]]
}

setup_fixture() {
    FIX_DIR="$(mktemp -d)"
    export OPENMONO_SETTINGS_FILE="$FIX_DIR/settings.json"
    export OPENMONO_DOCKER_ENV="$FIX_DIR/docker.env"
    export OPENMONO_STATE_DIR="$FIX_DIR/state"
    export OPENMONO_FORCE_BACKEND=llama
    mkdir -p "$FIX_DIR/state"
}

# ── 1. Split keys are drift, and the report does not contain the key ────────
setup_fixture
dir="$FIX_DIR"
jq -n \
    --arg llm 'split-llm-value' \
    --arg inf 'split-inf-value' \
    '{llm:{api_key:$llm}, inference:{api_key:$inf, port:7500, parallel_slots:2}}' \
    > "$OPENMONO_SETTINGS_FILE"
printf 'LLAMA_API_KEY=%s\nINFERENCE_PORT=7474\nINFERENCE_PARALLEL=1\nLLAMA_PORT=8080\n' \
    'split-env-value' > "$OPENMONO_DOCKER_ENV"

set +e
om_drift_inference_knobs >"$dir/drift.out" 2>"$dir/drift.err"
rc=$?
set -e
[[ "$rc" == "2" ]] || fail "split keys should drift (rc=$rc)"
blob="$(cat "$dir/drift.out" "$dir/drift.err")"
assert_silent "$blob" 'split-llm-value' "drift"
assert_silent "$blob" 'split-inf-value' "drift"
assert_silent "$blob" 'split-env-value' "drift"
grep -q 'llm.api_key and inference.api_key differ' "$dir/drift.err" || fail "missing split-key drift line"
grep -q 'applied API key differs' "$dir/drift.err" || fail "missing applied-key drift line"
grep -q 'port applied=7474 want=7500' "$dir/drift.err" || fail "missing port drift"
grep -q 'slots applied=1 want=2' "$dir/drift.err" || fail "missing slots drift"
grep -q 'stale: LLAMA_PORT' "$dir/drift.err" || fail "missing stale LLAMA_PORT"
ok "drift reports a split key, port, slots, and stale legacy port without the secret"

# ── 2. Apply heals to one value and a second drift is clean ────────────────
om_apply_inference_knobs >"$dir/apply.out" 2>"$dir/apply.err"
keys_match "$OPENMONO_SETTINGS_FILE" "$OPENMONO_DOCKER_ENV" || fail "apply left key, settings, and env diverged"
grep -q '^LLAMA_PORT=' "$OPENMONO_DOCKER_ENV" && fail "apply left LLAMA_PORT in place"
grep -q '^INFERENCE_PORT=7500$' "$OPENMONO_DOCKER_ENV" || fail "apply did not write the desired port"
grep -q '^INFERENCE_PARALLEL=2$' "$OPENMONO_DOCKER_ENV" || fail "apply did not write the desired slots"
jq -e '.inference.port == 7500 and .inference.parallel_slots == 2' "$OPENMONO_SETTINGS_FILE" >/dev/null \
    || fail "apply did not pin port and slots into settings"
blob="$(cat "$dir/apply.out" "$dir/apply.err")"
llm="$(jq -r '.llm.api_key' "$OPENMONO_SETTINGS_FILE")"
assert_silent "$blob" "$llm" "apply"
assert_silent "$blob" 'split-inf-value' "apply"
assert_silent "$blob" 'split-env-value' "apply"
set +e
om_drift_inference_knobs >"$dir/after.out" 2>"$dir/after.err"
rc=$?
set -e
[[ "$rc" == "0" ]] || { echo "drift after apply:" >&2; cat "$dir/after.err" >&2; fail "expected no drift after apply (rc=$rc)"; }
ok "apply makes llm.api_key, inference.api_key, and LLAMA_API_KEY one value"

# ── 3. A missing key is generated into both settings fields and the env ─────
setup_fixture
dir="$FIX_DIR"
echo '{}' > "$OPENMONO_SETTINGS_FILE"
printf 'INFERENCE_BACKEND=llama\n' > "$OPENMONO_DOCKER_ENV"
om_apply_inference_knobs >"$dir/gen.out" 2>"$dir/gen.err"
[[ "${OM_API_KEY_GENERATED:-0}" == "1" ]] || fail "expected a generated key"
keys_match "$OPENMONO_SETTINGS_FILE" "$OPENMONO_DOCKER_ENV" || fail "generated key was not written to both settings keys and env"
llm="$(jq -r '.llm.api_key' "$OPENMONO_SETTINGS_FILE")"
assert_silent "$(cat "$dir/gen.out" "$dir/gen.err")" "$llm" "generate"
# 24 bytes hex
[[ "$llm" =~ ^[0-9a-f]{48}$ ]] || fail "generated key is not 24 bytes of hex"
ok "a missing key is generated once and not printed"

# ── 4. apply_settings.sh uses the adapter (the old path left the split) ─────
setup_fixture
dir="$FIX_DIR"
jq -n \
    --arg llm 'settings-llm-value' \
    --arg inf 'settings-inf-value' \
    '{llm:{api_key:$llm}, inference:{api_key:$inf, port:7474, parallel_slots:1}}' \
    > "$OPENMONO_SETTINGS_FILE"
printf 'LLAMA_API_KEY=%s\nINFERENCE_PORT=7474\nINFERENCE_PARALLEL=1\n' 'settings-env-value' > "$OPENMONO_DOCKER_ENV"
set +e
bash "$ROOT/scripts/apply_settings.sh" --check --quiet >"$dir/c.out" 2>"$dir/c.err"
rc=$?
set -e
[[ "$rc" == "2" ]] || fail "apply_settings --check should exit 2 on a split key (rc=$rc)"
blob="$(cat "$dir/c.out" "$dir/c.err")"
assert_silent "$blob" 'settings-llm-value' "apply_settings --check"
assert_silent "$blob" 'settings-inf-value' "apply_settings --check"
assert_silent "$blob" 'settings-env-value' "apply_settings --check"
bash "$ROOT/scripts/apply_settings.sh" --apply --quiet >"$dir/a.out" 2>"$dir/a.err"
keys_match "$OPENMONO_SETTINGS_FILE" "$OPENMONO_DOCKER_ENV" || fail "apply_settings --apply left the key split"
llm="$(jq -r '.llm.api_key' "$OPENMONO_SETTINGS_FILE")"
assert_silent "$(cat "$dir/a.out" "$dir/a.err")" "$llm" "apply_settings --apply"
set +e
bash "$ROOT/scripts/apply_settings.sh" --check --quiet >"$dir/c2.out" 2>"$dir/c2.err"
rc=$?
set -e
[[ "$rc" == "0" ]] || { cat "$dir/c2.err" >&2; fail "apply_settings --check should be clean after apply (rc=$rc)"; }
ok "apply_settings.sh delegates key, port, and slots and stays quiet about the secret"

# ── 5. Call sites do not assign the settings key themselves ─────────────────
if grep -n '\.llm\.api_key =' \
    "$ROOT/openmono" \
    "$ROOT/scripts/apply_settings.sh" \
    "$ROOT/scripts/macos/inference.sh" \
    "$ROOT/scripts/setup-tunnel-inference.sh" \
    "$ROOT/scripts/install_macos.sh" \
    >/dev/null; then
    fail "a caller still assigns llm.api_key; only inference-settings.sh may"
fi
if grep -n 'echo "LLAMA_API_KEY=' \
    "$ROOT/openmono" \
    "$ROOT/scripts/apply_settings.sh" \
    "$ROOT/scripts/macos/inference.sh" \
    "$ROOT/scripts/setup-tunnel-inference.sh" \
    "$ROOT/scripts/install_macos.sh" \
    >/dev/null; then
    fail "a caller still appends LLAMA_API_KEY; only the adapter may"
fi
ok "openmono, apply_settings, native, tunnel setup, and the macOS installer call the adapter"

# ── 6. openmono config set writes one key through the adapter ───────────────
home="$(mktemp -d)"
mkdir -p "$home/.openmono"
echo '{}' > "$home/.openmono/settings.json"
out="$(env -u OPENMONO_SETTINGS_FILE -u OPENMONO_DOCKER_ENV -u OPENMONO_STATE_DIR \
    HOME="$home" bash "$ROOT/openmono" config set llm.api_key 'config-set-secret-value' 2>&1)"
assert_silent "$out" 'config-set-secret-value' "openmono config set"
jq -e '.llm.api_key == "config-set-secret-value" and .inference.api_key == "config-set-secret-value"' \
    "$home/.openmono/settings.json" >/dev/null \
    || fail "openmono config set llm.api_key did not write both settings keys"
env -u OPENMONO_SETTINGS_FILE HOME="$home" bash "$ROOT/openmono" config set inference.api_key 'config-set-other-value' >/dev/null
jq -e '.llm.api_key == "config-set-other-value" and .inference.api_key == "config-set-other-value"' \
    "$home/.openmono/settings.json" >/dev/null \
    || fail "openmono config set inference.api_key did not keep the two keys together"
env -u OPENMONO_SETTINGS_FILE HOME="$home" bash "$ROOT/openmono" config set inference.port 7601 >/dev/null
env -u OPENMONO_SETTINGS_FILE HOME="$home" bash "$ROOT/openmono" config set inference.parallel_slots 3 >/dev/null
jq -e '.inference.port == 7601 and .inference.parallel_slots == 3' "$home/.openmono/settings.json" >/dev/null \
    || fail "openmono config set did not persist port and slots"
ok "openmono config set persists key, port, and slots through the adapter"

echo ""
echo "$PASS passed"
