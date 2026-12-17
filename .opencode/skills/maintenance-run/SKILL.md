---
name: Maintenance Run
description: Run or verify the periodic maintenance pass for this infra repo (5 weekly jobs split into sudo and non-sudo tranches, plus verification and reboot-flag handling)
---

Run one periodic maintenance pass on this host. The canonical procedure is
`docs/maintenance-runbook.md` in the repo root — read it first; the essentials:

## Jobs and tranche split

| Job | Script | Privilege |
| --- | --- | --- |
| OS package upgrade | `upgrade-host-packages-weekly.sh` | root only |
| Disk cleanup | `cleanup-disk-space-weekly.sh` | root full / `--user-space` without |
| Trivy vuln scan | `scan-containers-vulnerabilities-weekly.sh` | user |
| Monitoring images | `update-monitoring-images-weekly.sh` | user (no-op without monitoring stack) |
| OpenCode/Zed sync | `sync-opencode-client-weekly.sh` | user |

## Workflow

1. `./manage-weekly-maintenance.sh status` — establish state (timers, install
   completeness, reboot flag) and report it to the user.
2. Run the **user tranche** yourself from the repo root:
   - `./cleanup-disk-space-weekly.sh --user-space`
   - `./scan-containers-vulnerabilities-weekly.sh`
   - `./update-monitoring-images-weekly.sh`
   - `./sync-opencode-client-weekly.sh`
3. Hand the **sudo tranche** to the user as exact copy-paste commands — do not
   run sudo yourself unless explicitly delegated:
   - `sudo ./manage-weekly-maintenance.sh install` (only when status says not fully installed)
   - `sudo ./cleanup-disk-space-weekly.sh`
   - optionally `sudo systemctl start --no-block upgrade-host-packages-weekly.service`
4. Verify with `./manage-weekly-maintenance.sh status` and summarize **every
   job's outcome — including the ones assigned to the other tranche**. A job
   you did not run must still appear in the summary with its owner, or it
   silently disappears.
5. If the reboot flag is present (`/var/lib/infra/reboot-required`), recommend
   `sudo needs-restarting -r` and a reboot at the user's convenience (it kills
   sessions/background jobs).

## Notes

- All commands run from the repo checkout (`~/infra`); scripts self-source
  `infra-env-helper.sh`, host overrides live in `~/infra-app/infra-env-helper.sh`.
- Trivy reports land in `~/infra-app/trivy-scan-results/` with 28-day retention;
  image findings usually need an upstream image rebuild, not host action.
- Run the Trivy scan before cleanup when doing both: cleanup prunes old scan artifacts.
