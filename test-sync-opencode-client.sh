#!/usr/bin/env bash
# Tests for sync-opencode-client-weekly.sh using temporary directories and a
# mock OpenCode CLI (no real config, credentials, or DB are touched).
#
# Run:  ./test-sync-opencode-client.sh
#
# The mock CLI keeps its state in a temp SQLite DB with the same `credential`
# schema the script reads (plus a mock_status table for auth statuses). Switch
# and logout mutations go through the mock so the script's read-back
# verification is exercised end to end. Every CLI call is logged to
# calls.log; assertions verify which commands ran.

set -u

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SYNC_SCRIPT="$REPO/sync-opencode-client-weekly.sh"
TMP_ROOT="$(mktemp -d /tmp/opencode/sync-tests-XXXXXX)"
trap 'rm -rf "$TMP_ROOT"' EXIT

PASS=0
FAIL=0
FAILED_NAMES=()

pass() { PASS=$((PASS + 1)); echo "  ok - $1"; }
fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  FAIL - $1${2:+ — $2}"; }

assert_contains() { # $1 = name, $2 = haystack, $3 = needle
  if grep -qF -- "$3" <<<"$2"; then pass "$1"; else fail "$1" "missing '$3'"; fi
}
assert_not_contains() { # $1 = name, $2 = haystack, $3 = needle
  if grep -qF -- "$3" <<<"$2"; then fail "$1" "unexpected '$3'"; else pass "$1"; fi
}
assert_eq() {
  if [[ "$2" == "$3" ]]; then pass "$4"; else fail "$4" "got '$2', want '$3'"; fi
}

db_active_label() { # $1 = db path → active opencode credential label
  python3 - "$1" <<'PY'
import sqlite3, sys
con = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True)
rows = [l for i, l, a in con.execute("select integration_id, label, active from credential")
        if i == "opencode" and a]
print(rows[0] if rows else "")
PY
}

db_has_credential() { # $1 = db, $2 = integration, $3 = label → yes/no
  python3 - "$@" <<'PY'
import sqlite3, sys
con = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True)
row = con.execute("select 1 from credential where integration_id=? and label=?",
                  (sys.argv[2], sys.argv[3])).fetchone()
print("yes" if row else "no")
PY
}

calls_count() { # $1 = calls.log, $2 = exact command line prefix
  [[ -f "$1" ]] || { echo 0; return; }
  local n
  n="$(grep -cF "call: $2" "$1" 2>/dev/null || true)"
  echo "${n:-0}"
}

install_mock_cli() {
  mkdir -p "$TMP_ROOT/bin"
  cat >"$TMP_ROOT/bin/mock-opencode" <<'MOCK'
#!/usr/bin/env bash
# Minimal OpenCode CLI mock. State: OPENCODE_MOCK_DB (sqlite credential DB),
# OPENCODE_MOCK_STATE (models.txt, calls.log). MOCK_FAIL_SWITCH=1 or
# MOCK_FAIL_AUTH_LIST=1 simulate command failures.
set -u
STATE="${OPENCODE_MOCK_STATE:?OPENCODE_MOCK_STATE not set}"
DB="${OPENCODE_MOCK_DB:?OPENCODE_MOCK_DB not set}"
mkdir -p "$STATE"
printf '%s\n' "call: $*" >>"$STATE/calls.log"
cmd="${1:-}"; [[ $# -gt 0 ]] && shift
case "$cmd" in
  models)
    [[ -f "$STATE/models.txt" ]] && cat "$STATE/models.txt"
    exit 0
    ;;
  upgrade)
    exit 0
    ;;
  auth)
    sub="${1:-}"; [[ $# -gt 0 ]] && shift
    case "$sub" in
      list)
        if [[ "${MOCK_FAIL_AUTH_LIST:-0}" == "1" ]]; then
          echo "mock auth list failure" >&2
          exit 1
        fi
        fmt="default"
        [[ "${1:-}" == "--format" ]] && fmt="${2:-default}"
        python3 - "$DB" "$fmt" <<'PY'
import json, sqlite3, sys
db, fmt = sys.argv[1], sys.argv[2]
con = sqlite3.connect(f"file:{db}?mode=ro", uri=True)
rows = list(con.execute("select integration_id, label, active from credential"))
try:
    statuses = {(i, l): s for i, l, s in
                con.execute("select integration_id, label, status from mock_status")}
except Exception:
    statuses = {}
names = {"opencode": "OpenCode", "cursor": "Cursor", "claude-agent": "Claude Agent"}
out = []
for integ in ("claude-agent", "opencode", "cursor"):
    creds = [l for i, l, a in rows if i == integ]
    if not creds:
        continue
    conns = []
    for l in creds:
        c = {"type": "credential",
             "id": "cred_mock_" + f"{integ}_{l}".replace(" ", "_"),
             "label": l,
             "method": "oauth"}
        st = statuses.get((integ, l))
        if st:
            c["status"] = {"status": st, "message": "mock status"}
        conns.append(c)
    out.append({"id": integ, "name": names.get(integ, integ), "connections": conns})
if fmt == "json":
    print(json.dumps(out))
else:
    for i in out:
        for c in i["connections"]:
            st = c.get("status", {}).get("status", "stored")
            print(f'{i["name"]:<14}{c["label"]:<28}{st}')
PY
        ;;
      switch | logout)
        target="${1:-}"; label="${2:-}"
        if [[ "${MOCK_FAIL_SWITCH:-0}" == "1" && "$sub" == "switch" ]]; then
          echo "mock switch failure"
          exit 1
        fi
        python3 - "$DB" "$sub" "$target" "$label" <<'PY'
