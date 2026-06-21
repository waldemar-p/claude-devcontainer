#!/usr/bin/env bash
# setup.sh — one-time setup: installs Sysbox on the host and writes devcontainer
# files into a target project directory.
#
# Supported host distros: Debian/Ubuntu, Fedora/RHEL/Rocky/AlmaLinux, Arch/Manjaro.
# The devcontainer image itself is always Ubuntu 24.04 (predictable, Sysbox-tested).
#
# Usage:
#   ./setup.sh                             # target = current directory
#   ./setup.sh --project-dir ~/code/myapp
#   ./setup.sh --port 8080                 # override forwarded port (default: 3000)
#   ./setup.sh --node-version 20           # override auto-detected Node.js version
#   ./setup.sh --sysbox-version 0.6.3      # override auto-fetched Sysbox version
#   ./setup.sh --force                     # overwrite existing config without prompting
#   ./setup.sh --help                      # show this message
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# ── Defaults ─────────────────────────────────────────────────────────────────

PROJECT_DIR="$PWD"
PORT=3000
NODE_VERSION=""      # empty = auto-detect from host
SYSBOX_VERSION=""    # empty = fetch latest from GitHub
FORCE=false

# ── Argument parsing ──────────────────────────────────────────────────────────

while [[ $# -gt 0 ]]; do
  case "$1" in
    --project-dir)    PROJECT_DIR="$2";    shift 2 ;;
    --port)           PORT="$2";           shift 2 ;;
    --node-version)   NODE_VERSION="$2";   shift 2 ;;
    --sysbox-version) SYSBOX_VERSION="$2"; shift 2 ;;
    --force)          FORCE=true;          shift   ;;
    --help)
      cat <<'HELP'
Usage: ./setup.sh [OPTIONS]

Options:
  --project-dir DIR       Target project directory (default: current directory)
  --port PORT             Port to forward from the container (default: 3000)
  --node-version VERSION  Node.js major version to install (default: auto-detected)
  --sysbox-version VER    Sysbox CE version to install (default: latest from GitHub)
  --force                 Overwrite existing .devcontainer/ without prompting
  --help                  Show this message

Examples:
  ./setup.sh                                    set up current directory
  ./setup.sh --project-dir ~/code/myapp         set up a specific project
  ./setup.sh --port 8080 --node-version 20      custom port and Node version
  ./setup.sh --force --project-dir ~/code/myapp re-run without prompting
HELP
      exit 0
      ;;
    *) printf 'Unknown option: %s\n' "$1" >&2; exit 1 ;;
  esac
done

PROJECT_DIR=$(realpath "$PROJECT_DIR")
PROJECT_NAME=$(basename "$PROJECT_DIR")
[[ "$PROJECT_NAME" =~ ^[a-zA-Z0-9_.-]+$ ]] \
  || err "Project name '${PROJECT_NAME}' contains characters that are unsafe in JSON/shell. Rename the directory."

# ── Helpers ───────────────────────────────────────────────────────────────────

info()    { printf '\e[0;34m[setup]\e[0m %s\n' "$*"; }
success() { printf '\e[0;32m[ ok ]\e[0m %s\n' "$*"; }
warn()    { printf '\e[0;33m[warn]\e[0m %s\n' "$*"; }
err()     { printf '\e[0;31m[err]\e[0m %s\n' "$*" >&2; exit 1; }

# Downloads a .sha256 sidecar from the same URL and verifies the file.
# Warns and continues if the sidecar is unreachable (e.g. offline or CDN gap).
verify_checksum() {
  local file="$1" url="$2"
  local sha_url="${url}.sha256"
  local sha_tmp; sha_tmp=$(mktemp)
  if curl -fsSL "$sha_url" -o "$sha_tmp" 2>/dev/null; then
    local expected; expected=$(awk '{print $1}' "$sha_tmp")
    local actual;   actual=$(sha256sum "$file" | awk '{print $1}')
    rm -f "$sha_tmp"
    [[ "$expected" == "$actual" ]] \
      || err "Checksum mismatch for $(basename "$file").
Expected: $expected
Actual  : $actual"
    info "Checksum verified."
  else
    warn "Could not fetch checksum from ${sha_url} — skipping verification."
    rm -f "$sha_tmp"
  fi
}

