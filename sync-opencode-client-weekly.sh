#!/usr/bin/env bash
# Keep global OpenCode + Zed (ACP) client config aligned with infra templates.
#
# Modes:
#   opencode (alias: zed) — OpenCode subscription; Cursor denied; Zed ACP enabled.
#   cursor               — Cursor-only OpenCode provider; Cursor credential retained;
#                          managed OpenCode ACP entry removed from Zed.
#
# Usage:
#   ./sync-opencode-client-weekly.sh                 # apply persisted mode (default opencode)
#   ./sync-opencode-client-weekly.sh --check         # report drift only (read-only)
#   ./sync-opencode-client-weekly.sh --status        # show persisted mode + auth state
#   ./sync-opencode-client-weekly.sh --mode cursor   # switch persisted mode and apply
#   ./sync-opencode-client-weekly.sh cursor          # same as --mode cursor
#   ./sync-opencode-client-weekly.sh opencode        # same as --mode opencode
#
# Authentication reconciliation (opencode mode; idempotent, unattended-safe):
#   * Detects whether the configured credential exists (`opencode auth list`).
#   * Verifies its authentication status; a stored credential is not
#     necessarily the active one — the active credential is read from the
#     OpenCode DB (read-only).
#   * Switches to the configured credential only when necessary
#     (`opencode auth switch opencode <label>`; non-interactive, no-op when
#     already active).
#   * Never initiates an interactive login; missing/invalid authentication is
#     reported as an actionable warning instead.
#   * Never touches Cursor or other integrations; only removes explicitly
#     configured obsolete labels, opt-in via OPENCODE_PRUNE_OBSOLETE_AUTH=1,
#     and only while the replacement credential is verified authenticated and
#     active. Removing a credential affects the local stored credential only —
#     OpenCode Console workspaces and balances are not affected.
#
# Host overrides (optional, in ~/infra-app/infra-env-helper.sh):
#   OPENCODE_DEFAULT_MODEL=opencode/some-model   (must exist in `opencode models`)
#   OPENCODE_AUTH_LABEL=workspacelabel           (expected active OpenCode credential)
#   OPENCODE_OBSOLETE_AUTH_LABELS="Old1,Old2"    (comma-separated labels eligible for cleanup)
#   OPENCODE_PRUNE_OBSOLETE_AUTH=0|1             (default 0 — opt-in obsolete credential removal)
#   OPENCODE_ENABLED_PROVIDERS="opencode"        (opencode-mode provider allowlist)
#   CURSOR_DEFAULT_MODEL=cursor/some-model       (optional cursor-mode model)
#   CURSOR_ENABLED_PROVIDERS="cursor"            (cursor-mode provider allowlist)
#   OPENCODE_BIN=${INFRA_HOME}/.opencode/bin/opencode
#   OPENCODE_UPGRADE=0|1          (default 1 — opencode upgrade when binary exists)
#   OPENCODE_ZED_ACP_PRINT_LOGS=0|1
#   OPENCODE_ZED_PRUNE_CURSOR=0|1 (default 1 — remove Cursor ACP entries in opencode mode)
#   OPENCODE_SKILLS_DIR=...       (default ${INFRA_REPO}/.opencode/skills — registered
#                                  as an OpenCode `skills` source in the generated config)
#   OPENCODE_CLI_TIMEOUT=60       (per-command guard so unattended runs cannot hang)
#   OPENCODE_MODE_FILE=${INFRA_APP_DIR}/opencode-sync/mode
#   INFRA_TARGET_HOME=...         (override target home; mainly for tests)
#
# Install weekly timer: sudo ./manage-weekly-maintenance.sh install

set -euo pipefail

ORIG_ARGS=("$@")

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=infra-env-helper.sh
source "$SCRIPT_DIR/infra-env-helper.sh"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

TEMPLATE_DIR="${SCRIPT_DIR}/templates"
LOG_DIR="${OPENCODE_SYNC_LOG_DIR:-${INFRA_APP_DIR}/opencode-sync}"
RUN_LOG="${LOG_DIR}/runs.log"
MODE_FILE="${OPENCODE_MODE_FILE:-${INFRA_APP_DIR}/opencode-sync/mode}"

CHECK_ONLY=0
STATUS_ONLY=0
SET_MODE=0
REQUESTED_MODE=""
MODEL_TO_APPLY=""
MODEL_UNAVAILABLE=0
WARNINGS=0
CHANGES=0

usage() {
  cat <<EOF
Usage: $0 [--check] [--status] [--mode opencode|cursor] [opencode|cursor|status]

Modes:
  opencode (zed)  OpenCode subscription; Cursor provider denied; Zed ACP enabled.
  cursor          Cursor-only OpenCode provider; use Cursor app directly.
                  The managed OpenCode ACP entry is removed from Zed.

Syncs:
  \${XDG_CONFIG_HOME}/opencode/opencode.json   (mode-specific template)
  \${XDG_CONFIG_HOME}/opencode/package.json    (mode-specific npm dependencies)
  \${XDG_CONFIG_HOME}/zed/settings.json        (OpenCode ACP per mode)

Mode state: $MODE_FILE

Requires: jq, npm (when switching OpenCode package dependencies)

Logs: $RUN_LOG
EOF
  exit 1
}

