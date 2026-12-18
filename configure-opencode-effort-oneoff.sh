#!/usr/bin/env bash
# Configure OpenCode reasoning-effort agents for cost control.
#
# Adds two primary agents to the global OpenCode config and makes the
# efficient one the default, so every new session (TUI and Zed ACP) starts
# on low effort instead of the model's catalog default of "max":
#
#   build : glm-5.3-flash#low, iteration cap, no subagents
#   deep  : glm-5.3-flash#max, higher iteration cap, for debugging/design
#
# Idempotent: merges the agents into ~/.config/opencode/opencode.json with
# jq, preserving existing keys (policies, providers, custom agents). The
# config only changes when the desired values differ. Existing config is
# backed up once, on first application.
#
# Requires OpenCode v2 (V2 schema: "agents", model {providerID, model,
# variant}). Zed needs no changes — it launches `opencode acp` and sessions
# inherit default_agent. Config reloads live; running sessions keep their
# current model.
#
# Usage: ./configure-opencode-effort-oneoff.sh
#        sudo ./configure-opencode-effort-oneoff.sh
# Env overrides:
#   OC_BUILD_VARIANT (default low)   OC_DEEP_VARIANT (default max)
#   OC_BUILD_STEPS    (default 6)    OC_DEEP_STEPS    (default 12)
#   OC_MODEL          (default opencode/glm-5.3-flash)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f "$SCRIPT_DIR/infra-env-helper.sh" ]]; then
  # shellcheck source=infra-env-helper.sh
  source "$SCRIPT_DIR/infra-env-helper.sh"
fi
INFRA_USER="${INFRA_USER:-$(id -un)}"
INFRA_HOME="${INFRA_HOME:-/home/${INFRA_USER}}"

OC_CONFIG="${OC_CONFIG:-${INFRA_HOME}/.config/opencode/opencode.json}"
OC_BIN="${OC_BIN:-opencode}"

OC_MODEL="${OC_MODEL:-opencode/glm-5.3-flash}"
OC_BUILD_VARIANT="${OC_BUILD_VARIANT:-low}"
OC_DEEP_VARIANT="${OC_DEEP_VARIANT:-max}"
OC_BUILD_STEPS="${OC_BUILD_STEPS:-6}"
OC_DEEP_STEPS="${OC_DEEP_STEPS:-12}"

PROVIDER_ID="${OC_MODEL%%/*}"
MODEL_ID="${OC_MODEL##*/}"

die() { echo "error: $*" >&2; exit 1; }

# --- 1. Preconditions -------------------------------------------------------

command -v "$OC_BIN" >/dev/null 2>&1 || die "$OC_BIN not found in PATH"
command -v jq >/dev/null 2>&1 || die "jq not found (dnf install -y jq)"
[[ -f "$OC_CONFIG" ]] || die "config missing: $OC_CONFIG"
[[ "$OC_MODEL" == */* ]] || die "OC_MODEL must be provider/model, got: $OC_MODEL"

# --- 2. Verify the model exposes the requested variants (live service) ------

check_variants() {
  local want=("$@") got
  got="$($OC_BIN api get /api/model 2>/dev/null \
    | jq -r --arg p "$PROVIDER_ID" --arg m "$MODEL_ID" \
      '.data[] | select(.providerID == $p and .id == $m)
       | .variants[]?.id' 2>/dev/null || true)"
  if [[ -z "$got" ]]; then
    echo "warning: could not query variants of $OC_MODEL (service unreachable?)"
    return 0
  fi
  local v missing=0
  for v in "${want[@]}"; do
    if ! grep -qx "$v" <<<"$got"; then
      echo "warning: variant '$v' not offered for $OC_MODEL (offered: $(echo "$got" | tr '\n' ' '))"
      missing=1
    fi
  done
  (( missing )) || echo "variants confirmed for $OC_MODEL: $(echo "$got" | tr '\n' ' ')"
}

check_variants "$OC_BUILD_VARIANT" "$OC_DEEP_VARIANT"

# --- 3. Merge agents into the global config --------------------------------

mkdir -p "$(dirname "$OC_CONFIG")"

applied_marker() {
  # True when the file already carries this script's build agent unchanged.
  jq -e --arg p "$PROVIDER_ID" --arg m "$MODEL_ID" \
        --arg bv "$OC_BUILD_VARIANT" --argjson bs "$OC_BUILD_STEPS" '
    .agents.build.model == {providerID: $p, model: $m, variant: $bv}
    and .agents.build.steps == $bs
    and .default_agent == "build"
  ' "$OC_CONFIG" >/dev/null 2>&1
}

if applied_marker; then
  echo "already configured: $OC_CONFIG"
else
  if ! jq -e 'has("agents") and .agents.build' "$OC_CONFIG" >/dev/null 2>&1; then
    cp "$OC_CONFIG" "$OC_CONFIG.bak.$(date +%Y%m%d%H%M%S)"
    echo "backed up existing config to $OC_CONFIG.bak.*"
  fi

  tmp="$(mktemp "${OC_CONFIG}.tmp.XXXXXX")"
  trap 'rm -f "$tmp"' EXIT

  jq --arg provider "$PROVIDER_ID" --arg model "$MODEL_ID" \
     --arg bv "$OC_BUILD_VARIANT" --arg dv "$OC_DEEP_VARIANT" \
     --argjson bs "$OC_BUILD_STEPS" --argjson ds "$OC_DEEP_STEPS" '
    .model = ($provider + "/" + $model)
    | .default_agent = "build"
    | .agents = ((.agents // {}) + {
        build: {
          description: "Efficient everyday coding (low reasoning effort)",
          mode: "primary",
          model: {providerID: $provider, model: $model, variant: $bv},
          steps: $bs,
          permissions: [
            {action: "subagent", resource: "*", effect: "deny"}
          ]
        },
        deep: {
          description: "Complex debugging and architecture (max reasoning effort)",
          mode: "primary",
          model: {providerID: $provider, model: $model, variant: $dv},
          steps: $ds
        }
      })
  ' "$OC_CONFIG" > "$tmp"

  jq -e . "$tmp" >/dev/null 2>&1 || die "merged config failed validation, aborting"
  mv "$tmp" "$OC_CONFIG"
  trap - EXIT
  echo "updated $OC_CONFIG"
fi

# --- 4. Ownership (when run via sudo) --------------------------------------

if [[ "$(id -u)" -eq 0 && "$INFRA_HOME" != /root ]]; then
  chown "${INFRA_USER}:${INFRA_USER}" "$OC_CONFIG" 2>/dev/null || true
fi

# --- 5. Verify what the running service picked up ---------------------------

echo
echo "Applied configuration:"
jq -r --arg p "$PROVIDER_ID" --arg m "$MODEL_ID" '
  "  default_agent: " + (.default_agent // "?"),
  "  model:         " + (.model // "?"),
  (.agents.build  // {} | "  build: #" + .model.variant + "  steps: " + (.steps | tostring)),
  (.agents.deep   // {} | "  deep:  #" + .model.variant + "  steps: " + (.steps | tostring))
' "$OC_CONFIG"

echo
echo "Next steps:"
echo "  1. New TUI and Zed ACP sessions start on ${OC_MODEL}#${OC_BUILD_VARIANT}."
echo "     Running sessions keep their current model/effort."
echo "  2. Switch to max effort for hard tasks: /agents → deep (TUI),"
echo "     or cycle the variant of the current model (Ctrl+T by default)."
echo "  3. steps caps agent turns, not reasoning tokens; raise"
echo "     OC_BUILD_STEPS/OC_DEEP_STEPS if build tasks get summarized early."
