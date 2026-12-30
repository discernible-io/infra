# Infra

Host automation for AlmaLinux 10 servers that run rootless [Podman](https://podman.io/) stacks: TLS, firewalls, systemd timers, certificate install, and container liveness.

This git checkout is **scripts only**. **All host configuration goes in the sibling directory `../infra-app`** (usually `~/infra-app` when this repo is `~/infra`). Never commit that directory, and do not treat files in this repo as the settings for a machine.

That includes domains, ports, certificate lists, SAN maps, app-to-domain maps, monitor lists, firewall and port-forward choices, maintenance status, and scan output. The loader [infra-env-helper.sh](infra-env-helper.sh) only sources `../infra-app/infra-env-helper.sh`. Editing a markdown file here does not change what this host serves.

[infra-env-helper.md](infra-env-helper.md) and [docs/production-hosts.md](docs/production-hosts.md) are not configuration. The first is a set of bootstrap templates that `./bootstrap-infra-app.sh` can copy into `../infra-app`. The second is a fleet map for operators. Scripts do not read either file at runtime.

Container runtime secrets stay in each **`../<service>-app/`** tree (`secrets/secrets.env`, `env.local`) because Podman loads them with `--env-file`. Those are not host configuration and do not belong in `../infra-app` or in this repo.

A stock Hermes home (`~/.hermes`) is not a `*-app` container tree. Public Passport A2A and signed hooks still need a host TLS listener. Mark that home in `INFRA_APP_CERT_HOST_OWNED` so cert install leaves the PEMs readable by the deploy user, then run `./install-hermes-tls-ingress.sh`.

## Quick start (new host)

```bash
sudo dnf install -y jq podman git
git clone https://github.com/discernible-io/infra.git ~/infra
cd ~/infra
./bootstrap-infra-app.sh                 # creates ~/infra-app with an example profile
# or: ./bootstrap-infra-app.sh custom    # interactive domain/port/email
# Edit ~/infra-app/infra-env-helper.sh, then:
./bootstrap-infra-app.sh --with-app-dirs
# Fill secrets in each ~/<service>-app/secrets/secrets.env, then:
sudo ./setup-host-oneoff.sh you@example.com
```

`./bootstrap-infra-app.sh --status` shows the loaded profile. Most other scripts accept `help`.

Named profiles in [infra-env-helper.md](infra-env-helper.md) are copy-out templates only. After bootstrap, the profile that scripts load is `../infra-app/infra-env-helper.sh`.

## Layout

```text
~/infra/                 # this git checkout — shared scripts only
~/infra-app/             # host-local — do not commit
  infra-env-helper.sh    # domains, ports, INFRA_APP_DOMAINS, monitor list
  roditwallet.env        # optional NEAR RPC overrides for idcp-wallet.sh
  maintenance-status.md  # installed timers and hardening on this machine
  trivy-scan-results/    # scanner output
~/<service>-app/         # per-service runtime (certs, secrets.env, data)
```

`./bootstrap-infra-app.sh` creates `~/infra-app/`. The committed [infra-env-helper.sh](infra-env-helper.sh) is only a loader: it sources `~/infra-app/infra-env-helper.sh`. `./bootstrap-app-dir-layout.sh` creates the `*-app` secret placeholders from that profile.

Override paths with `INFRA_APP_DIR`, `INFRA_REPO`, `INFRA_USER`, or `INFRA_HOME` when needed.

## Script naming

Root scripts use **`action-object-result[-periodicity-or-role].sh`** (kebab-case):

| Part | Meaning | Examples |
|------|---------|----------|
| **action** | What the script does | `install`, `verify`, `renew`, `enable`, `scan` |
| **object** | What is acted on | `certs`, `monitoring-pods`, `server`, `containers` |
| **result** | Scope, target, or method | `to-apps`, `letsencrypt`, `liveness`, `apis` |
| **periodicity-or-role** | Cadence or role; omit for on-demand commands | `weekly`, `monthly`, `helper`, `oneoff` |

Shared helpers sourced by other scripts use the **`helper`** suffix. Merged entry points take a **subcommand**, for example `manage-monitoring-pods.sh install` or `renew-certs-all-monthly.sh certbot`.

## Scripts

Most scripts accept `help`. Longer notes and the host software baseline live in [docs/readme.md](docs/readme.md).

### Bootstrap and host setup

| Script | What it does |
|--------|----------------|
| `bootstrap-infra-app.sh` | Create `~/infra-app/`, install a host profile, optional `--with-app-dirs` / `--status` |
| `bootstrap-app-dir-layout.sh` | Create or repair `*-app/` trees (`certs/`, `secrets/`, …) from the profile |
| `setup-host-oneoff.sh` | One-shot bootstrap: rootless Podman, timers, eBPF packages, pod monitor, TLS, firewall, optional 443 redirect |
| `golive.sh` | Reboot-persistence bundle (monitor, weekly timers, uptime, firewall, container restarts) |
| `apply-health-recommendations.sh` | Rootless Podman + weekly maintenance timers + eBPF packages + status summary |
| `manage-ebpf-diagnostics.sh` | `install` \| `status` \| `sample [--seconds N]` \| `help` — BCC/bpftrace on-demand probes (no timer) |
| `infra-env-helper.sh` | Loader that sources `~/infra-app/infra-env-helper.sh` |
| `infra-env-helper-shared.sh` | Shared profile helpers sourced by the host profile |

### Containers and monitoring

| Script | What it does |
|--------|----------------|
| `restart-containers-apis.sh` | Restart API stacks in dependency order (infra → app → nginx) |
| `start` | Compatibility wrapper; runs `INFRA_SERVICE_STARTER` from the host profile |
| `start-monitoring-pod.sh` | Start Grafana/Loki monitoring pod (wrapper around `start-pod.sh`) |
| `start-pod.sh` | Start any Podman pod by name, or via `INFRA_POD_START` in the host profile |
| `manage-monitoring-pods.sh` | `install` \| `enable` \| `disable` \| `status` for Podman liveness monitoring |
| `monitor-pods-liveness-helper.sh` | Checker invoked by systemd (`INFRA_MONITOR_SERVICES`) |
| `infra-podman-helper.sh` | Shared Podman helpers sourced by other scripts |

### Certificates and TLS

| Script | What it does |
|--------|----------------|
| `generate-cert-letsencrypt.sh` | Issue a Let's Encrypt cert for a domain (optional SANs) |
| `renew-certs-all-monthly.sh` | `certbot` / `manual [email]` / `install-timer` (13d renew floor; wires OS `certbot-renew`) |
| `install-certs-to-apps.sh` | Copy live certs into application directories |
| `install-certs-on-renew-hook-helper.sh` | Certbot deploy hook (install + restart) |
| `verify-certs-in-apps-weekly.sh` | Validate cert files and permissions under app trees |
| `verify-cert-mount-permissions.sh` | Test Podman/nginx cert mount permissions |
| `prepare-httpd-for-certbot-helper.sh` | Shared httpd/DNS helpers (sourced, not run directly) |

### Security and firewall

| Script | What it does |
|--------|----------------|
| `harden-server-oneoff.sh` | Bootstrap SSH, fail2ban, auditd hardening |
| `apply-security-improvements-oneoff.sh` | SSH key cleanup + harden + firewall + optional API jail |
| `scrub-secrets-oneoff.sh` | Scrub leaked secrets from history/files; validate/fix `secrets.env` owner+mode (`dry-run` \| `apply`); never rewrites secrets content |
| `fix-audit-rules-oneoff.sh` | Repair audit watch rules when paths are missing |
| `configure-fail2ban-api-scan-jail-oneoff.sh` | `install [logpath]` \| `remove` for API-scan fail2ban jail |
| `configure-host-firewall-oneoff.sh` | Inbound TCP allowlist from the host profile |
| `configure-port-forwarding-oneoff.sh` | iptables REDIRECT (e.g. 443 → app port); optional permanent service |
| `infra-iptables-helper.sh` | Shared iptables helpers |
| `infra-port-forward-restore.sh` | Re-apply port forwards after boot (used by systemd) |

### Weekly / ongoing maintenance

| Script | What it does |
|--------|----------------|
| `manage-weekly-maintenance.sh` | `install` \| `enable` \| `disable` \| `status` for OS upgrade, cleanup, Trivy, monitoring-image, and OpenCode/Zed timers |
| `install-weekly-maintenance-timers.sh` | Legacy alias for weekly timer install |
| `upgrade-host-packages-weekly.sh` | Weekly `dnf upgrade` (`--check` / `--security-only` / `--reboot-if-needed`) |
| `cleanup-disk-space-weekly.sh` | Clean journals, caches, Podman prune, Trivy artifacts; shred shell history (root + UID≥1000; `WIPE_SHELL_HISTORY=0` skips) |
| `scan-containers-vulnerabilities-weekly.sh` | Trivy image/fs scans; reports under `~/infra-app/trivy-scan-results/` |
| `sync-opencode-client-weekly.sh` | Sync OpenCode + Zed ACP with idempotent auth reconciliation (switch only when needed, no unattended logins, opt-in obsolete-credential cleanup); `--mode opencode\|zed\|cursor` persists a weekly-safe mode switch; `--check` / `--status` |
| `host-uptime-prep.sh` | Hourly host health signals (`init`, `enable-permanent`, `status`, `report`) |
| `enable-rootless-podman-helper.sh` | Linger + `podman.socket` for rootless Podman |
| `enable-podman-boot-autostart.sh` | Podman autostart on reboot for `INFRA_USER` |

### Tools and wallet

| Script | What it does |
|--------|----------------|
| `idcp-wallet.sh` | RODiT / NEAR wallet CLI (see [docs/readme.md](docs/readme.md) and [docs/rpc-configuration.md](docs/rpc-configuration.md)) |
| `list-vault-secrets.sh` | List Vault secrets (`discernible` / `discernible-io`, or `VAULT_PROFILE`) |
| `vault_management.sh` | Interactive Vault secret put/get/delete/list (AppRole) |
| `vault.Dockerfile` | Dev Vault image helper |
| `signing-*.hcl` / `podman-policy.hcl` | Vault policy snippets used with the vault scripts |
| `configure-mc-nano-oneoff.sh` | Point Midnight Commander F4 at nano |
| `configure-mc-nano-editor-oneoff.sh` | Same MC/nano setup for a given username |
| `manage-mail-sender.sh` | `install` (sudo) \| `status` \| `send [--account NAME]` — Himalaya SMTP sender; accounts in `~/infra-app/mail/` |

## Documentation

| Document | Topic |
|----------|--------|
| [docs/readme.md](docs/readme.md) | Expanded script notes, RODiT usage, host software baseline |
| [docs/hardening.md](docs/hardening.md) | Server hardening notes |
| [docs/rpc-configuration.md](docs/rpc-configuration.md) | NEAR RPC for `idcp-wallet.sh` |
| [docs/maintenance-status-roadmap.md](docs/maintenance-status-roadmap.md) | Intended run cadence |
| [docs/maintenance-status.example.md](docs/maintenance-status.example.md) | Per-host status template (copy to `~/infra-app/`) |
| [infra-env-helper.md](infra-env-helper.md) | Bootstrap templates only; live profile is `../infra-app/infra-env-helper.sh` |
| [docs/production-hosts.md](docs/production-hosts.md) | Fleet map for operators; not read by scripts |
| [docs/migrate-infra-app.md](docs/migrate-infra-app.md) | Move host config into `~/infra-app/` |
| [CONTRIBUTING.md](CONTRIBUTING.md) | How to send changes |
| [SECURITY.md](SECURITY.md) | Vulnerability reports and what not to commit |

## License

This project is licensed under the [MIT License](LICENSE).

Archived VPN helpers in `archive/` call the `wg` command-line tool. They do not include [WireGuard](https://www.wireguard.com/) source. WireGuard is a registered trademark of Jason A. Donenfeld. Discernible-IO is not sponsored or endorsed by Jason A. Donenfeld.

<!-- discernible-io:product-links -->
---

[discernible.io](https://www.discernible.io/) · [Get a Passport](https://purchase.identyclaw.com) · [Verify HOLA](https://verify.identyclaw.com)
<!-- /discernible-io:product-links -->