normalize_mode() {
  case "$1" in
    opencode|zed) printf 'opencode\n' ;;
    cursor) printf 'cursor\n' ;;
    *) return 1 ;;
  esac
}

resolve_mode() {
  local raw="" mode=""
  if [[ -n "$REQUESTED_MODE" ]]; then
    raw="$REQUESTED_MODE"
  elif [[ -n "${OPENCODE_CLIENT_MODE:-}" ]]; then
    raw="${OPENCODE_CLIENT_MODE}"
  elif [[ -f "$MODE_FILE" ]]; then
    raw="$(tr -d '[:space:]' <"$MODE_FILE" 2>/dev/null || true)"
  fi
  if [[ -n "$raw" ]] && mode="$(normalize_mode "$raw")"; then
    printf '%s\n' "$mode"
  else
    printf 'opencode\n'
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage ;;
    --check) CHECK_ONLY=1 ;;
    --status|status) STATUS_ONLY=1 ;;
    --mode)
      shift
      [[ $# -gt 0 ]] || usage
      REQUESTED_MODE="$(normalize_mode "$1")" || {
        echo -e "${RED}Unknown mode: $1${NC}" >&2
        usage
      }
      SET_MODE=1
      ;;
    --mode=*)
      REQUESTED_MODE="$(normalize_mode "${1#*=}")" || {
        echo -e "${RED}Unknown mode: ${1#*=}${NC}" >&2
        usage
      }
      SET_MODE=1
      ;;
    opencode|zed|cursor)
      REQUESTED_MODE="$(normalize_mode "$1")"
      SET_MODE=1
      ;;
    *) echo -e "${RED}Unknown option: $1${NC}" >&2; usage ;;
  esac
  shift
done

if [[ "$SET_MODE" -eq 1 && "$CHECK_ONLY" -eq 1 ]]; then
  echo -e "${RED}--check cannot be combined with --mode${NC}" >&2
  usage
fi

log_line() {
  local level="$1"
  shift
  local msg="$*"
  local ts
  ts="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
  mkdir -p "$LOG_DIR"
  printf '%s level=%s %s\n' "$ts" "$level" "$msg" >>"$RUN_LOG"
}

warn() {
  echo -e "${YELLOW}⚠ $*${NC}"
  log_line warn "$*"
  ((WARNINGS++)) || true
}

ok() {
  echo -e "${GREEN}✓ $*${NC}"
  log_line info "$*"
}

info() {
  echo -e "${BLUE}$*${NC}"
  log_line info "$*"
}

normalize_json_hash() {
  local f="$1"
  if [[ ! -f "$f" ]]; then
    echo ""
    return 0
  fi
  jq -S -c . "$f" 2>/dev/null | sha256sum | awk '{print $1}'
}

hash_json_string() {
  printf '%s' "$1" | jq -S -c . | sha256sum | awk '{print $1}'
}

run_as_user() {
  local user="$1"
  shift
  if [[ "$(id -un)" == "$user" ]]; then
    "$@"
  else
    sudo -u "$user" -- "$@"
  fi
}

require_cmd() {
  local c="$1"
  if ! command -v "$c" >/dev/null 2>&1; then
    echo -e "${RED}Error: required command not found: $c${NC}" >&2
    exit 1
  fi
}

persist_mode() {
  local mode="$1"
  local current=""
  if [[ -f "$MODE_FILE" ]]; then
    current="$(tr -d '[:space:]' <"$MODE_FILE" 2>/dev/null || true)"
  fi
  if [[ "$current" == "$mode" ]]; then
    ok "Mode already $mode ($MODE_FILE)"
    return 0
  fi
  mkdir -p "$(dirname "$MODE_FILE")"
  printf '%s\n' "$mode" >"$MODE_FILE"
  chmod 600 "$MODE_FILE" 2>/dev/null || true
  ok "Mode set to $mode ($MODE_FILE)"
}

read_credential_state() {
  # Read-only credential snapshot from the OpenCode DB.
  # Prints:
  #   opencode_active=<label of active opencode credential, may be empty>
  #   cursor_count=<number of stored cursor credentials>
  #   opencode_cred<TAB><label><TAB><0|1>   (one line per stored credential)
  # Return codes: 0 = read; 2 = no DB (no stored credentials); 1 = unreadable.
  local home_dir="$1"
  local db="${home_dir}/.local/share/opencode/opencode.db"
  [[ -f "$db" ]] || return 2
  command -v python3 >/dev/null 2>&1 || return 1
  python3 - "$db" <<'PY' 2>/dev/null
import sqlite3
import sys

try:
    con = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True)
    rows = list(con.execute("select integration_id, label, active from credential"))
except Exception:
    sys.exit(1)

opencode = [(label, 1 if active else 0) for integration, label, active in rows
            if integration == "opencode"]
cursor = [label for integration, label, active in rows
          if integration == "cursor"]
