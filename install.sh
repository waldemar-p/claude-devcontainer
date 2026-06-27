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
  git -C "$INSTALL_DIR" pull --ff-only
  success "Repository up to date."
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
