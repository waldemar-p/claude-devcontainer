#!/usr/bin/env bash
# install.sh — bootstrap claude-devcontainer onto a new machine.
# Clones (or updates) the repo and wires the shell aliases into your RC file.
#
# One-liner:
#   bash <(curl -fsSL https://raw.githubusercontent.com/waldemar-p/claude-devcontainer/main/install.sh)
set -euo pipefail

REPO_URL="https://github.com/waldemar-p/claude-devcontainer.git"
for arg in "$@"; do
  case "$arg" in
    --ssh)    REPO_URL="git@github.com:waldemar-p/claude-devcontainer.git" ;;
    --url=*)  REPO_URL="${arg#--url=}" ;;
  esac
done
INSTALL_DIR="${HOME}/.local/share/claude-devcontainer"
SOURCE_LINE="source ${INSTALL_DIR}/aliases.sh"

info()    { printf '\e[0;34m[install]\e[0m %s\n' "$*"; }
success() { printf '\e[0;32m[  ok  ]\e[0m %s\n' "$*"; }
err()     { printf '\e[0;31m[  err ]\e[0m %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] && err "Run as a regular user, not root."
command -v git  >/dev/null 2>&1 || err "git is not installed. Install it first."
command -v curl >/dev/null 2>&1 || err "curl is not installed. Install it first."

# ── Clone or update ───────────────────────────────────────────────────────────

mkdir -p "$(dirname "$INSTALL_DIR")"

if [[ -d "${INSTALL_DIR}/.git" ]]; then
  info "Updating existing clone at ${INSTALL_DIR} ..."
  git -C "$INSTALL_DIR" fetch --quiet origin
  branch=$(git -C "$INSTALL_DIR" rev-parse --abbrev-ref HEAD)

  # An update hard-resets to origin, discarding any local edits/commits. Warn
  # first if the user changed anything, so it isn't lost silently.
  dirty=$(git -C "$INSTALL_DIR" status --porcelain --untracked-files=no)
  ahead=$(git -C "$INSTALL_DIR" rev-list "origin/${branch}..HEAD" 2>/dev/null || true)
  if [[ -n "$dirty" || -n "$ahead" ]]; then
    info "Local changes in ${INSTALL_DIR} will be discarded on update:"
    [[ -n "$dirty" ]] && git -C "$INSTALL_DIR" status --short --untracked-files=no
    [[ -n "$ahead" ]] && info "  + $(echo "$ahead" | grep -c .) local commit(s) not on origin/${branch}"
    read -rp "[install] Overwrite them and reset to origin/${branch}? [y/N] " ans || ans=""
    [[ "${ans,,}" == y* ]] || err "Aborted — nothing changed. Stash or push your changes, then re-run."
  fi

  git -C "$INSTALL_DIR" reset --quiet --hard "origin/${branch}"
  success "Repository reset to origin/${branch}."
else
  info "Cloning into ${INSTALL_DIR} ..."
  git clone "$REPO_URL" "$INSTALL_DIR"
  success "Repository cloned."
fi

# ── Wire aliases into shell RC file(s) ───────────────────────────────────────

any_added=false
for rc in "${HOME}/.zshrc" "${HOME}/.bashrc"; do
  [[ -f "$rc" ]] || continue
  if grep -qF "$SOURCE_LINE" "$rc" 2>/dev/null; then
    success "Already present in ${rc}"
  else
    printf '\n# claude-devcontainer\n%s\n' "$SOURCE_LINE" >> "$rc"
    success "Added to ${rc}"
    any_added=true
  fi
done

# Fallback: neither RC existed yet
if [[ ! -f "${HOME}/.zshrc" && ! -f "${HOME}/.bashrc" ]]; then
  printf '\n# claude-devcontainer\n%s\n' "$SOURCE_LINE" >> "${HOME}/.bashrc"
  success "Created ~/.bashrc with source line."
  any_added=true
fi

# ── Container DNS default ─────────────────────────────────────────────────────
# Containers otherwise inherit the host resolv.conf, which can gain an IPv6
# link-local nameserver (fe80::…%N, e.g. from a router advertisement) that is
# invalid inside the container netns and breaks DNS. Pin the host's IPv4
# nameservers instead. setup.sh bakes this into each project; edit or delete the
# file to change it. Loopback (systemd stub) and IPv6 entries are dropped.
DNS_CONF="${XDG_CONFIG_HOME:-$HOME/.config}/claude-devcontainer/dns.conf"
_dns_src=/etc/resolv.conf
[[ -r /run/systemd/resolve/resolv.conf ]] && _dns_src=/run/systemd/resolve/resolv.conf
DETECTED_DNS=$(awk '/^[[:space:]]*nameserver/ && $2 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && $2 !~ /^127\./ {print $2}' "$_dns_src" 2>/dev/null || true)

if [[ -f "$DNS_CONF" ]]; then
  success "Container DNS default already set: $(tr '\n' ' ' < "$DNS_CONF")($DNS_CONF)"
elif [[ -z "$DETECTED_DNS" ]]; then
  info "No IPv4 DNS server detected on host; containers will use Docker defaults."
else
  info "Detected host IPv4 DNS server(s): $(printf '%s' "$DETECTED_DNS" | tr '\n' ' ')"
  ans="y"
  [[ -t 0 ]] && { read -rp "[install] Pin these as the container DNS default? [Y/n] " ans || ans="y"; }
  if [[ "${ans,,}" != n* ]]; then
    mkdir -p "$(dirname "$DNS_CONF")"
    # Append public fallbacks so a host resolver hiccup (router reboot, ISP DNS
    # outage) doesn't take out container DNS entirely: Quad9 (non-profit, no
    # IP/query logging) and DNS4EU unfiltered (EU-operated). glibc only reads
    # the first 3 nameserver lines, so cap the total there.
    { printf '%s\n' "$DETECTED_DNS"; printf '9.9.9.9\n86.54.11.100\n'; } | head -n 3 > "$DNS_CONF"
    success "Saved container DNS default → $DNS_CONF"
  fi
fi

# ── Container network MTU ─────────────────────────────────────────────────────
# Some connections (PPPoE DSL, some VPNs) have a real path MTU below Ethernet's
# 1500, which Docker's default bridge doesn't know about — TCP then hangs on
# anything past a few small packets instead of failing fast. A DF-flagged ping
# makes the kernel report the real MTU on failure; save it (1500 = no clamping
# needed) so setup.sh can give the container its own network pinned to it.
MTU_CONF="${XDG_CONFIG_HOME:-$HOME/.config}/claude-devcontainer/mtu.conf"
if [[ -f "$MTU_CONF" ]]; then
  success "Container network MTU already set: $(cat "$MTU_CONF") ($MTU_CONF)"
elif command -v ping >/dev/null 2>&1; then
  DETECTED_MTU=1500
  _probe=$(ping -M do -s 1472 -c 1 -W 2 1.1.1.1 2>&1) || true
  [[ "$_probe" =~ mtu=([0-9]+) ]] && DETECTED_MTU="${BASH_REMATCH[1]}"
  mkdir -p "$(dirname "$MTU_CONF")"
  printf '%s\n' "$DETECTED_MTU" > "$MTU_CONF"
  success "Saved container network MTU (${DETECTED_MTU}) → $MTU_CONF"
fi

# ── Done ──────────────────────────────────────────────────────────────────────

echo ""
success "claude-devcontainer installed."
echo ""
if [[ "$any_added" == true ]]; then
  info "Reload your shell to activate the aliases:"
  info "  source ~/.zshrc    # or ~/.bashrc"
  echo ""
fi
info "Next steps:"
info "  1. Set up a project (once per project):"
info "       cdev-setup --project-dir ~/code/myapp"
info "  2. Open a Claude session:"
info "       cd ~/code/myapp && cdev"
