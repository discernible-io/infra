# OpenCode + Zed sync — handover

Last updated: 2026-12-13 (UTC)
Host: `dedalo43`
Repo: `/home/dedalo43/infra`
Host profile: `/home/dedalo43/infra-app/infra-env-helper.sh`

This document is the recovery point if the current agent session or model
connection is lost. It describes what is implemented, what is tested, what is
still pending, and how to switch modes safely.

## Goal

Keep the global OpenCode config and Zed ACP entry aligned with this host, while
preventing accidental drift to Cursor or other providers. The setup also supports
a persisted switch between:

- **opencode / zed mode** — use the OpenCode account/subscription; Cursor is
  blocked; Zed launches OpenCode ACP.
- **cursor mode** — configure OpenCode for Cursor models only; keep the Cursor
  credential stored; remove the managed OpenCode ACP entry from Zed so the Cursor
  app is used directly.

The weekly maintenance timer is mode-aware: it enforces whichever mode is saved,
instead of forcing Cursor off every week. Authentication is handled as a
deliberate, idempotent reconciliation step (see below).

## Current state (2026-12-13)

- Persisted mode: `opencode`
  - State file: `~/infra-app/opencode-sync/mode`
- Active OpenCode credential: OAuth label `discernible-oc-workspace`
  (verified via `opencode auth export` metadata that this credential is bound
  to the Discernible OpenCode Console workspace; credential labels are not
  workspace IDs)
