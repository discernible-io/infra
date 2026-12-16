#!/usr/bin/env bash
# Install the interactive host tooling baseline (mc, btop, ripgrep, …).
#
# Complements the "Standard development host software" list in docs/readme.md
# that no other script installs: mc, btop, ncdu, ripgrep, nano, vim-enhanced,
# git, jq, bind-utils, dnf-plugins-core, tmux. dnf is idempotent, so re-runs
# are cheap no-ops. btop/ripgrep come from EPEL (enabled here, same as the
# certbot/fail2ban installers).
#
# Usage: sudo ./configure-baseline-tools-oneoff.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ "${EUID}" -ne 0 ]]; then
  exec sudo bash "$0" "$@"
fi

echo "== Interactive host tooling baseline =="
# EPEL first: btop and ripgrep are not in the AlmaLinux base repos.
dnf install -y epel-release || true

dnf install -y \
  mc \
  btop \
  ncdu \
  ripgrep \
  nano \
  vim-enhanced \
  git \
  jq \
  bind-utils \
  dnf-plugins-core \
  tmux

echo "== Versions =="
for bin_name in mc btop rg ncdu nano vi git jq dig tmux; do
  if command -v "$bin_name" >/dev/null 2>&1; then
    printf '  %-6s %s\n' "$bin_name" "$("$bin_name" --version 2>/dev/null | head -1 || true)"
  fi
done

echo
echo "Next: run ${SCRIPT_DIR}/configure-mc-nano-oneoff.sh to wire mc's F4 to nano."
