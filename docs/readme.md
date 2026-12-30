# Script catalog and host baseline

Shared scripts for AlmaLinux 10 hosts that run rootless Podman stacks. Host paths and domains live in the sibling **`~/infra-app/`** directory (never commit). The committed `infra-env-helper.sh` only loads that profile.

Install a profile with **`./bootstrap-infra-app.sh <profile>`** (see [infra-env-helper.md](../infra-env-helper.md)), then **`sudo ./setup-host-oneoff.sh`**. Fleet migration notes: [migrate-infra-app.md](./migrate-infra-app.md).

## Prerequisites

```bash
sudo dnf install -y jq podman
```

Certificate, HTTP, and firewall workflows also need the packages listed under **Standard development host software** below.

## Related documentation

| Document | Topic |
|----------|--------|
| [../README.md](../README.md) | Project overview, license, quick start |
| [hardening.md](./hardening.md) | Server SSH hardening |
| [rpc-configuration.md](./rpc-configuration.md) | RPC endpoints for `idcp-wallet.sh` |
| [maintenance-runbook.md](./maintenance-runbook.md) | Running one full maintenance pass (job/tranche split, verification, reboot flag) |
| [maintenance-status-roadmap.md](./maintenance-status-roadmap.md) | Maintenance planning (shared scripts; host state in `~/infra-app/maintenance-status.md`) |
| [maintenance-status.example.md](./maintenance-status.example.md) | Per-host installed automation template (copy to `~/infra-app/`) |
| [production-hosts.md](./production-hosts.md) | Reference fleet domain and port map |

## Standard development host software

Baseline packages on an AlmaLinux 10 development host (representative `dnf` names).

`sudo ./setup-host-oneoff.sh` auto-installs the interactive baseline
(`mc`, `btop`, `ncdu`, `ripgrep`, `nano`, `vim-enhanced`, `git`, `jq`,
`bind-utils`, `dnf-plugins-core`, `tmux`) via
`configure-baseline-tools-oneoff.sh`, and **starship** via
`configure-starship-oneoff.sh`. The rest of this list is still manual.

### Web server
- `httpd`, `mod_ssl`, `mod_http2`, `mod_lua`

### TLS / certificates
- `certbot`, `python3-certbot`, `python3-certbot-apache`

### Containers
- `podman`, `containers-common`, `aardvark-dns`, `netavark`

### Security
- `fail2ban`, `firewalld`, `openssh-server`

### Mail
- `exim`

### Dev tools
- `git`, `gcc`, `make`, `vim-enhanced`, `ripgrep`

### Monitoring / admin
- `btop`, `mc`, `ncdu`, `jq`, `bind-utils`
- `bcc-tools`, `bpftrace` — on-demand eBPF latency/I/O probes (`manage-ebpf-diagnostics.sh`; no timer)

### Node (OS packages)
- NodeSource `nodejs` **22.23.4** (matches `docs` cicd/coding pin; Node 20 has no CVE-2026-111497 fix)
- Migrate an existing Node 20 host: `~/infra/migrate-host-nodejs-22-oneoff.sh` (interactive sudo)

### Python (OS packages)
- `python3` plus assorted `python3-*` libraries (e.g. for Certbot, DNF, firewalld, and other system tools)

### Editors
- `vim-enhanced`, `nano`
- **MC + nano:** F4 needs `editor=/usr/bin/nano` and `use_internal_edit=false` in `~/.config/mc/ini` (not `EDITOR` alone). Run `./configure-mc-nano-oneoff.sh` while mc is closed.

### Repositories
- `epel-release` enabled

## Script naming

Root scripts use **`action-object-result[-periodicity-or-role].sh`** (kebab-case):

| Part | Meaning | Examples |
|------|---------|----------|
| **action** | Verb: what the script does | `install`, `verify`, `renew`, `enable`, `scan` |
| **object** | What is acted on | `certs`, `monitoring-pods`, `server`, `containers` |
| **result** | Scope, target, or method | `to-apps`, `letsencrypt`, `liveness`, `apis` |
| **periodicity-or-role** | Recommended calendar cadence or operational role; omit for normal on-demand commands | `daily`, `weekly`, `monthly`, `helper`, `oneoff` |

Shared helpers sourced by other scripts use the **`helper`** suffix (for example `prepare-httpd-for-certbot-helper.sh`).