# ── 0. Preflight ──────────────────────────────────────────────────────────────

[[ $EUID -eq 0 ]] \
  && err "Run as a regular user, not root. sudo is called internally where needed."
command -v docker >/dev/null 2>&1 \
  || err "Docker Engine is not installed. Install it first: https://docs.docker.com/engine/install/"
command -v curl >/dev/null 2>&1 \
  || err "curl is not installed. Install it first: sudo apt-get install curl"
[[ -d "$PROJECT_DIR" ]] \
  || err "Project directory does not exist: $PROJECT_DIR"
[[ -f /etc/os-release ]] \
  || err "/etc/os-release not found — cannot detect Linux distribution."
[[ "$PORT" =~ ^[0-9]+$ && "$PORT" -ge 1 && "$PORT" -le 65535 ]] \
  || err "Invalid port: $PORT (must be 1–65535)"

# ── 1. Auto-detect Node.js version from host ─────────────────────────────────

if [[ -z "$NODE_VERSION" ]]; then
  if command -v node >/dev/null 2>&1; then
    NODE_VERSION=$(node --version | sed 's/v\([0-9]*\).*/\1/')
    info "Detected Node.js ${NODE_VERSION} on host."
  else
    NODE_VERSION=22
    warn "node not found on host — defaulting to Node.js ${NODE_VERSION}. Override with --node-version."
  fi
fi
[[ "$NODE_VERSION" =~ ^[0-9]+$ ]] \
  || err "Invalid Node.js version: $NODE_VERSION (must be a positive integer)"
[[ "$NODE_VERSION" -ge 18 ]] \
  || warn "Node.js ${NODE_VERSION} is end-of-life. Consider 20 or 22 (--node-version 22)."

# ── 2. Auto-detect latest Sysbox version from GitHub ─────────────────────────

if [[ -z "$SYSBOX_VERSION" ]]; then
  info "Fetching latest Sysbox CE version from GitHub..."
  SYSBOX_VERSION=$(
    curl -fsSL https://api.github.com/repos/nestybox/sysbox/releases/latest \
      2>/dev/null \
      | grep '"tag_name"' \
      | sed 's/.*"v\([^"]*\)".*/\1/'
  ) || true

  if [[ -z "$SYSBOX_VERSION" ]]; then
    SYSBOX_VERSION="0.6.4"
    warn "Could not reach GitHub — falling back to Sysbox ${SYSBOX_VERSION}. Override with --sysbox-version."
  else
    info "Latest Sysbox CE: ${SYSBOX_VERSION}"
  fi
fi
[[ "$SYSBOX_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
  || err "Invalid Sysbox version: $SYSBOX_VERSION (expected x.y.z format)"

# ── 3. Detect distro family and CPU architecture ──────────────────────────────

# shellcheck source=/dev/null
source /etc/os-release
DISTRO_ID="${ID:-unknown}"
DISTRO_LIKE="${ID_LIKE:-}"

is_debian_family() {
  case "$DISTRO_ID" in
    ubuntu|debian|linuxmint|pop|elementary|kali|raspbian|neon) return 0 ;;
  esac
  [[ "$DISTRO_LIKE" == *debian* || "$DISTRO_LIKE" == *ubuntu* ]]
}

is_rpm_family() {
  case "$DISTRO_ID" in
    fedora|rhel|centos|rocky|almalinux|ol|amzn) return 0 ;;
  esac
  [[ "$DISTRO_LIKE" == *rhel* || "$DISTRO_LIKE" == *fedora* || "$DISTRO_LIKE" == *centos* ]]
}