import sqlite3, sys
db, sub, target, label = sys.argv[1:5]
con = sqlite3.connect(db)
row = con.execute("select 1 from credential where integration_id=? and label=?",
                  (target, label)).fetchone()
if not row:
    print(f"Credential not found for {target}: {label}")
    sys.exit(1)
if sub == "switch":
    con.execute("update credential set active=case when label=? then 1 else 0 end "
                "where integration_id=?", (label, target))
else:
    con.execute("delete from credential where integration_id=? and label=?",
                (target, label))
con.commit()
print("Done")
PY
        ;;
      *)
        exit 0
        ;;
    esac
    ;;
  *)
    exit 0
    ;;
esac
MOCK
  chmod +x "$TMP_ROOT/bin/mock-opencode"
}

make_db() { # $@ = entries "integration:label:active[:status]"
  python3 - "$OPENCODE_MOCK_DB" "$@" <<'PY'
import sqlite3, sys
db = sys.argv[1]
entries = sys.argv[2:]
con = sqlite3.connect(db)
con.execute("""create table if not exists credential (
    id text primary key, integration_id text, label text, value text,
    connector_id text, method_id text, active integer,
    time_created integer, time_updated integer)""")
con.execute("""create table if not exists mock_status (
    integration_id text, label text, status text)""")
for n, e in enumerate(entries):
    parts = e.split(":")
    integ, label, active = parts[0], parts[1], int(parts[2])
    status = parts[3] if len(parts) > 3 else ""
    con.execute("insert into credential (id, integration_id, label, active) values (?,?,?,?)",
                (f"cred_mock_{n:03d}", integ, label, active))
    if status:
        con.execute("insert into mock_status (integration_id, label, status) values (?,?,?)",
                    (integ, label, status))
con.commit()
PY
}

setup_env() { # fresh per-test environment; prints the test dir
  T="$(mktemp -d "$TMP_ROOT/case-XXXXXX")"
  mkdir -p "$T/home/.local/share/opencode" "$T/config" "$T/infra-app" "$T/mock"
  cat >"$T/infra-app/infra-env-helper.sh" <<EOF
: "\${INFRA_REPO:?}"
source "\${INFRA_REPO}/infra-env-helper-shared.sh"
EOF
  export INFRA_REPO="$REPO"
  export INFRA_APP_DIR="$T/infra-app"
  export INFRA_USER="$(id -un)"
  export INFRA_TARGET_HOME="$T/home"
  export XDG_CONFIG_HOME="$T/config"
  export OPENCODE_BIN="$TMP_ROOT/bin/mock-opencode"
  export OPENCODE_UPGRADE=0
  export OPENCODE_MOCK_STATE="$T/mock"
  export OPENCODE_MOCK_DB="$T/home/.local/share/opencode/opencode.db"
  export OPENCODE_SYNC_LOG_DIR="$T/infra-app/opencode-sync"
  export OPENCODE_DEFAULT_MODEL="opencode/glm-5.3"
  export OPENCODE_AUTH_LABEL="discernible-oc-workspace"
  export OPENCODE_OBSOLETE_AUTH_LABELS=""
  export OPENCODE_PRUNE_OBSOLETE_AUTH="0"
  unset OPENCODE_CLIENT_MODE OPENCODE_ENABLED_PROVIDERS CURSOR_DEFAULT_MODEL \
    CURSOR_ENABLED_PROVIDERS OPENCODE_SKILLS_DIR MOCK_FAIL_SWITCH MOCK_FAIL_AUTH_LIST
  cat >"$T/mock/models.txt" <<'EOM'
opencode/glm-5.3
opencode/glm-5.3-flash
opencode/deepseek-v4.1-flash-free
EOM
  CALLS="$T/mock/calls.log"
  DB="$OPENCODE_MOCK_DB"
  CONFIG_JSON="$T/config/opencode/opencode.json"
}