- Stored OpenCode credentials: `discernible-oc-workspace` (active),
  `Default` (inactive; the deleted Console workspace's leftover),
  `OpenCode 2` / `OpenCode 3` (API keys), `OpenCode` (API key, needs_auth)
- Stored Cursor credentials: 1 (retained intentionally for switching)
- `opencode models` exposes 49 models including `opencode/glm-5.3` and
  `opencode/glm-5.3-flash` (GLM 5.3 became available after the 2026-12-12
  catalogue freeze). The pinned default is now `opencode/glm-5.3`.
- Actual `~/.config/opencode/opencode.json` now has:
  - `enabled_providers: ["opencode"]`
  - model `opencode/glm-5.3`
  - Cursor plugin disabled
  - Cursor provider/plugin/integration policies denied
- Actual `~/.config/zed/settings.json` has only the OpenCode ACP server.
- `sync-opencode-client-weekly.sh --check` reports **no drift**.
- Weekly sync timer is **installed, enabled, and active**:
  - `sync-opencode-client-weekly.timer`
  - `sync-opencode-client-weekly.service`
  - Next run: Sunday 06:00 with up to 15 minutes random delay.

## Files changed / added

Modified:

- `README.md`
- `docs/maintenance-status-roadmap.md`
- `docs/readme.md`
- `infra-env-helper-shared.sh`
- `infra-env-helper.md`
- `manage-weekly-maintenance.sh`

Added:

- `docs/opencode-sync-handover.md` (this document)
- `sync-opencode-client-weekly.sh`
- `sync-opencode-client-weekly.service`
- `sync-opencode-client-weekly.timer`
- `templates/opencode/opencode.json`
- `templates/opencode/package.json`
- `templates/opencode/cursor.opencode.json`
- `templates/opencode/cursor.package.json`

Host-only change (not in git):

- `~/infra-app/infra-env-helper.sh` now sets:
  - `OPENCODE_DEFAULT_MODEL=opencode/glm-5.3`
  - `OPENCODE_AUTH_LABEL=discernible-oc-workspace`
  - `OPENCODE_OBSOLETE_AUTH_LABELS=Default`
  - `OPENCODE_PRUNE_OBSOLETE_AUTH=0` (opt-in; see below)
  - `OPENCODE_ENABLED_PROVIDERS=opencode`
  - `CURSOR_DEFAULT_MODEL=` (empty by default)

No git commit has been made.

## Mode switch

Apply and persist OpenCode mode:

```bash
cd /home/dedalo43/infra
OPENCODE_UPGRADE=0 ./sync-opencode-client-weekly.sh --mode opencode
# aliases: --mode zed, opencode, zed
```

Apply and persist Cursor mode:

```bash
cd /home/dedalo43/infra
OPENCODE_UPGRADE=0 ./sync-opencode-client-weekly.sh --mode cursor
# or: ./sync-opencode-client-weekly.sh cursor
```

Show current state:

```bash
./sync-opencode-client-weekly.sh --status
```

Check for drift without changing files:

```bash
OPENCODE_UPGRADE=0 ./sync-opencode-client-weekly.sh --check
```

`--mode` cannot be combined with `--check`. For a dry run of a different mode,
set `OPENCODE_CLIENT_MODE=cursor` or `OPENCODE_CLIENT_MODE=opencode` in the
environment and use `--check`.

## What each mode does

### opencode (alias: zed)

- Template: `templates/opencode/opencode.json`
- Package template: `templates/opencode/package.json` (empty dependencies)
- Provider allowlist: `["opencode"]`
- Cursor provider/plugin/integration denied
- Pinned model from `OPENCODE_DEFAULT_MODEL`
- Zed: ensures `agent_servers.OpenCode` points at `opencode --print-logs acp`
- Zed: removes `agent_servers.Cursor` / `cursor` by default
- Cursor credential stays stored but inactive

### cursor

- Template: `templates/opencode/cursor.opencode.json`
- Package template: `templates/opencode/cursor.package.json`
- Provider allowlist: `["cursor"]`
- OpenCode provider denied
- Plugin: `cursor-opencode-provider/plugin/opencode2`
- Optional model from `CURSOR_DEFAULT_MODEL` (must be `cursor/*`)
- Zed: removes the managed `agent_servers.OpenCode` entry; use the Cursor app
- Cursor credential is retained

## Authentication reconciliation (added 2026-12-13)

`sync-opencode-client-weekly.sh` treats authentication as a deliberate,
idempotent reconciliation step that is safe for unattended weekly runs.

Verified CLI capabilities (opencode v2.5.1, checked 2026-12-13):

- `opencode auth list --format json` — lists credentials per integration with a
  `status` field (e.g. `needs_auth`); it does **not** mark which credential is
  active.
- The *active* credential only lives in the OpenCode DB
  (`~/.local/share/opencode/opencode.db`, table `credential`, column `active`);
  the script reads it with `python3` + `sqlite3` in read-only URI mode.
- `opencode auth switch opencode <label>` — non-interactive when both arguments
  are given (stdin closed); a switch to the already-active credential is a
  verified no-op (no DB change); exit 1 + `Credential not found` when missing.
- `opencode auth logout opencode <label>` — non-interactive with both arguments;
  removes the stored credential; exit 1 when missing.
- `opencode auth export` prints secrets — deliberately **not** used by the
  script.
- The database is never modified directly; only supported CLI commands are used.

Decision logic (opencode mode):

1. Expected credential (`OPENCODE_AUTH_LABEL`) not stored → actionable warning
   (`opencode auth login`, interactive, never attempted by the script); the
   current active credential is kept untouched; nothing is pruned.
2. Neither DB nor CLI readable → warning only, nothing changed.
3. DB readable but CLI unavailable → existence + active state reported,
   authentication status marked unverified; no switching (never switch to an
   unverifiable credential).
4. Expected credential stored but `needs_auth` → warning; the script refuses to
   switch away from a working credential; nothing pruned.
5. Expected credential stored + authenticated → switch only when another
   credential is active, verify the switch in the DB, then optionally prune.

Obsolete credential cleanup (opt-in):

- Enabled only when `OPENCODE_OBSOLETE_AUTH_LABELS` is non-empty **and**
  `OPENCODE_PRUNE_OBSOLETE_AUTH=1` (host profile keeps it `0`).
- Only exact labels within the `opencode` integration are considered — Cursor
  and Claude Agent credentials are never matched or touched; unlisted API-key
  credentials are preserved.
- Never removes the expected label, the currently active credential, or the
  last stored OpenCode credential.
- Runs only after the replacement credential is verified authenticated AND
  active (including after an in-run switch).
- Uses `opencode auth logout opencode <label>` and verifies removal by re-reading
  `auth list`. Removing a credential affects the local stored credential only —
  OpenCode Console workspaces and balances are not affected.

Other guarantees:

- `--check` is strictly read-only: it reports would-switch / would-remove as
  drift (exit 2) without switching, deleting, or writing files.
- `--status` is read-only and shows the expected label, the active credential,
  and the expected credential's authentication status.
- Model handling: if the configured model is missing from `opencode models`,
  the run reports it and keeps the existing `model` key of the live config
  instead of removing it (no silent substitution, no overwrite of a working
  configuration).
- Every CLI call runs with stdin closed and a `timeout` guard
  (`OPENCODE_CLI_TIMEOUT`, default 60s) so an unattended run can never hang on
  a prompt.

## Tests

`tests/test-sync-opencode-client.sh` (added 2026-12-13) runs against a mock
OpenCode CLI and temporary directories — no real config, credentials, or DB are
touched. The mock keeps state in a temp SQLite DB with the same `credential`
schema, so the script's read-back verification is exercised end to end; every
CLI invocation is logged and asserted.

16 scenarios / 84 assertions, all passing. Every scenario also enforces a global
invariant: no run may ever attempt an interactive `auth login` (asserted against
the mock CLI's call log after every invocation), so an unattended weekly run
cannot trigger a login prompt.

1. Correct workspace already active → no switch, no logout, model applied,
   second `--check` reports no drift.
2. Correct workspace stored but another credential active → switched via the
   CLI, DB verified, no repeated switch on the second run.
3. Expected credential missing → actionable warning, no unattended login,
   active credential preserved, obsolete label not pruned.
4. Expected credential needs re-authentication → refuses to switch away from a
   working credential, nothing pruned.
5. Opt-in obsolete cleanup (`OPENCODE_PRUNE_OBSOLETE_AUTH=1`) → removes exactly
   the configured label via `auth logout`, preserves Cursor + unrelated API
   keys + Claude Agent, no repeated logout.
6. Cleanup disabled by default → nothing removed, disabled state reported.
7. Never deletes the only working credential (missing expected, or needs_auth
   expected while the obsolete label is the active one).
8. `--check` is read-only: reports would-switch / would-remove, exits 2, DB and
   files untouched.
9. Model unavailable → reported, existing model preserved, no fallback.
10. Model available → applied.
11. Switch failure (mocked) → non-fatal warning, no pruning, state preserved.
12. Cursor mode → no opencode switching/pruning, cursor credential verified,
    cursor template applied.
13. Zed ACP idempotency → exactly one `agent_servers.OpenCode` entry after
    repeated runs.
14. `--status` read-only, shows expected + active + status.
15. No `OPENCODE_AUTH_LABEL` configured → legacy report-only behavior.
16. `opencode auth list` unavailable → report-only, no blind switching.

Real-world confirmation: the 2026-12-13 06:10 UTC timer run completed unattended
(`Type=oneshot`, "Deactivated successfully") with no prompt and no auth attempt.

Run: `./tests/test-sync-opencode-client.sh`

## Tests already performed (2026-12-12, superseded section kept for context)

All syntax and JSON checks passed:

```bash
bash -n sync-opencode-client-weekly.sh
bash -n manage-weekly-maintenance.sh
jq -e . templates/opencode/*.json
```

Temporary-directory tests (no real config touched):

- OpenCode mode apply + second `--check`: passed, no drift.
- Cursor mode apply + second `--check`: passed, no drift.
- Cursor mode installed `cursor-opencode-provider` into the temporary config
  directory and generated the expected v2 plugin entry.
- Zed file was not created in the temporary cursor-mode test because none existed.

Real-config test:

- Ran `--mode opencode` with `OPENCODE_UPGRADE=0`; config updated.
- Ran `--check`; returned `0`, “No drift detected”.
- Ran `--status`; reported mode `opencode`, active credential `Default`,
  1 stored Cursor credential, Zed ACP enabled.

Actual Cursor mode was **not** applied to the live config, to avoid disrupting the
active OpenCode session. It was validated in the temporary directory.

## Weekly timer installed (2026-12-12)

Installed with:

```bash
cd /home/dedalo43/infra
sudo ./manage-weekly-maintenance.sh install
```

Verified:

```bash
./manage-weekly-maintenance.sh status
systemctl list-timers sync-opencode-client-weekly.timer --no-pager
systemctl cat sync-opencode-client-weekly.service
```

Result: timer `enabled` and `active`; five weekly timers listed; installed
service has no XDG/DBus requirements. The service itself has not run yet.

Optional one-shot service test:

```bash
sudo systemctl start sync-opencode-client-weekly.service
journalctl -u sync-opencode-client-weekly.service --no-pager -n 80
```

The service runs with `OPENCODE_UPGRADE=1`, so it may upgrade the OpenCode binary.

## Caveats / decisions

- `enabled_providers` is a deprecated but still supported allowlist. It is used
  because it is the clearest way to block “Cursor or whatever”.
- Strict `["opencode"]` also blocks the mock `test` provider in
  `~/CodeBigornia/opencode.json`. If that project needs it, set:
  `OPENCODE_ENABLED_PROVIDERS="opencode test"` in the host profile.
- Cursor mode uses the v2 plugin entry:
  `cursor-opencode-provider/plugin/opencode2`.
  The package dependency is currently `latest`.
- GLM 5.3 is now available in the OpenCode account catalogue
  (`opencode/glm-5.3`, `opencode/glm-5.3-flash`); the pinned default is
  `opencode/glm-5.3` (2026-12-13, resolved after the interactive
  `discernible-oc-workspace` login).
- The `Default` credential (leftover of the deleted Console workspace) is
  configured as obsolete in the host profile, but cleanup is opt-in
  (`OPENCODE_PRUNE_OBSOLETE_AUTH=0`); enabling it removes the local stored
  credential only — Console workspaces and balances are unaffected.
- The `OpenCode` API-key credential (`needs_auth`) and the other API keys are
  unrelated credentials and are deliberately preserved by the reconciliation.
- The Cursor weekly quota may be exhausted independently of this setup.
- The mode file is mode `0600`, owned by `dedalo43`.
- The weekly sync reads the OpenCode DB read-only via `python3` + `sqlite3` to
  detect the active OpenCode credential; `opencode auth list --format json`
  provides the authentication statuses. If either lookup fails, it warns and
  continues without switching or pruning.
- Tests live in `tests/test-sync-opencode-client.sh` (mock OpenCode CLI +
  temporary directories; safe to run anywhere).

## Rollback

Return to OpenCode mode:

```bash
cd /home/dedalo43/infra
OPENCODE_UPGRADE=0 ./sync-opencode-client-weekly.sh --mode opencode
```

Disable the weekly sync without uninstalling other timers:

```bash
sudo systemctl disable --now sync-opencode-client-weekly.timer
```

Revert repo changes (if desired, before committing):

```bash
cd /home/dedalo43/infra
git checkout -- README.md docs/maintenance-status-roadmap.md docs/readme.md \
  infra-env-helper-shared.sh infra-env-helper.md manage-weekly-maintenance.sh
rm -f sync-opencode-client-weekly.sh \
  sync-opencode-client-weekly.service \
  sync-opencode-client-weekly.timer \
  tests/test-sync-opencode-client.sh
rm -rf templates/opencode
```

Restore the previous OpenCode config manually if needed. The current generated
config and Zed settings are intentionally small and can be edited directly.

## Next steps checklist

- [x] Review the diff (`git diff` plus untracked files).
- [x] Run `sudo ./manage-weekly-maintenance.sh install`.
- [x] Verify timer and service are installed/enabled.
- [x] Add idempotent authentication reconciliation + test suite
      (`tests/test-sync-opencode-client.sh`, 2026-12-13).
- [x] Pin `OPENCODE_DEFAULT_MODEL=opencode/glm-5.3` and
      `OPENCODE_AUTH_LABEL=discernible-oc-workspace` in the host profile;
      `--check` reports no drift.
- [ ] Optionally start the service once and check the journal.
- [ ] Decide whether to commit the changes.
- [ ] Optionally enable `OPENCODE_PRUNE_OBSOLETE_AUTH=1` once comfortable with
      the reconciliation, to let a weekly run retire the obsolete `Default`
      credential.
- [ ] Optionally test a real switch to `cursor` mode when no important OpenCode
      session is running, then switch back to `opencode`.