is_arch_family() {
  case "$DISTRO_ID" in
    arch|manjaro|endeavouros|garuda|artix|cachyos) return 0 ;;
  esac
  [[ "$DISTRO_LIKE" == *arch* ]]
}

if   is_debian_family; then PKG_FAMILY="deb"
elif is_rpm_family;    then PKG_FAMILY="rpm"
elif is_arch_family;   then PKG_FAMILY="arch"
else
  err "Unsupported distro: $DISTRO_ID
Sysbox officially supports Debian/Ubuntu and RPM-based distros.
Arch Linux is supported via the community AUR package (unofficial).
See: https://github.com/nestybox/sysbox/blob/master/docs/user-guide/install-package.md"
fi

ARCH_RAW=$(uname -m)
case "$ARCH_RAW" in
  x86_64)  DEB_ARCH="amd64";  RPM_ARCH="x86_64"  ;;
  aarch64) DEB_ARCH="arm64";  RPM_ARCH="aarch64"  ;;
  *)        err "Unsupported CPU architecture: $ARCH_RAW" ;;
esac

# ── 3b. Named volume disambiguated by project path ────────────────────────────
# A path hash prevents collision between two projects with the same basename.
VOLUME_SUFFIX=$(printf '%s' "$PROJECT_DIR" | md5sum | cut -c1-8)
VOLUME_NAME="${PROJECT_NAME}-${VOLUME_SUFFIX}-docker-data"

info "Project : $PROJECT_NAME  ($PROJECT_DIR)"
info "Distro  : $DISTRO_ID ($PKG_FAMILY, $ARCH_RAW)"
info "Node.js : $NODE_VERSION  |  Sysbox : $SYSBOX_VERSION  |  Port : $PORT"

# ── 4. Install Sysbox on the host (skipped if already present) ────────────────

install_sysbox_deb() {
  local deb="sysbox-ce_${SYSBOX_VERSION}-0.linux_${DEB_ARCH}.deb"
  local url="https://downloads.nestybox.com/sysbox/releases/v${SYSBOX_VERSION}/${deb}"
  local tmp; tmp=$(mktemp --suffix=.deb)
  trap 'rm -f "$tmp"' RETURN
  info "Downloading $deb..."
  curl -fsSL --progress-bar "$url" -o "$tmp"
  verify_checksum "$tmp" "$url"
  info "Installing (requires sudo)..."
  sudo apt-get install -y "$tmp"
}

install_sysbox_rpm() {
  local rpm="sysbox-ce-${SYSBOX_VERSION}-0.linux.${RPM_ARCH}.rpm"
  local url="https://downloads.nestybox.com/sysbox/releases/v${SYSBOX_VERSION}/${rpm}"
  local tmp; tmp=$(mktemp --suffix=.rpm)
  trap 'rm -f "$tmp"' RETURN
  info "Downloading $rpm..."
  curl -fsSL --progress-bar "$url" -o "$tmp"
  verify_checksum "$tmp" "$url"
  info "Installing (requires sudo)..."
  if command -v dnf >/dev/null 2>&1; then
    sudo dnf install -y "$tmp"
  elif command -v yum >/dev/null 2>&1; then
    sudo yum install -y "$tmp"
  else
    err "No RPM package manager found (tried dnf, yum)."
  fi
}

install_sysbox_arch() {
  warn "Arch Linux: Sysbox is NOT officially supported by Nestybox."
  warn "Installing via the community AUR package 'sysbox-bin'."
  if command -v yay >/dev/null 2>&1; then
    yay -S --noconfirm sysbox-bin
  elif command -v paru >/dev/null 2>&1; then
    paru -S --noconfirm sysbox-bin
  else
    err "No AUR helper found (tried yay, paru). Install one first.
AUR page: https://aur.archlinux.org/packages/sysbox-bin"
  fi
}

restart_docker() {
  if command -v systemctl >/dev/null 2>&1; then
    sudo systemctl restart docker
  elif command -v service >/dev/null 2>&1; then
    sudo service docker restart
  else
    warn "Could not auto-restart Docker. Restart it manually before opening the devcontainer."
  fi
}