# Mirrors the real dedalo43 credential set (2026-12-13).
standard_db() {
  make_db \
    "claude-agent:Claude Agent:1" \
    "opencode:discernible-oc-workspace:1" \
    "opencode:Default:0" \
    "opencode:OpenCode 3:0" \
    "opencode:OpenCode 2:0" \
    "opencode:OpenCode:0:needs_auth" \
    "cursor:OAuth:0"
}

run_sync() {
  OUT="$(bash "$SYNC_SCRIPT" "$@" 2>&1)"
  RC=$?
  # Global invariant (unattended safety): no scenario may ever attempt an
  # interactive login. The mock logs every invocation, so a stray
  # `auth login` would be visible here even though it would no-op.
  if [[ -f "${CALLS:-}" ]] && grep -qF 'call: auth login' "$CALLS" 2>/dev/null; then
    fail "unattended run attempted 'auth login'" "found in $(basename "$CALLS")"
  fi
}

# ---------------------------------------------------------------- t01
t01_expected_already_active() {
  setup_env
  standard_db
  run_sync
  assert_eq "t01 exit code" "$RC" "0" "t01: apply run exits 0"
  assert_eq "t01 no switch performed" "$(calls_count "$CALLS" "auth switch opencode discernible-oc-workspace")" "0" "t01: no unnecessary switch"
  assert_eq "t01 no logout performed" "$(calls_count "$CALLS" "auth logout")" "0" "t01: no logout"
  assert_contains "t01 reports active" "$OUT" "as configured" "t01: reports configured credential active"
  assert_contains "t01 model applied" "$OUT" "updated" "t01: config synced"
  assert_eq "t01 model pinned" "$(jq -r '.model' "$CONFIG_JSON")" "opencode/glm-5.3" "t01: default model applied"
  run_sync --check
  assert_eq "t01 check exit" "$RC" "0" "t01: second --check reports no drift"
  assert_contains "t01 check no drift" "$OUT" "No drift detected" "t01: no drift on re-run"
}

# ---------------------------------------------------------------- t02
t02_stored_but_inactive_switches() {
  setup_env
  make_db \
    "claude-agent:Claude Agent:1" \
    "opencode:discernible-oc-workspace:0" \
    "opencode:Other Workspace:1" \
    "opencode:OpenCode 2:0" \
    "cursor:OAuth:0"
  run_sync
  assert_eq "t02 exit code" "$RC" "0" "t02: apply run exits 0"
  assert_eq "t02 switch invoked" "$(calls_count "$CALLS" "auth switch opencode discernible-oc-workspace")" "1" "t02: switch to expected"
  assert_eq "t02 active after switch" "$(db_active_label "$DB")" "discernible-oc-workspace" "t02: expected credential active"
  assert_eq "t02 no logout" "$(calls_count "$CALLS" "auth logout")" "0" "t02: no logout"
  run_sync
  assert_eq "t02 idempotent" "$(calls_count "$CALLS" "auth switch opencode discernible-oc-workspace")" "1" "t02: no repeated switch"
}

