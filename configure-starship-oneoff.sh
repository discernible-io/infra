#!/usr/bin/env bash
# Install the starship prompt and hook it into bash startup files.
#
# Idempotent: installs the binary only when missing (dnf has no starship on
# EL10, so it uses the official installer, same as manual installs), and adds
# the bashrc init line only when absent. Configures both INFRA_USER and root
# (same account duality as configure-mc-nano-oneoff.sh — sudo shells read
# root's bashrc).
#
# Usage: ./configure-starship-oneoff.sh
#        sudo ./configure-starship-oneoff.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f "$SCRIPT_DIR/infra-env-helper.sh" ]]; then
  # shellcheck source=infra-env-helper.sh
  source "$SCRIPT_DIR/infra-env-helper.sh"
fi
INFRA_USER="${INFRA_USER:-$(id -un)}"
INFRA_HOME="${INFRA_HOME:-/home/${INFRA_USER}}"

STARSHIP_BIN="/usr/local/bin/starship"

install_starship() {
  if command -v starship >/dev/null 2>&1; then
    echo "starship already installed: $(command -v starship) ($(starship --version | head -1))"
    return
  fi

  if ! command -v curl >/dev/null 2>&1; then
    echo "curl not found; installing (dnf)…" >&2
    dnf install -y curl
  fi

  echo "Installing starship via official installer…"
  curl -sS https://starship.rs/install.sh | sh -s -- --yes
  echo "Installed $(starship --version | head -1)"
}

configure_bashrc() {
  local home="$1"
  local owner="$2"
  local bashrc="${home}/.bashrc"
  local marker="starship init bash"

  mkdir -p "$home"

  if [[ -f "$bashrc" ]] && grep -q "$marker" "$bashrc"; then
    echo "Already configured: ${bashrc}"
  else
    cat >>"$bashrc" <<'EOF'

# starship prompt (added by infra configure-starship-oneoff.sh)
if command -v starship >/dev/null 2>&1; then
  [[ $- == *i* ]] && eval "$(starship init bash)"
fi
EOF
    echo "Configured ${bashrc}"
  fi

  if [[ -n "$owner" && "$(id -un)" == root ]]; then
    chown "${owner}:${owner}" "$bashrc" 2>/dev/null || true
  fi
}

install_starship

configure_bashrc "$INFRA_HOME" "$INFRA_USER"

if [[ "$(id -u)" -eq 0 && "$INFRA_HOME" != /root ]]; then
  configure_bashrc /root root
fi

echo
echo "Next steps:"
echo "  1. Open a new shell (or: source ${INFRA_HOME}/.bashrc)."
echo "  2. The prompt should render via starship; optional config at ~/.config/starship.toml."