# Sysbox's post-install script restarts Docker to apply new network parameters.
# It requires ALL containers to be removed — including stopped ones — because
# even stopped containers hold network metadata that conflicts with Sysbox's
# network reconfiguration. This is a hard requirement of the Sysbox installer
# (it runs: docker rm $(docker ps -a -q) -f).
#
# Data safety: named volumes (Docker volumes) and bind mounts are NOT touched
# by docker rm — only the container's ephemeral writable layer is lost. ddev
# stores all persistent data (databases, etc.) in named volumes, so 'ddev start'
# after setup recreates containers cleanly with all data intact.
remove_containers_for_sysbox() {
  local all
  all=$(docker ps -aq 2>/dev/null || true)
  [[ -z "$all" ]] && return 0

  warn "Sysbox requires ALL containers to be removed before Docker can restart."
  warn "Named volumes (database data, etc.) and bind-mounted project files are safe."
  warn "Only ephemeral container layers are lost — recreate with 'ddev start', etc."
  echo ""
  warn "Containers to be removed:"
  docker ps -a --format "  {{.ID}}  {{.Names}}  {{.Status}}" 2>/dev/null || true
  echo ""

  if [[ "$FORCE" == true ]]; then
    info "Removing containers (--force)..."
  else
    read -rp "Remove all containers to proceed? Named volumes are preserved. [y/N] " CONFIRM
    [[ "${CONFIRM,,}" == "y" ]] \
      || err "Aborted. Remove containers manually and re-run:
  docker rm -f \$(docker ps -aq)"
  fi

  # ddev: use its own shutdown command for a clean project unwind
  if command -v ddev >/dev/null 2>&1; then
    info "ddev detected — running ddev poweroff..."
    ddev poweroff 2>/dev/null || true
  fi

  # docker rm -f handles running and stopped containers in one step (SIGKILL + remove).
  # Named volumes are preserved.
  all=$(docker ps -aq 2>/dev/null || true)
  if [[ -n "$all" ]]; then
    # shellcheck disable=SC2086
    docker rm -f $all
  fi

  info "Containers removed. Named volumes intact — run 'ddev start' to restore ddev projects."
}

if docker info 2>/dev/null | grep -q "sysbox-runc"; then
  success "Sysbox already registered with Docker — skipping host install."
else
  remove_containers_for_sysbox
  info "Sysbox not found — installing Sysbox CE ${SYSBOX_VERSION}..."
  case "$PKG_FAMILY" in
    deb)  install_sysbox_deb  ;;
    rpm)  install_sysbox_rpm  ;;
    arch) install_sysbox_arch ;;
  esac

  info "Restarting Docker to activate Sysbox..."
  restart_docker

  info "Waiting for Sysbox to register with Docker (up to 30s)..."
  if ! timeout 30 bash -c 'until docker info 2>/dev/null | grep -q sysbox-runc; do sleep 1; done'; then
    err "Sysbox did not register with Docker after 30s.
Diagnose: sudo journalctl -u sysbox -n 50
Docs    : https://github.com/nestybox/sysbox/blob/master/docs/user-guide/troubleshoot.md"
  fi

  success "Sysbox installed and active."
fi

# ── 5. Guard against overwriting existing devcontainer config ─────────────────

DEVCONTAINER_DIR="${PROJECT_DIR}/.devcontainer"

if [[ -d "$DEVCONTAINER_DIR" ]]; then
  if [[ "$FORCE" == true ]]; then
    warn ".devcontainer/ already exists — overwriting (--force)."
  else
    warn ".devcontainer/ already exists in $PROJECT_DIR"
    read -rp "Overwrite existing devcontainer files? [y/N] " CONFIRM
    [[ "${CONFIRM,,}" == "y" ]] || { info "Aborted. No files changed."; exit 0; }
  fi
fi

mkdir -p "$DEVCONTAINER_DIR"