# ---------------------------------------------------------------- t03
t03_missing_expected_no_login_no_prune() {
  setup_env
  make_db \
    "claude-agent:Claude Agent:1" \
    "opencode:Other Workspace:1" \
    "opencode:Default:0" \
    "cursor:OAuth:0"
  export OPENCODE_OBSOLETE_AUTH_LABELS="Default"
  export OPENCODE_PRUNE_OBSOLETE_AUTH=1
  run_sync
  assert_eq "t03 exit code" "$RC" "0" "t03: apply run exits 0"
  assert_eq "t03 no switch" "$(calls_count "$CALLS" "auth switch")" "0" "t03: no switch attempted"
  assert_eq "t03 no logout" "$(calls_count "$CALLS" "auth logout")" "0" "t03: no unattended login/prune"
  assert_contains "t03 actionable warning" "$OUT" "is not stored — run: opencode auth login" "t03: actionable warning"
  assert_eq "t03 working credential kept" "$(db_active_label "$DB")" "Other Workspace" "t03: active credential preserved"
  assert_eq "t03 obsolete kept" "$(db_has_credential "$DB" opencode Default)" "yes" "t03: obsolete not pruned while replacement missing"
}

# ---------------------------------------------------------------- t04
t04_expected_needs_auth_keeps_working() {
  setup_env
  make_db \
    "claude-agent:Claude Agent:1" \
    "opencode:discernible-oc-workspace:0:needs_auth" \
    "opencode:Other Workspace:1" \
    "opencode:Default:0" \
    "cursor:OAuth:0"
  export OPENCODE_OBSOLETE_AUTH_LABELS="Default"
  export OPENCODE_PRUNE_OBSOLETE_AUTH=1
  run_sync
  assert_eq "t04 no switch" "$(calls_count "$CALLS" "auth switch")" "0" "t04: refuses switching to needs_auth credential"
  assert_eq "t04 no logout" "$(calls_count "$CALLS" "auth logout")" "0" "t04: no prune while replacement unauthenticated"
  assert_contains "t04 reauth warning" "$OUT" "needs re-authentication" "t04: re-auth warning"
  assert_contains "t04 keeps working" "$OUT" "Keeping working credential 'Other Workspace'" "t04: working credential kept"
  assert_eq "t04 active preserved" "$(db_active_label "$DB")" "Other Workspace" "t04: active preserved"
}

# ---------------------------------------------------------------- t05
t05_obsolete_cleanup_applies() {
  setup_env
  standard_db
  export OPENCODE_OBSOLETE_AUTH_LABELS="Default"
  export OPENCODE_PRUNE_OBSOLETE_AUTH=1
  run_sync
  assert_eq "t05 exit code" "$RC" "0" "t05: apply run exits 0"
  assert_eq "t05 logout invoked" "$(calls_count "$CALLS" "auth logout opencode Default")" "1" "t05: obsolete credential removed via CLI"
  assert_eq "t05 removed from db" "$(db_has_credential "$DB" opencode Default)" "no" "t05: obsolete gone"
  assert_eq "t05 cursor untouched" "$(db_has_credential "$DB" cursor OAuth)" "yes" "t05: Cursor credential preserved"
  assert_eq "t05 api keys preserved" "$(db_has_credential "$DB" opencode "OpenCode 2")" "yes" "t05: unrelated API key preserved"
  assert_eq "t05 second key preserved" "$(db_has_credential "$DB" opencode "OpenCode 3")" "yes" "t05: second API key preserved"
  assert_eq "t05 claude preserved" "$(db_has_credential "$DB" claude-agent "Claude Agent")" "yes" "t05: other integration preserved"
  run_sync
  assert_eq "t05 idempotent" "$(calls_count "$CALLS" "auth logout opencode Default")" "1" "t05: no repeated logout"
}

# ---------------------------------------------------------------- t06
t06_obsolete_cleanup_disabled_by_default() {
  setup_env
  standard_db
  export OPENCODE_OBSOLETE_AUTH_LABELS="Default"
  # OPENCODE_PRUNE_OBSOLETE_AUTH stays 0 (default)
  run_sync
  assert_eq "t06 no logout" "$(calls_count "$CALLS" "auth logout")" "0" "t06: cleanup is opt-in"
  assert_contains "t06 notes disabled" "$OUT" "cleanup disabled" "t06: reports disabled cleanup"
  assert_eq "t06 obsolete kept" "$(db_has_credential "$DB" opencode Default)" "yes" "t06: obsolete retained"
}