Scripts that used to be separate entry points are merged with a **subcommand** as the result, for example `manage-monitoring-pods.sh install` or `renew-certs-all-monthly.sh certbot`.

## Scripts overview

### Core services
- **`idcp-wallet.sh`** — RODiT wallet management (see usage below)
- **`list-vault-secrets.sh`** — List Vault secrets (`discernible` or `discernible-io` profile, or `VAULT_PROFILE`)
- **`vault_management.sh`** — Interactive Vault secret management (AppRole; needs `VAULT_ROLE_ID` / `VAULT_SECRET_ID`)
- **`vault.Dockerfile`**, **`signing-*.hcl`**, **`podman-policy.hcl`** — Vault image/policy helpers
- **`restart-containers-apis.sh`** — Restart all API containers in correct order
- **`start`** — Compatibility wrapper; runs `INFRA_SERVICE_STARTER` from the host profile

### Container monitoring
- **`manage-monitoring-pods.sh`** — `install` | `enable` | `disable` | `status` for Podman liveness monitoring
- **`start-monitoring-pod.sh`** — Start `monitoring-pod` (Grafana/Loki); full deploy only if pod missing
- **`start-pod.sh`** — Generic pod start / optional deploy (`<pod> <probe> [deploy…]`, or `INFRA_POD_START` lookup)
- **`monitor-pods-liveness-helper.sh`** — Checker invoked by systemd (services from `INFRA_MONITOR_SERVICES`)
- **`monitor-pods-liveness.service`** / **`monitor-pods-liveness.timer`** — Systemd units (installed by `manage-monitoring-pods.sh install`)

### Security and certificates
- **`generate-cert-letsencrypt.sh`** — Issue a Let's Encrypt certificate for a domain (optional SANs via `INFRA_CERT_SAN_DOMAINS`)
- **`renew-certs-all-monthly.sh`** — `certbot` / `manual [email]` / `install-timer` (13d renew floor; wires OS `certbot-renew`)
- **`install-certs-to-apps.sh`** — Copy live certs into application directories
- **`install-hermes-tls-ingress.sh`** — systemd user TLS proxy for a stock Hermes home (`install` \| `start` \| `restart` \| `status`)
- **`install-certs-on-renew-hook-helper.sh`** — Certbot deploy hook (install + restart)
- **`verify-certs-in-apps-weekly.sh`** — Validate cert files and permissions under app trees
- **`verify-cert-mount-permissions.sh`** — Test Podman/nginx cert mount permissions
- **`prepare-httpd-for-certbot-helper.sh`** — Shared httpd lifecycle (sourced, not run directly)
- **`scan-containers-vulnerabilities-weekly.sh`** — Trivy: local/registry images, optional `trivy fs` on `*-idc` repos, SBOM diff (`--pull-missing`, `--fail-on-findings`); reports under `~/infra-app/trivy-scan-results/`
- **`scan-containers-vulnerabilities-weekly.{service,timer}`** — Weekly Trivy timer (install via `manage-weekly-maintenance.sh install`)
- **`harden-server-oneoff.sh`** — Bootstrap SSH, fail2ban, auditd hardening
- **`apply-security-improvements-oneoff.sh`** — SSH keys cleanup + harden + firewall + optional API fail2ban jail
- **`scrub-secrets-oneoff.sh`** — Scrub leaked secret values from shell history/other text files; validate (and on `apply`, fix) `secrets.env` ownership/mode (`0644`, owner `INFRA_USER`); never rewrites secrets content
- **`fix-audit-rules-oneoff.sh`** — Repair audit watch rules when secrets paths are missing
- **`configure-fail2ban-api-scan-jail-oneoff.sh`** — `install [logpath]` | `remove` for API-scan fail2ban jail