# ── 6. devcontainer.json ──────────────────────────────────────────────────────
# Uses <<EOF (unquoted) so bash expands $PROJECT_NAME, $NODE_VERSION, $PORT,
# and $VOLUME_NAME. \${localEnv:...} is escaped so it arrives as a literal
# devcontainer variable.
# remoteUser: "root" — required so Claude Code can manage the inner Docker daemon.
# Sysbox provides host isolation, so container-root does not mean host-root.

info "Writing devcontainer.json..."
cat > "${DEVCONTAINER_DIR}/devcontainer.json" <<EOF
{
  "name": "${PROJECT_NAME}",
  "build": {
    "dockerfile": "Dockerfile",
    "args": {
      "NODE_VERSION": "${NODE_VERSION}"
    }
  },
  "runArgs": [
    "--runtime=sysbox-runc"
  ],
  "mounts": [
    "source=${VOLUME_NAME},target=/var/lib/docker,type=volume",
    "source=\${localEnv:HOME}/.claude,target=/root/.claude-host,type=bind,consistency=cached,readonly=true"
  ],
  "forwardPorts": [${PORT}],
  "postCreateCommand": "bash -c '[ ! -f package.json ] || npm install'",
  "postStartCommand": ".devcontainer/start-docker.sh",
  "remoteUser": "root"
}
EOF

# ── 7. Dockerfile ─────────────────────────────────────────────────────────────
# Uses <<'EOF' (quoted) so bash expands nothing — Docker resolves ARG NODE_VERSION
# and the shell inside RUN resolves $(dpkg --print-architecture) etc. at build time.

info "Writing Dockerfile..."
cat > "${DEVCONTAINER_DIR}/Dockerfile" <<'EOF'
FROM ubuntu:24.04
ARG NODE_VERSION=22
ENV DEBIAN_FRONTEND=noninteractive
# Tell Claude Code this is an isolated sandbox environment, allowing
# bypassPermissions mode to work even though the container runs as root.
# Sysbox provides the actual security boundary, not Claude's permission prompts.
ENV IS_SANDBOX=1