# ---------------------------------------------------------------- t07
t07_never_delete_only_working_credential() {
  # 7a: expected missing, obsolete Default is the active credential.
  setup_env
  make_db \
    "claude-agent:Claude Agent:1" \
    "opencode:Default:1" \
    "cursor:OAuth:0"
  export OPENCODE_OBSOLETE_AUTH_LABELS="Default"
  export OPENCODE_PRUNE_OBSOLETE_AUTH=1
  run_sync
  assert_eq "t07a no logout" "$(calls_count "$CALLS" "auth logout")" "0" "t07a: never deletes the active/only working credential"
  assert_eq "t07a kept" "$(db_has_credential "$DB" opencode Default)" "yes" "t07a: working credential retained"
  assert_contains "t07a missing warning" "$OUT" "is not stored" "t07a: reports missing expected credential"

  # 7b: expected stored but needs_auth; obsolete Default is active.
  setup_env
  make_db \
    "claude-agent:Claude Agent:1" \
    "opencode:discernible-oc-workspace:0:needs_auth" \
    "opencode:Default:1" \
    "cursor:OAuth:0"
  export OPENCODE_OBSOLETE_AUTH_LABELS="Default"
  export OPENCODE_PRUNE_OBSOLETE_AUTH=1
  run_sync
  assert_eq "t07b no switch" "$(calls_count "$CALLS" "auth switch")" "0" "t07b: no switch to needs_auth"
  assert_eq "t07b no logout" "$(calls_count "$CALLS" "auth logout")" "0" "t07b: active working credential never removed"
  assert_eq "t07b kept" "$(db_active_label "$DB")" "Default" "t07b: Default still active"
}

# ---------------------------------------------------------------- t08
t08_check_is_readonly() {
  # 8a: drift (wrong active credential + config missing) → report, no action.
  setup_env
  make_db \
    "claude-agent:Claude Agent:1" \
    "opencode:discernible-oc-workspace:0" \
    "opencode:Other Workspace:1" \
    "opencode:Default:0" \
    "cursor:OAuth:0"
  export OPENCODE_OBSOLETE_AUTH_LABELS="Default"
  export OPENCODE_PRUNE_OBSOLETE_AUTH=1
  run_sync --check
  assert_eq "t08a check exit" "$RC" "2" "t08a: --check exits 2 on drift"
  assert_eq "t08a no switch" "$(calls_count "$CALLS" "auth switch")" "0" "t08a: --check never switches"
  assert_eq "t08a no logout" "$(calls_count "$CALLS" "auth logout")" "0" "t08a: --check never deletes"
  assert_contains "t08a would switch" "$OUT" "Would switch active OpenCode credential" "t08a: reports would-switch"
  assert_eq "t08a active unchanged" "$(db_active_label "$DB")" "Other Workspace" "t08a: DB untouched"
  [[ -f "$CONFIG_JSON" ]] && fail "t08a: config written in check mode" || pass "t08a: no config written"

  # 8b: expected active + obsolete present → check reports would-remove only.
  setup_env
  standard_db
  export OPENCODE_OBSOLETE_AUTH_LABELS="Default"
  export OPENCODE_PRUNE_OBSOLETE_AUTH=1
  run_sync --check
  assert_eq "t08b check exit" "$RC" "2" "t08b: --check exits 2 on prune drift"
  assert_eq "t08b no logout" "$(calls_count "$CALLS" "auth logout")" "0" "t08b: --check never deletes"
  assert_contains "t08b would remove" "$OUT" "Would remove obsolete OpenCode credential 'Default'" "t08b: reports would-remove"
  assert_eq "t08b obsolete kept" "$(db_has_credential "$DB" opencode Default)" "yes" "t08b: obsolete retained"
}

# ---------------------------------------------------------------- t09
t09_model_missing_preserved_no_fallback() {
  setup_env
  standard_db
  sed -i '/glm-5.3/d' "$OPENCODE_MOCK_STATE/models.txt"
  mkdir -p "$(dirname "$CONFIG_JSON")"
  cat >"$CONFIG_JSON" <<'EOF'
{
  "$schema": "https://opencode.ai/config.json",
  "enabled_providers": ["opencode"],
  "model": "opencode/deepseek-v4.1-flash-free"
}
EOF
  run_sync
  assert_eq "t09 exit code" "$RC" "0" "t09: apply run exits 0"
  assert_contains "t09 reports missing" "$OUT" "is not currently available" "t09: missing model reported"
  assert_eq "t09 keeps working model" "$(jq -r '.model' "$CONFIG_JSON")" "opencode/deepseek-v4.1-flash-free" "t09: working model preserved"
  assert_not_contains "t09 no silent fallback" "$OUT" "glm-5.3-flash" "t09: no substituted model"
}