active = [label for label, flag in opencode if flag]
print(f"opencode_active={active[0] if active else ''}")
print(f"cursor_count={len(cursor)}")
for label, flag in opencode:
    print(f"opencode_cred\t{label}\t{flag}")
PY
}

trim_str() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s\n' "$s"
}

oc_cli() {
  # Run the OpenCode CLI without a TTY and with a timeout guard so an
  # unattended run can never hang on a prompt. All output goes to the caller.
  local bin="$1"
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "${OPENCODE_CLI_TIMEOUT:-60}" "$bin" "$@" </dev/null
  else
    "$bin" "$@" </dev/null
  fi
}

auth_list_json() {
  # Print `opencode auth list --format json`; return 1 when unavailable.
  local bin="$1" out
  if ! out="$(oc_cli "$bin" auth list --format json 2>/dev/null)"; then
    return 1
  fi
  if ! jq -e 'type == "array"' <<<"$out" >/dev/null 2>&1; then
    return 1
  fi
  printf '%s\n' "$out"
}

credential_status() {
  # $1 = auth list JSON, $2 = credential label.
  # Prints "ok" (stored, healthy), a status value such as "needs_auth", or ""
  # when the label does not exist in the opencode integration. Other
  # integrations (Cursor, Claude Agent, …) are never matched.
  jq -r --arg l "$2" '
    [ .[] | select(.id == "opencode") | .connections[]? | select(.label == $l) ][0]
    | if . == null then "" else (.status.status // "ok") end
  ' <<<"$1" 2>/dev/null
}

show_status() {
  local mode="$1"
  local home_dir="$2"
  local bin="${3:-}"
  local state="" oc_active="" cursor_count=""
  state="$(read_credential_state "$home_dir" || true)"
  oc_active="$(sed -n 's/^opencode_active=//p' <<<"$state")"
  cursor_count="$(sed -n 's/^cursor_count=//p' <<<"$state")"
  info "Mode: $mode ($MODE_FILE)"
  info "Active OpenCode credential: ${oc_active:-unknown}"
  info "Stored Cursor credential(s): ${cursor_count:-unknown}"
  if [[ "$mode" != "cursor" && -n "${OPENCODE_AUTH_LABEL:-}" ]]; then
    local auth_json="" exp_status=""
    info "Expected OpenCode credential: ${OPENCODE_AUTH_LABEL}"
    if [[ -x "$bin" ]] && auth_json="$(auth_list_json "$bin")"; then
      exp_status="$(credential_status "$auth_json" "${OPENCODE_AUTH_LABEL}")"
      case "$exp_status" in
        ok) info "Expected credential '${OPENCODE_AUTH_LABEL}': stored + authenticated" ;;
        "") info "Expected credential '${OPENCODE_AUTH_LABEL}': not stored" ;;
        *) warn "Expected credential '${OPENCODE_AUTH_LABEL}': status $exp_status" ;;
      esac
      if [[ "$oc_active" != "${OPENCODE_AUTH_LABEL}" ]]; then
        warn "Active credential '${oc_active:-<none>}' differs from expected '${OPENCODE_AUTH_LABEL}' (apply run will switch)"
      fi
    else
      info "OpenCode auth list unavailable; credential statuses not verified"
    fi
  fi
  if [[ "$mode" == "cursor" ]]; then
    info "Zed: managed OpenCode ACP disabled; use the Cursor app directly"
  else
    info "Zed: OpenCode ACP enabled"
  fi
}

build_opencode_config() {
  local mode="$1"
  local model="${2:-}"
  local base providers_raw
  if [[ "$mode" == "cursor" ]]; then
    base="$TEMPLATE_DIR/cursor.opencode.json"
    providers_raw="${CURSOR_ENABLED_PROVIDERS:-cursor}"
  else
    base="$TEMPLATE_DIR/opencode.json"
    providers_raw="${OPENCODE_ENABLED_PROVIDERS:-opencode}"
  fi
  if [[ ! -f "$base" ]]; then
    echo -e "${RED}Missing template: $base${NC}" >&2
    exit 1
  fi

  local content
  content="$(cat "$base")"

  if [[ -n "${providers_raw//[[:space:],]/}" ]]; then
    local -a providers=()
    read -r -a providers <<<"${providers_raw//,/ }"
    local providers_json
    providers_json="$(printf '%s\n' "${providers[@]}" | jq -R . | jq -s .)"
    content="$(jq --argjson p "$providers_json" '.enabled_providers = $p' <<<"$content")"
  fi

  if [[ -n "$model" ]]; then
    content="$(jq --arg m "$model" '. + {model: $m}' <<<"$content")"
  fi

  # Register the repo skills directory as an OpenCode skill source (absolute
  # path, resolved per host; e.g. the `atelier` and `maintenance-run`
  # skills). Appends to whatever the template already lists. A missing dir
  # is reported, not fatal.
  local skills_dir="${OPENCODE_SKILLS_DIR:-${INFRA_REPO}/.opencode/skills}"
  if [[ -d "$skills_dir" ]]; then
    content="$(jq --arg s "$skills_dir" '.skills = ((.skills // []) + [$s])' <<<"$content")"
  else
    # >&2: this function runs under command substitution — stdout is the
    # captured config JSON and must stay clean.
    info "Skills source skipped (dir missing): $skills_dir" >&2
  fi

  printf '%s\n' "$content"
}