# ── System tools + Docker CE ──────────────────────────────────────────────────
RUN apt-get update && apt-get install -y ca-certificates curl gnupg lsb-release git \
  && install -m 0755 -d /etc/apt/keyrings \
  && curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
       -o /etc/apt/keyrings/docker.asc \
  && chmod a+r /etc/apt/keyrings/docker.asc \
  && echo \
       "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] \
       https://download.docker.com/linux/ubuntu \
       $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
       > /etc/apt/sources.list.d/docker.list \
  && apt-get update && apt-get install -y \
       docker-ce docker-ce-cli containerd.io \
       docker-buildx-plugin docker-compose-plugin \
  && rm -rf /var/lib/apt/lists/*

# ── Node.js (version passed as build arg from devcontainer.json) ──────────────
RUN curl -fsSL https://deb.nodesource.com/setup_${NODE_VERSION}.x | bash - \
  && apt-get install -y nodejs \
  && rm -rf /var/lib/apt/lists/*

# ── Claude Code CLI ───────────────────────────────────────────────────────────
RUN npm install -g @anthropic-ai/claude-code

# ── Claude settings: dontAsk only inside this container ──────────────────────
# Baked into the image at ~/.claude/settings.json so it never leaks to the
# project's .claude/settings.local.json or affects Claude on the host.
# All tool calls are auto-approved inside this container — Sysbox is the
# security perimeter, not Claude's permission prompts.
RUN mkdir -p /root/.claude \
  && printf '{"permissions":{"defaultMode":"bypassPermissions"}}\n' \
       > /root/.claude/settings.json
EOF

# ── 8. start-docker.sh ────────────────────────────────────────────────────────

info "Writing start-docker.sh..."
cat > "${DEVCONTAINER_DIR}/start-docker.sh" <<'EOF'
#!/usr/bin/env bash
# Runs on every container start (postStartCommand).
# 1. Syncs Claude OAuth credentials from the host mount.
# 2. Starts the inner Docker daemon (Sysbox makes this safe — no --privileged).
set -euo pipefail

# ── Sync Claude config from host ─────────────────────────────────────────────
# Three-tier sync from the read-only host mount at /root/.claude-host:
#   1. Auth files (.credentials.json, .claude.json) — always overwrite; must be current
#   2. settings.json — merged: host prefs as base, sandbox stripped (Sysbox is
#      the boundary here), bypassPermissions forced
#   3. Everything else — cp -u (copy only if host file is newer, so changes
#      made inside the container between restarts are preserved)
if [[ -d /root/.claude-host ]]; then
  # 1. Auth — always current
  for f in .credentials.json .claude.json; do
    [[ -f "/root/.claude-host/$f" ]] \
      && cp "/root/.claude-host/$f" "/root/.claude/$f" 2>/dev/null || true
  done

  # 2. settings.json — merge
  if [[ -f /root/.claude-host/settings.json ]]; then
    python3 - <<'PY'
import json
with open('/root/.claude-host/settings.json') as f:
    merged = json.load(f)
merged.pop('sandbox', None)
merged.setdefault('permissions', {})['defaultMode'] = 'bypassPermissions'
with open('/root/.claude/settings.json', 'w') as f:
    json.dump(merged, f, indent=2)
    f.write('\n')
PY
  fi

  # 3. Everything else — only if host file is newer
  while IFS= read -r src; do
    cp -u "$src" "/root/.claude/$(basename "$src")" 2>/dev/null || true
  done < <(find /root/.claude-host -maxdepth 1 -type f \
    ! -name '.credentials.json' ! -name '.claude.json' ! -name 'settings.json')

  echo "[devcontainer] Claude config synced from host."
else
  echo "[devcontainer] No host ~/.claude mount found — you may need to log in with: claude"
fi

# ── Start inner Docker daemon ─────────────────────────────────────────────────
if docker info >/dev/null 2>&1; then
  echo "[devcontainer] Docker daemon already running."
  exit 0
fi

echo "[devcontainer] Starting inner Docker daemon..."
dockerd > /var/log/dockerd.log 2>&1 &

echo "[devcontainer] Waiting for Docker to become ready (up to 30s)..."
if ! timeout 30 sh -c 'until docker info >/dev/null 2>&1; do sleep 1; done'; then
  echo "[devcontainer] Docker failed to start. Last 20 lines of log:"
  tail -20 /var/log/dockerd.log
  exit 1
fi

echo "[devcontainer] Docker is ready."
EOF

chmod +x "${DEVCONTAINER_DIR}/start-docker.sh"

# ── 9. Summary ────────────────────────────────────────────────────────────────

success "All devcontainer files written to ${DEVCONTAINER_DIR}/"
echo ""

# box_line: print one padded/truncated line inside the summary box (inner = 61 chars)
box_line() {
  local s="$1" inner=61
  local len=${#s}
  if (( len > inner )); then s="${s:0:$((inner - 3))}..."; len=$inner; fi
  printf "│%s%*s│\n" "$s" $((inner - len)) ""
}

echo  "┌─────────────────────────────────────────────────────────────┐"
box_line "  Files created"
box_line "    .devcontainer/devcontainer.json  container config"
box_line "    .devcontainer/Dockerfile         image definition"
box_line "    .devcontainer/start-docker.sh    inner daemon startup"
box_line ""
box_line "  Named volume: ${VOLUME_NAME}"
box_line "    Inner Docker image cache — survives container rebuilds."
box_line ""
box_line "  To open a Claude session:"
box_line "    ${SCRIPT_DIR}/run.sh \\"
box_line "      --project-dir ${PROJECT_DIR}"
box_line ""
box_line "  Or open in VS Code and click \"Reopen in Container\"."
box_line ""
box_line "  Auth: log in once on the host with: claude"
box_line "    Credentials are synced into the container automatically."
echo  "└─────────────────────────────────────────────────────────────┘"