# ---------------------------------------------------------------- t10
t10_model_available_applied() {
  setup_env
  standard_db
  mkdir -p "$(dirname "$CONFIG_JSON")"
  cat >"$CONFIG_JSON" <<'EOF'
{
  "$schema": "https://opencode.ai/config.json",
  "enabled_providers": ["opencode"],
  "model": "opencode/deepseek-v4.1-flash-free"
}
EOF
  run_sync
  assert_eq "t10 model updated" "$(jq -r '.model' "$CONFIG_JSON")" "opencode/glm-5.3" "t10: configured model applied"
  assert_contains "t10 updated msg" "$OUT" "OpenCode config (opencode): updated" "t10: reports update"
}

# ---------------------------------------------------------------- t11
t11_switch_failure_no_prune() {
  setup_env
  make_db \
    "claude-agent:Claude Agent:1" \
    "opencode:discernible-oc-workspace:0" \
    "opencode:Other Workspace:1" \
    "opencode:Default:0" \
    "cursor:OAuth:0"
  export OPENCODE_OBSOLETE_AUTH_LABELS="Default"
  export OPENCODE_PRUNE_OBSOLETE_AUTH=1
  export MOCK_FAIL_SWITCH=1
  run_sync
  assert_eq "t11 exit code" "$RC" "0" "t11: switch failure is non-fatal"
  assert_contains "t11 warns" "$OUT" "opencode auth switch failed" "t11: failure reported"
  assert_eq "t11 no logout" "$(calls_count "$CALLS" "auth logout")" "0" "t11: no prune after failed switch"
  assert_eq "t11 active unchanged" "$(db_active_label "$DB")" "Other Workspace" "t11: active preserved"
  assert_eq "t11 obsolete kept" "$(db_has_credential "$DB" opencode Default)" "yes" "t11: obsolete retained"
}

# ---------------------------------------------------------------- t12
t12_cursor_mode_untouched() {
  setup_env
  standard_db
  run_sync cursor
  assert_eq "t12 exit code" "$RC" "0" "t12: cursor mode apply exits 0"
  assert_eq "t12 no opencode switch" "$(calls_count "$CALLS" "auth switch opencode")" "0" "t12: no opencode switching in cursor mode"
  assert_eq "t12 no logout" "$(calls_count "$CALLS" "auth logout")" "0" "t12: no logout in cursor mode"
  assert_contains "t12 cursor credential" "$OUT" "Cursor credential present" "t12: cursor credential verified"
  assert_eq "t12 cursor providers" "$(jq -r '.enabled_providers[0]' "$CONFIG_JSON")" "cursor" "t12: cursor provider allowlist"
  assert_eq "t12 opencode denied" "$(jq -r '.policies[0].effect' "$CONFIG_JSON")" "deny" "t12: opencode provider denied"
}

# ---------------------------------------------------------------- t13
t13_zed_no_duplicate_entries() {
  setup_env
  standard_db
  run_sync
  run_sync
  local zed="$T/config/zed/settings.json"
  assert_eq "t13 single entry" "$(jq '.agent_servers | length' "$zed")" "1" "t13: exactly one ACP entry"
  assert_eq "t13 command" "$(jq -r '.agent_servers.OpenCode.command' "$zed")" "$OPENCODE_BIN" "t13: ACP command correct"
}

# ---------------------------------------------------------------- t14
t14_status_readonly() {
  setup_env
  standard_db
  export OPENCODE_OBSOLETE_AUTH_LABELS="Default"
  run_sync --status
  assert_eq "t14 exit code" "$RC" "0" "t14: --status exits 0"
  assert_eq "t14 no switch" "$(calls_count "$CALLS" "auth switch")" "0" "t14: --status never switches"
  assert_eq "t14 no logout" "$(calls_count "$CALLS" "auth logout")" "0" "t14: --status never deletes"
  assert_contains "t14 shows expected" "$OUT" "Expected OpenCode credential: discernible-oc-workspace" "t14: shows expected label"
  assert_contains "t14 shows active" "$OUT" "Active OpenCode credential: discernible-oc-workspace" "t14: shows active label"
  assert_contains "t14 stored status" "$OUT" "stored + authenticated" "t14: verifies status"
}