sync_json_file() {
  local dest="$1"
  local content="$2"
  local label="$3"
  local new_hash existing_hash existing_mode=""
  new_hash="$(hash_json_string "$content")"
  existing_hash="$(normalize_json_hash "$dest")"
  if [[ "$new_hash" == "$existing_hash" ]]; then
    ok "${label}: unchanged ($dest)"
    return 0
  fi
  if [[ "$CHECK_ONLY" -eq 1 ]]; then
    warn "${label}: would update $dest"
    ((CHANGES++)) || true
    return 0
  fi
  if [[ -f "$dest" ]]; then
    existing_mode="$(stat -c '%a' "$dest" 2>/dev/null || true)"
  fi
  mkdir -p "$(dirname "$dest")"
  printf '%s\n' "$content" | jq . >"${dest}.tmp.$$"
  chmod "${existing_mode:-600}" "${dest}.tmp.$$" 2>/dev/null || true
  mv "${dest}.tmp.$$" "$dest"
  ok "${label}: updated $dest"
  ((CHANGES++)) || true
}

sync_zed_agent_server() {
  local mode="$1"
  local zed_settings="$2"
  local opencode_bin="$3"
  local print_logs="${OPENCODE_ZED_ACP_PRINT_LOGS:-1}"
  local args_json content
  if [[ "$print_logs" == "1" || "$print_logs" == "true" ]]; then
    args_json='["--print-logs", "acp"]'
  else
    args_json='["acp"]'
  fi

  if [[ "$mode" == "cursor" ]]; then
    if [[ ! -f "$zed_settings" ]]; then
      ok "Zed ACP: no settings file; nothing to disable"
      return 0
    fi
    content="$(jq 'if .agent_servers then del(.agent_servers.OpenCode) else . end' "$zed_settings")"
    sync_json_file "$zed_settings" "$content" "Zed ACP (OpenCode disabled)"
    return 0
  fi

  local jq_filter='.'
  if [[ "${OPENCODE_ZED_PRUNE_CURSOR:-1}" == "1" || "${OPENCODE_ZED_PRUNE_CURSOR:-1}" == "true" ]]; then
    jq_filter='del(.agent_servers.Cursor, .agent_servers.cursor)'
  fi

  if [[ -f "$zed_settings" ]]; then
    content="$(jq \
      --arg cmd "$opencode_bin" \
      --argjson args "$args_json" \
      "$jq_filter | .agent_servers = ((.agent_servers // {}) + {OpenCode: {command: \$cmd, args: \$args}})" \
      "$zed_settings")"
  else
    content="$(jq -n \
      --arg cmd "$opencode_bin" \
      --argjson args "$args_json" \
      '{agent_servers: {OpenCode: {command: $cmd, args: $args}}}')"
  fi

  local others
  others="$(jq -r '.agent_servers // {} | keys[] | select(. != "OpenCode")' <<<"$content" 2>/dev/null | paste -sd, -)"
  if [[ -n "$others" ]]; then
    warn "Zed has other agent servers configured: $others"
  fi
  sync_json_file "$zed_settings" "$content" "Zed ACP"
}

maybe_upgrade_opencode() {
  local bin="$1"
  local do_upgrade="${OPENCODE_UPGRADE:-1}"
  if [[ "$do_upgrade" != "1" && "$do_upgrade" != "true" ]]; then
    info "OpenCode upgrade skipped (OPENCODE_UPGRADE=$do_upgrade)"
    return 0
  fi
  if [[ ! -x "$bin" ]]; then
    warn "OpenCode binary missing; set OPENCODE_BIN or install to ~/.opencode/bin"
    return 0
  fi
  if [[ "$CHECK_ONLY" -eq 1 ]]; then
    info "Would run: $bin upgrade (OPENCODE_UPGRADE=1)"
    return 0
  fi
  info "Upgrading OpenCode ($bin upgrade)…"
  if ! "$bin" upgrade 2>&1 | tee -a "$RUN_LOG"; then
    warn "opencode upgrade failed (non-fatal)"
  fi
}

resolve_model_for_mode() {
  local mode="$1"
  local bin="$2"
  local model=""
  MODEL_TO_APPLY=""

  if [[ "$mode" == "cursor" ]]; then
    model="${CURSOR_DEFAULT_MODEL:-}"
    if [[ -z "$model" ]]; then
      return 0
    fi
    if [[ "$model" != cursor/* ]]; then
      warn "CURSOR_DEFAULT_MODEL=$model is not a cursor/* model; leaving model unset"
      return 0
    fi
    MODEL_TO_APPLY="$model"
    return 0
  fi

  model="${OPENCODE_DEFAULT_MODEL:-}"
  if [[ -z "$model" ]]; then
    return 0
  fi
  if [[ "$model" != opencode/* ]]; then
    warn "OPENCODE_DEFAULT_MODEL=$model is not an opencode/* model; leaving model unset"
    return 0
  fi
  if [[ ! -x "$bin" ]]; then
    MODEL_TO_APPLY="$model"
    return 0
  fi

  local available
  if ! available="$("$bin" models 2>/dev/null)"; then
    warn "Could not list OpenCode models; applying $model without validation"
    MODEL_TO_APPLY="$model"
    return 0
  fi
  if grep -Fxq "$model" <<<"$available"; then
    MODEL_TO_APPLY="$model"
  else
    MODEL_UNAVAILABLE=1
    warn "Configured model $model is not currently available; keeping any existing model unchanged (run: opencode models)"
  fi
}

reconcile_auth() {
  # Deliberate, idempotent authentication reconciliation. Safe for unattended
  # weekly runs: no interactive login is ever initiated, no credential is
  # removed unless explicitly configured and safely replaceable, and repeated
  # runs converge without unnecessary switching.
  local mode="$1"
  local bin="$2"
  local home_dir="$3"

  # --- cursor mode: only report on the stored Cursor credential ---------------
  if [[ "$mode" == "cursor" ]]; then
    local state="" cursor_count=""
    state="$(read_credential_state "$home_dir" || true)"
    cursor_count="$(sed -n 's/^cursor_count=//p' <<<"$state")"
    if [[ -z "$cursor_count" ]]; then
      warn "Could not read credential state from OpenCode DB"
    elif [[ "$cursor_count" -eq 0 ]]; then
      warn "No stored Cursor credential — run: opencode auth login cursor"
    else
      ok "Cursor credential present (stored in OpenCode DB)"
    fi
    return 0
  fi

  # --- opencode mode ----------------------------------------------------------
  local expected="${OPENCODE_AUTH_LABEL:-}"

  # Active credential: read-only DB snapshot. A stored credential is not
  # necessarily the active one.
  local state="" rc=0 active="" cursor_count="" db_ok=1
  state="$(read_credential_state "$home_dir")" || rc=$?
  if [[ "$rc" -eq 2 || ! -f "${home_dir}/.local/share/opencode/opencode.db" ]]; then
    db_ok=1   # no DB yet → no stored credentials
    state=""
  elif [[ "$rc" -ne 0 ]]; then
    db_ok=0   # DB exists but unreadable → active credential unknown
  fi
  active="$(sed -n 's/^opencode_active=//p' <<<"$state")"
  cursor_count="$(sed -n 's/^cursor_count=//p' <<<"$state")"
  [[ "$db_ok" -eq 1 ]] || active="unknown"

  # Credential statuses (existence + authentication) via the CLI.
  local auth_json="" auth_ok=0
  if [[ -x "$bin" ]] && auth_json="$(auth_list_json "$bin")"; then
    auth_ok=1
  fi

  if [[ -n "$cursor_count" && "$cursor_count" -gt 0 ]]; then
    info "Cursor credential retained for cursor mode (blocked while in opencode mode)"
  fi

  # Nothing configured → legacy reporting only (no switching, no cleanup).
  if [[ -z "$expected" ]]; then
    if [[ "$active" == "unknown" ]]; then
      warn "Could not read credential state from OpenCode DB"
    elif [[ -z "$active" ]]; then
      warn "No active OpenCode credential — run: opencode auth login"
    else
      ok "Active OpenCode credential: $active"
      if [[ "$auth_ok" -eq 1 ]] && [[ "$(credential_status "$auth_json" "$active")" == "needs_auth" ]]; then
        warn "Active OpenCode credential '$active' needs re-authentication"
      fi
    fi
    return 0
  fi

  info "Expected OpenCode credential: $expected"

  # Existence per source of truth.
  local expected_status=""
  if [[ "$auth_ok" -eq 1 ]]; then
    expected_status="$(credential_status "$auth_json" "$expected")"
    [[ -n "$expected_status" ]] || expected_status="missing"
  fi
  local exists_in_db=0 line
  while IFS= read -r line; do
    if [[ "$(cut -f1 <<<"$line")" == "$expected" ]]; then
      exists_in_db=1
      break
    fi
  done < <(sed -n 's/^opencode_cred\t//p' <<<"$state")

  # Case 1: expected credential not stored anywhere → actionable warning,
  # never an unattended login, never any destructive action.
  if [[ "$expected_status" == "missing" || ( "$auth_ok" -eq 0 && "$db_ok" -eq 1 && "$exists_in_db" -eq 0 ) ]]; then
    warn "Expected OpenCode credential '$expected' is not stored — run: opencode auth login (interactive; never attempted by this script)"
    if [[ -n "$active" && "$active" != "unknown" ]]; then
      info "Keeping current active credential '$active' (untouched)"
      if [[ "$auth_ok" -eq 1 && "$(credential_status "$auth_json" "$active")" == "needs_auth" ]]; then
        warn "Active OpenCode credential '$active' needs re-authentication"
      fi
    elif [[ "$active" == "unknown" ]]; then
      warn "Could not determine the active OpenCode credential (DB unreadable)"
    else
      warn "No active OpenCode credential — run: opencode auth login"
    fi
    return 0
  fi

  # Case 2: neither source can verify authentication status → report only.
  if [[ "$auth_ok" -eq 0 && "$db_ok" -eq 0 ]]; then
    warn "Cannot verify OpenCode credentials (DB unreadable and 'opencode auth list' unavailable); nothing changed"
    return 0
  fi

  # Case 3: DB readable but `opencode auth list` unavailable → existence and
  # active state are known, authentication status is not. Never switch to a
  # credential that could not be verified.
  if [[ "$auth_ok" -eq 0 ]]; then
    if [[ "$active" == "$expected" ]]; then
      ok "Active OpenCode credential: $active (authentication status unverified: 'opencode auth list' unavailable)"
    else
      warn "Cannot verify authentication status of '$expected' ('opencode auth list' unavailable)"
      if [[ -n "$active" && "$active" != "unknown" ]]; then
        info "Keeping current active credential '$active'"
      elif [[ "$active" == "unknown" ]]; then
        warn "Could not determine the active OpenCode credential (DB unreadable)"
      else
        warn "No active OpenCode credential — run: opencode auth login"
      fi
    fi
    return 0
  fi

  # Case 4: expected credential stored but needs re-authentication → never
  # switch away from a working credential, never prune.
  if [[ "$expected_status" == "needs_auth" ]]; then
    warn "Stored OpenCode credential '$expected' needs re-authentication — run: opencode auth login (interactive; never attempted by this script)"
    if [[ "$active" == "$expected" ]]; then
      :
    elif [[ -n "$active" && "$active" != "unknown" ]] \
        && [[ -n "$(credential_status "$auth_json" "$active")" ]] \
        && [[ "$(credential_status "$auth_json" "$active")" != "needs_auth" ]]; then
      info "Keeping working credential '$active' active; refusing to switch to a credential that needs re-authentication"
    elif [[ -n "$active" && "$active" != "unknown" ]]; then
      warn "Active OpenCode credential '$active' also needs re-authentication — run: opencode auth login"
    else
      warn "No verifiable active OpenCode credential — run: opencode auth login"
    fi
    return 0
  fi

  # Case 5: expected credential stored + authenticated. Converge the active
  # credential, then (opt-in) prune obsolete labels.
  if [[ "$active" == "$expected" ]]; then
    ok "Active OpenCode credential: $active (as configured)"
  elif [[ "$active" == "unknown" ]]; then
    warn "Could not read the active credential from the OpenCode DB"
    if [[ "$CHECK_ONLY" -eq 1 ]]; then
      warn "Would run: opencode auth switch opencode \"$expected\" (best effort; no-op if already active)"
      ((CHANGES++)) || true
      return 0
    fi
    info "Best-effort switch to '$expected' (no-op if already active)…"
    if ! oc_cli "$bin" auth switch opencode "$expected" >>"$RUN_LOG" 2>&1; then
      warn "opencode auth switch failed for '$expected' (non-fatal)"
      return 0
    fi
    ok "Best-effort switch to '$expected' completed (DB verification unavailable)"
    return 0
  else
    if [[ -n "$active" ]]; then
      info "Active OpenCode credential is '$active', expected '$expected'"
    else
      info "No active OpenCode credential; expected '$expected'"
    fi
    if [[ "$CHECK_ONLY" -eq 1 ]]; then
      warn "Would switch active OpenCode credential: '${active:-<none>}' → '$expected'"
      ((CHANGES++)) || true
      return 0
    fi
    info "Switching active OpenCode credential to '$expected'…"
    if ! oc_cli "$bin" auth switch opencode "$expected" >>"$RUN_LOG" 2>&1; then
      warn "opencode auth switch failed for '$expected' (non-fatal); existing credentials untouched"
      return 0
    fi
    # Verify the switch took effect before any cleanup decision.
    local post_state="" post_active=""
    post_state="$(read_credential_state "$home_dir" 2>/dev/null || true)"
    post_active="$(sed -n 's/^opencode_active=//p' <<<"$post_state")"
    if [[ "$post_active" != "$expected" ]]; then
      warn "Switch to '$expected' could not be verified in the OpenCode DB; skipping obsolete-credential cleanup"
      return 0
    fi
    ok "Switched active OpenCode credential to '$expected'"
    active="$expected"
  fi

  prune_obsolete_credentials "$bin" "$expected" "$active" "$auth_json"
}

prune_obsolete_credentials() {
  # Opt-in removal of explicitly configured obsolete credentials.
  # Safety rules:
  #   * only labels from OPENCODE_OBSOLETE_AUTH_LABELS, matched exactly,
  #     only within the opencode integration (Cursor / Claude Agent / API keys
  #     not listed are never touched);
  #   * never the expected label, never the currently active credential,
  #     never the last stored opencode credential;
  #   * the caller has already verified the replacement credential is
  #     authenticated AND active;
  #   * removal uses the supported `opencode auth logout` command — the
  #     database is never modified directly; removing a credential affects
  #     the local stored credential only (workspaces/balances untouched).
  local bin="$1" expected="$2" active="$3" auth_json="$4"
  local raw="${OPENCODE_OBSOLETE_AUTH_LABELS:-}"
  local enabled="${OPENCODE_PRUNE_OBSOLETE_AUTH:-0}"
  [[ -n "$raw" ]] || return 0
  if [[ "$enabled" != "1" && "$enabled" != "true" ]]; then
    info "Obsolete OpenCode credential label(s) configured but cleanup disabled: $raw (set OPENCODE_PRUNE_OBSOLETE_AUTH=1 to enable)"
    return 0
  fi

  local -a labels=()
  IFS=',' read -r -a labels <<<"$raw"
  local label st remaining verify_json=""
  for label in "${labels[@]}"; do
    label="$(trim_str "$label")"
    [[ -n "$label" ]] || continue
    [[ "$label" == "$expected" ]] && continue
    st="$(credential_status "$auth_json" "$label")"
    if [[ -z "$st" ]]; then
      continue   # not stored → nothing to remove (idempotent)
    fi
    if [[ "$label" == "$active" ]]; then
      warn "Refusing to remove obsolete credential '$label': it is currently active"
      continue
    fi
    remaining="$(jq -r --arg l "$label" \
      '[.[] | select(.id=="opencode") | .connections[]? | select(.label != $l)] | length' \
      <<<"$auth_json" 2>/dev/null || true)"
    if [[ "${remaining:-0}" -lt 1 ]]; then
      warn "Refusing to remove obsolete credential '$label': it is the only stored OpenCode credential"
      continue
    fi
    if [[ "$CHECK_ONLY" -eq 1 ]]; then
      warn "Would remove obsolete OpenCode credential '$label' (opencode auth logout opencode \"$label\")"
      ((CHANGES++)) || true
      continue
    fi
    info "Removing obsolete OpenCode credential '$label' (local stored credential only — OpenCode Console workspaces and balances are not affected)…"
    if ! oc_cli "$bin" auth logout opencode "$label" >>"$RUN_LOG" 2>&1; then
      warn "opencode auth logout failed for '$label' (non-fatal)"
      continue
    fi
    if verify_json="$(auth_list_json "$bin")"; then
      if [[ -n "$(credential_status "$verify_json" "$label")" ]]; then
        warn "Credential '$label' still present after logout (non-fatal)"
        continue
      fi
    fi
    ok "Removed obsolete OpenCode credential '$label'"
  done
}

npm_sync_config_plugins() {
  local config_dir="$1"
  local mode="$2"
  local pkg_template
  if [[ "$mode" == "cursor" ]]; then
    pkg_template="$TEMPLATE_DIR/cursor.package.json"
  else
    pkg_template="$TEMPLATE_DIR/package.json"
  fi
  if [[ ! -f "$pkg_template" ]]; then
    warn "Missing package template: $pkg_template"
    return 0
  fi

  local dest_pkg="$config_dir/package.json"
  local tpl_hash dest_hash need_install=0
  tpl_hash="$(normalize_json_hash "$pkg_template")"
  dest_hash="$(normalize_json_hash "$dest_pkg")"

  if [[ "$tpl_hash" != "$dest_hash" ]]; then
    if [[ "$CHECK_ONLY" -eq 1 ]]; then
      warn "opencode npm package.json: would update $dest_pkg"
      ((CHANGES++)) || true
      return 0
    fi
    cp "$pkg_template" "$dest_pkg"
    ok "opencode npm package.json: updated for $mode mode"
    ((CHANGES++)) || true
    need_install=1
  else
    ok "opencode npm package.json: unchanged"
  fi

  if [[ "$mode" == "cursor" && ! -f "$config_dir/node_modules/cursor-opencode-provider/package.json" ]]; then
    info "Cursor plugin dependency missing from node_modules"
    need_install=1
  elif [[ "$mode" == "opencode" && -d "$config_dir/node_modules/cursor-opencode-provider" ]]; then
    info "Cursor plugin still present in node_modules; npm install will prune it"
    need_install=1
  fi

  if [[ "$need_install" -eq 1 ]]; then
    if [[ "$CHECK_ONLY" -eq 1 ]]; then
      warn "opencode node_modules: npm install would run in $config_dir"
      ((CHANGES++)) || true
      return 0
    fi
    if command -v npm >/dev/null 2>&1; then
      info "Running npm install in $config_dir ($mode mode dependencies)…"
      (cd "$config_dir" && npm install --no-fund --no-audit 2>&1) | tee -a "$RUN_LOG" || warn "npm install in opencode config dir failed"
    else
      warn "npm not found — cannot sync global opencode config node_modules"
    fi
  fi
}

main_for_user() {
  local home_dir="$1"
  local xdg_config="${XDG_CONFIG_HOME:-$home_dir/.config}"
  local opencode_config_dir="$xdg_config/opencode"
  local zed_settings="$xdg_config/zed/settings.json"
  local opencode_bin="${OPENCODE_BIN:-$home_dir/.opencode/bin/opencode}"
  if [[ ! -x "$opencode_bin" ]] && command -v opencode >/dev/null 2>&1; then
    opencode_bin="$(command -v opencode)"
  fi

  local mode
  mode="$(resolve_mode)"
  if [[ "$SET_MODE" -eq 1 ]]; then
    mode="$REQUESTED_MODE"
    persist_mode "$mode"
  fi

  info "Target user: $INFRA_USER  mode: $mode  opencode: $opencode_bin"

  if [[ "$STATUS_ONLY" -eq 1 ]]; then
    show_status "$mode" "$home_dir" "$opencode_bin"
    return 0
  fi

  maybe_upgrade_opencode "$opencode_bin"
  # Reconcile authentication first so model validation and config generation
  # reflect the configured (active) credential. --check stays read-only.
  reconcile_auth "$mode" "$opencode_bin" "$home_dir"
  resolve_model_for_mode "$mode" "$opencode_bin"

  local oc_json
  oc_json="$(build_opencode_config "$mode" "$MODEL_TO_APPLY")"
  # Never overwrite a working configuration when the configured model is
  # unavailable: keep the existing model key (no silent substitution — the
  # missing model is reported by resolve_model_for_mode).
  if [[ "$MODEL_UNAVAILABLE" -eq 1 && "$mode" == "opencode" && -f "$opencode_config_dir/opencode.json" ]]; then
    local live_model=""
    live_model="$(jq -r '.model // empty' "$opencode_config_dir/opencode.json" 2>/dev/null || true)"
    if [[ -n "$live_model" ]]; then
      oc_json="$(jq --arg m "$live_model" '. + {model: $m}' <<<"$oc_json")"
      info "Keeping existing model '$live_model' (configured model unavailable)"
    fi
  fi
  sync_json_file "$opencode_config_dir/opencode.json" "$oc_json" "OpenCode config ($mode)"
  npm_sync_config_plugins "$opencode_config_dir" "$mode"
  sync_zed_agent_server "$mode" "$zed_settings" "$opencode_bin"
}

require_cmd jq

if [[ ! -d "$TEMPLATE_DIR" ]]; then
  echo -e "${RED}Missing templates: $TEMPLATE_DIR${NC}" >&2
  exit 1
fi

TARGET_HOME="${INFRA_TARGET_HOME:-$(getent passwd "$INFRA_USER" | cut -d: -f6)}"
if [[ -z "$TARGET_HOME" || ! -d "$TARGET_HOME" ]]; then
  echo -e "${RED}No home directory for INFRA_USER=$INFRA_USER${NC}" >&2
  exit 1
fi

log_line info "start check_only=${CHECK_ONLY} status_only=${STATUS_ONLY} set_mode=${SET_MODE} requested_mode=${REQUESTED_MODE:-} user=${INFRA_USER}"

if [[ "$(id -un)" == "$INFRA_USER" ]]; then
  main_for_user "$TARGET_HOME"
else
  run_as_user "$INFRA_USER" env \
    INFRA_REPO="$INFRA_REPO" \
    INFRA_APP_DIR="$INFRA_APP_DIR" \
    INFRA_USER="$INFRA_USER" \
    INFRA_HOME="$INFRA_HOME" \
    INFRA_TARGET_HOME="${INFRA_TARGET_HOME:-}" \
    OPENCODE_BIN="${OPENCODE_BIN:-}" \
    OPENCODE_DEFAULT_MODEL="${OPENCODE_DEFAULT_MODEL:-}" \
    OPENCODE_AUTH_LABEL="${OPENCODE_AUTH_LABEL:-}" \
    OPENCODE_OBSOLETE_AUTH_LABELS="${OPENCODE_OBSOLETE_AUTH_LABELS:-}" \
    OPENCODE_PRUNE_OBSOLETE_AUTH="${OPENCODE_PRUNE_OBSOLETE_AUTH:-}" \
    OPENCODE_ENABLED_PROVIDERS="${OPENCODE_ENABLED_PROVIDERS:-}" \
    OPENCODE_CLIENT_MODE="${OPENCODE_CLIENT_MODE:-}" \
    OPENCODE_MODE_FILE="$MODE_FILE" \
    CURSOR_DEFAULT_MODEL="${CURSOR_DEFAULT_MODEL:-}" \
    CURSOR_ENABLED_PROVIDERS="${CURSOR_ENABLED_PROVIDERS:-}" \
    OPENCODE_UPGRADE="${OPENCODE_UPGRADE:-1}" \
    OPENCODE_ZED_ACP_PRINT_LOGS="${OPENCODE_ZED_ACP_PRINT_LOGS:-1}" \
    OPENCODE_ZED_PRUNE_CURSOR="${OPENCODE_ZED_PRUNE_CURSOR:-1}" \
    OPENCODE_CLI_TIMEOUT="${OPENCODE_CLI_TIMEOUT:-60}" \
    OPENCODE_SYNC_LOG_DIR="$LOG_DIR" \
    bash "$SCRIPT_DIR/sync-opencode-client-weekly.sh" "${ORIG_ARGS[@]}"
fi

if [[ "$CHECK_ONLY" -eq 1 ]]; then
  if [[ "$CHANGES" -gt 0 ]]; then
    warn "Drift detected ($CHANGES item(s) would change)"
    exit 2
  fi
  ok "No drift detected"
fi

if [[ "$WARNINGS" -gt 0 ]]; then
  exit 0
fi
