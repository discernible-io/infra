# Periodic maintenance runbook

How to run one full maintenance pass on a host, manually or on demand. The
weekly systemd timers (installed via `manage-weekly-maintenance.sh install`)
run the same five jobs automatically; this runbook is for forcing a pass now,
verifying a host, or onboarding.

All commands run from the repo checkout (`~/infra`). Every script sources
`infra-env-helper.sh` itself; host overrides live in `~/infra-app/infra-env-helper.sh`.

## The five jobs

| # | Job | Script | Privilege | Timer (Sun) |
|---|-----|--------|-----------|-------------|
| 1 | OS package upgrade | `upgrade-host-packages-weekly.sh` | **root** (`dnf`) | 02:00 |
| 2 | Disk cleanup | `cleanup-disk-space-weekly.sh` | **root** for full pass; `--user-space` runs without | 03:00 |
| 3 | Container/source vulnerability scan | `scan-containers-vulnerabilities-weekly.sh` | user | 04:30 |
| 4 | Monitoring image rebuild/redeploy | `update-monitoring-images-weekly.sh` | user (no-op when no monitoring stack on host) | 05:30 |
| 5 | OpenCode + Zed ACP client sync | `sync-opencode-client-weekly.sh` | user | 06:00 |

Jobs 3–5 run as the maintenance user (`User=` in their unit files, default
`INFRA_USER`); job 1 always needs root; job 2 mixes both (full pass is root,
`--user-space` mode covers Podman prune, caches, Cursor/Bun/Trivy retention).

## Running a pass

### 0. Check current state (no sudo)

```sh
./manage-weekly-maintenance.sh status
```

Note: which timers are active, whether install is complete, and whether the
reboot flag (`/var/lib/infra/reboot-required`, override
`INFRA_REBOOT_REQUIRED_FLAG`) is present.

### 1. User tranche (no sudo — the agent can run these)

```sh
./cleanup-disk-space-weekly.sh --user-space      # Podman prune, caches, retention
./scan-containers-vulnerabilities-weekly.sh      # Trivy; reports in ~/infra-app/trivy-scan-results/
./update-monitoring-images-weekly.sh             # skips host without ~/grafanaloki-app
./sync-opencode-client-weekly.sh                 # config + auth reconciliation
```

Run the scan before the cleanup if both are done back-to-back: the cleanup
prunes Trivy artifacts >28 days and the scan writes fresh reports.

### 2. Root tranche (hand to the user as exact commands)

```sh
sudo ./manage-weekly-maintenance.sh install      # only when status says not fully installed
sudo ./cleanup-disk-space-weekly.sh              # journal, /var/log, dnf, kernels, /var/cache
sudo systemctl start --no-block upgrade-host-packages-weekly.service   # only to force job 1 now
```

`cleanup-disk-space-weekly.sh` is sudo-safe as-is: it resolves paths via
`INFRA_HOME`/`INFRA_USER` (never `$HOME`, which is `/root` under sudo) and
invokes rootless podman via `runuser`.

### 3. Verify

```sh
./manage-weekly-maintenance.sh status
```

Expect all five timers active and, after a forced run, fresh outputs:

- Trivy reports: `~/infra-app/trivy-scan-results/trivy-{scan-report,fs,summary}-*.txt`
- Job run logs: `~/infra-app/<job>/runs.log` (sync, monitoring update)

### 4. Reboot flag

If `status` shows the reboot flag present, a pending kernel/ABI change is
awaiting a reboot. Confirm and schedule:

```sh
sudo needs-restarting -r
sudo reboot    # at a convenient time; kills sessions and background jobs
```

## Reports and triage

- **Trivy findings**: HIGH/CRITICAL per image; fixes usually mean rebuilding
  the affected image on a fresher base (upstream repo), not a host action.
- **Timer never fired / service "never" run**: check
  `systemctl list-timers '*-weekly.timer'` and
  `journalctl -u <service> --since=-7d` (needs a sudo-capable user).
- Per-host installed automation state belongs in `~/infra-app/maintenance-status.md`
  (template: [maintenance-status.example.md](./maintenance-status.example.md)),
  not in this repo.