# ---------------------------------------------------------------- t15
t15_no_label_configured_legacy_report() {
  setup_env
  standard_db
  unset OPENCODE_AUTH_LABEL
  run_sync
  assert_eq "t15 exit code" "$RC" "0" "t15: exits 0 without configured label"
  assert_eq "t15 no switch" "$(calls_count "$CALLS" "auth switch")" "0" "t15: nothing to switch to"
  assert_contains "t15 reports active" "$OUT" "Active OpenCode credential: discernible-oc-workspace" "t15: active reported"
}

# ---------------------------------------------------------------- t16
t16_auth_list_unavailable_report_only() {
  setup_env
  make_db \
    "claude-agent:Claude Agent:1" \
    "opencode:discernible-oc-workspace:0" \
    "opencode:Other Workspace:1" \
    "opencode:Default:0" \
    "cursor:OAuth:0"
  export OPENCODE_OBSOLETE_AUTH_LABELS="Default"
  export OPENCODE_PRUNE_OBSOLETE_AUTH=1
  export MOCK_FAIL_AUTH_LIST=1
  run_sync
  assert_eq "t16 exit code" "$RC" "0" "t16: unavailable auth list is non-fatal"
  assert_eq "t16 no switch" "$(calls_count "$CALLS" "auth switch")" "0" "t16: no blind switching"
  assert_eq "t16 no logout" "$(calls_count "$CALLS" "auth logout")" "0" "t16: no unverifiable prune"
  assert_contains "t16 warns" "$OUT" "Cannot verify authentication status" "t16: reports verification failure"
  assert_eq "t16 active kept" "$(db_active_label "$DB")" "Other Workspace" "t16: active preserved"
}

# ---------------------------------------------------------------- t17
t17_skills_source_registered() {
  # Default: ${INFRA_REPO}/skills is registered in the generated config.
  setup_env
  standard_db
  run_sync
  assert_eq "t17 exit code" "$RC" "0" "t17: apply run exits 0"
  assert_contains "t17 repo skills registered" "$(jq -c '.skills' "$CONFIG_JSON")" \
    "$REPO/.opencode/skills" "t17: default skills source is \${INFRA_REPO}/.opencode/skills"
  run_sync --check
  assert_eq "t17 check exit" "$RC" "0" "t17: skills entry causes no drift on re-run"

  # Override: OPENCODE_SKILLS_DIR replaces the default (like the other
  # OPENCODE_* overrides in this script).
  mkdir -p "$T/custom-skills"
  OPENCODE_SKILLS_DIR="$T/custom-skills" run_sync
  assert_eq "t17 override applied" "$(jq -r '.skills[0]' "$CONFIG_JSON")" \
    "$T/custom-skills" "t17: OPENCODE_SKILLS_DIR override registered"
  assert_not_contains "t17 override replaces default" "$(jq -c '.skills' "$CONFIG_JSON")" \
    "$REPO/.opencode/skills" "t17: override replaces the default source"

  # Missing dir: no skills key, run still succeeds.
  setup_env
  standard_db
  OPENCODE_SKILLS_DIR="$T/does-not-exist" run_sync
  assert_eq "t17 missing dir exit" "$RC" "0" "t17: missing skills dir is non-fatal"
  assert_eq "t17 missing dir omitted" "$(jq -r '.skills // "absent"' "$CONFIG_JSON")" \
    "absent" "t17: missing skills dir not registered"
}

# ---------------------------------------------------------------- run all
install_mock_cli
echo "Running sync-opencode-client-weekly.sh tests (root: $TMP_ROOT)"
echo

t01_expected_already_active
t02_stored_but_inactive_switches
t03_missing_expected_no_login_no_prune
t04_expected_needs_auth_keeps_working
t05_obsolete_cleanup_applies
t06_obsolete_cleanup_disabled_by_default
t07_never_delete_only_working_credential
t08_check_is_readonly
t09_model_missing_preserved_no_fallback
t10_model_available_applied
t11_switch_failure_no_prune
t12_cursor_mode_untouched
t13_zed_no_duplicate_entries
t14_status_readonly
t15_no_label_configured_legacy_report
t16_auth_list_unavailable_report_only
t17_skills_source_registered

echo
echo "Passed: $PASS  Failed: $FAIL"
if [[ "$FAIL" -gt 0 ]]; then
  printf 'Failed tests: %s\n' "${FAILED_NAMES[*]}"
  exit 1
fi
exit 0