### System maintenance
- **`bootstrap-infra-app.sh`** — Create `~/infra-app/`, host profile, `maintenance-status.md` template
- **`bootstrap-app-dir-layout.sh`** — Create or repair `*-app/` directory trees
- **`golive.sh`** — Reboot-persistence bundle: pod monitor, weekly timers, host-uptime, firewall, container restarts (no SSH hardening or cert issue)
- **`apply-health-recommendations.sh`** — Rootless Podman + weekly maintenance timers + eBPF packages + status summary
- **`manage-ebpf-diagnostics.sh`** — `install` | `status` | `sample [--seconds N]` | `help` — BCC/bpftrace packages for on-demand host latency/I/O probes (no systemd timer)
- **`manage-weekly-maintenance.sh`** — `install` | `enable` | `disable` | `status` for OS upgrade + cleanup + Trivy + monitoring-image weekly timers
- **`install-weekly-maintenance-timers.sh`** — Legacy alias for weekly timer install
- **`upgrade-host-packages-weekly.sh`** — Weekly `dnf upgrade` (Sun 02:00 timer); `--check` / `--security-only` / `--reboot-if-needed`
- **`upgrade-host-packages-weekly.{service,timer}`** — Units installed by `manage-weekly-maintenance.sh install`
- **`update-monitoring-images-weekly.sh`** — Weekly Grafana/Loki rebuild/redeploy when images ≥ 3 days old (Sun 05:30); `--check` / `--force`
- **`update-monitoring-images-weekly.{service,timer}`** — Units installed by `manage-weekly-maintenance.sh install`
- **`sync-opencode-client-weekly.sh`** — Idempotent OpenCode global config + Zed `agent_servers.OpenCode` (`opencode acp`); `--mode opencode|zed|cursor` persists a weekly-safe switch (opencode denies Cursor; cursor uses Cursor-only provider and disables the managed Zed ACP entry); idempotent auth reconciliation (verify configured credential, switch only when needed, never log in unattended, opt-in obsolete-credential cleanup via `OPENCODE_OBSOLETE_AUTH_LABELS` + `OPENCODE_PRUNE_OBSOLETE_AUTH`); `--check` / `--status`
- **`test-sync-opencode-client.sh`** — Mock-CLI test suite for the sync script (temp dirs + SQLite credential DB; 16 scenarios)
- **`templates/`** — Canonical opencode/cursor `opencode.json` and `package.json` files synced into `~/.config/opencode/`
- **`cleanup-disk-space-weekly.sh`** — Clean journal logs, syslog, Podman cache, Hermes memory backups, and shred shell history for root + UID≥1000 (Sun 03:00 timer; `WIPE_SHELL_HISTORY=0` to skip)
- **`host-uptime-prep.sh`** — Hourly host health signals (`init`, `enable-permanent`, `status`, `report`)
- **`enable-rootless-podman-helper.sh`** — Linger + `podman.socket` for rootless Podman
- **`enable-podman-boot-autostart.sh`** — Podman autostart on reboot for `INFRA_USER`
- **`configure-port-forwarding-oneoff.sh`** — iptables 443→`INFRA_PORT_FORWARD_DEST` REDIRECT (service name or port)
- **`configure-host-firewall-oneoff.sh`** — inbound TCP allowlist from `~/infra-app/infra-env-helper.sh`
- **`setup-host-oneoff.sh`** — One-shot bootstrap: rootless Podman, weekly timers, eBPF diagnostics packages, pod monitor, app dirs, TLS, firewall, optional 443 redirect
- **`manage-mail-sender.sh`** — Himalaya SMTP sender: `sudo ./manage-mail-sender.sh install`, then `status` or `send --to ADDR --subject TEXT [--body TEXT] [--account NAME]`. Add `--html` or `--html-file FILE` to send HTML with local images embedded. Accounts live in `~/infra-app/mail/smtp.env` with passwords in `smtp-password.<account>` (see [mail-sender.env.example](mail-sender.env.example)). It does not hook host-uptime or fail2ban.

## RODiT wallet usage

```bash
./idcp-wallet.sh                                    # List available accounts
./idcp-wallet.sh <accountID>                        # Show RODiT IDs and balance
./idcp-wallet.sh <accountID> keys                   # Display account keys
./idcp-wallet.sh <accountID> <roditId>              # Display specific RODiT
./idcp-wallet.sh <fundingID> <newID> init           # Initialize account (0.01 NEAR)
./idcp-wallet.sh <originID> <destID> <roditId>      # Transfer RODiT
./idcp-wallet.sh gennearaccount                     # Generate new account
```

New accounts require 0.01 NEAR to initialize. For testnet: https://wallet.testnet.near.org/

RPC endpoint selection: [rpc-configuration.md](./rpc-configuration.md).
