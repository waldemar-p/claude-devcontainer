#!/usr/bin/env bash
# setup.sh: one-time setup. Installs Sysbox on the host and writes a project's
# container definition into the host-only store (outside the project tree).
#
# Supported host distros: Debian/Ubuntu, Fedora/RHEL/Rocky/AlmaLinux, Arch/Manjaro.
# The devcontainer image itself is always Ubuntu 24.04 (predictable, Sysbox-tested).
#
# Usage:
#   ./setup.sh                             # target = current directory
#   ./setup.sh --project-dir ~/code/myapp
#   ./setup.sh --port 8090                 # publish an extra port (on top of the standard set)
#   ./setup.sh --node-version 20           # override auto-detected Node.js version
#   ./setup.sh --sysbox-version 0.6.3      # override the pinned default Sysbox version
#   ./setup.sh --cpus 2 --memory 4g        # cap container CPU (2 cores) and memory (4GB)
#   ./setup.sh --force                     # overwrite existing config without prompting
#   ./setup.sh --help                      # show this message
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# ── Defaults ─────────────────────────────────────────────────────────────────

PROJECT_DIR="$PWD"
PORT=""              # optional extra container port, added to the standard set
CPUS=""              # optional --cpus cap for runArgs (docker run --cpus); empty = no cap
MEMORY=""            # optional --memory cap for runArgs (docker run --memory); empty = no cap

# Popular dev-server ports published for every project so nothing needs
# per-project reconfiguration. Each is published to a free ephemeral host port
# (Docker picks it), so multiple projects can run at once without clashing;
# run.sh prints the actual host port per container port each session.
STD_PORTS=(3000 3001 4200 5000 5173 8000 8080 8888 9000)
NODE_VERSION=""      # empty = auto-detect from host
SYSBOX_VERSION=""    # empty = use the pinned default
CLAUDE_CODE_VERSION=""  # newest of: existing pin, host claude, pinned default
FORCE=false
FILES_ONLY=false     # true = write the container definition only, skip host install
ALLOW_UNVERIFIED_SYSBOX=false  # opt-in to install a Sysbox .deb/.rpm with no checksum

# ── Argument parsing ──────────────────────────────────────────────────────────

while [[ $# -gt 0 ]]; do
  case "$1" in
    --project-dir)    PROJECT_DIR="$2";    shift 2 ;;
    --port)           PORT="$2";           shift 2 ;;
    --cpus)           CPUS="$2";           shift 2 ;;
    --memory)         MEMORY="$2";         shift 2 ;;
    --node-version)   NODE_VERSION="$2";   shift 2 ;;
    --sysbox-version) SYSBOX_VERSION="$2"; shift 2 ;;
    --force)          FORCE=true;          shift   ;;
    --files-only)     FILES_ONLY=true;     shift   ;;
    --allow-unverified-sysbox) ALLOW_UNVERIFIED_SYSBOX=true; shift ;;
    --help)
      cat <<'HELP'
Usage: ./setup.sh [OPTIONS]

Options:
  --project-dir DIR       Target project directory (default: current directory)
  --port PORT             Extra container port to publish, on top of the
                          standard set (3000 3001 4200 5000 5173 8000 8080
                          8888 9000). Each is published to a free host port
                          Docker picks; run.sh prints the mapping each session.
  --cpus N                CPU limit for the container (docker run --cpus), e.g.
                          2 or 1.5. Default: unset (no cap).
  --memory SIZE           Memory limit for the container (docker run --memory),
                          e.g. 512m or 4g. Default: unset (no cap).
  --node-version VERSION  Node.js major version to install (default: auto-detected)
  --sysbox-version VER    Sysbox CE version to install (default: pinned, checksum-verified)
  --allow-unverified-sysbox  Permit installing a --sysbox-version with no
                          repo-pinned or upstream checksum (default: refuse)
  --force                 Overwrite existing container definition without prompting
  --files-only            Only write the container definition; skip Sysbox install
                          and Docker checks (used by test.sh)
  --help                  Show this message

Examples:
  ./setup.sh                                    set up current directory
  ./setup.sh --project-dir ~/code/myapp         set up a specific project
  ./setup.sh --port 8080 --node-version 20      custom port and Node version
  ./setup.sh --cpus 2 --memory 4g               cap container CPU/memory
  ./setup.sh --force --project-dir ~/code/myapp re-run without prompting
HELP
      exit 0
      ;;
    *) printf 'Unknown option: %s\n' "$1" >&2; exit 1 ;;
  esac
done

PROJECT_DIR=$(realpath "$PROJECT_DIR")
PROJECT_NAME=$(basename "$PROJECT_DIR")

# ── Helpers ───────────────────────────────────────────────────────────────────

info()    { printf '\e[0;34m[setup]\e[0m %s\n' "$*"; }
success() { printf '\e[0;32m[ ok ]\e[0m %s\n' "$*"; }
warn()    { printf '\e[0;33m[warn]\e[0m %s\n' "$*"; }
err()     { printf '\e[0;31m[err]\e[0m %s\n' "$*" >&2; exit 1; }

# Repo-pinned SHA256 checksums for the default Sysbox release, keyed by artifact
# filename. Committed here on purpose: verifying against a checksum fetched from
# the same server as the download gives no protection if that server (or the
# path to it) is compromised: an attacker would serve a matching hash. A hash
# committed to this repo is independent of the download path. Update together
# with SYSBOX_DEFAULT_VERSION.
declare -A SYSBOX_SHA256=(
  ["sysbox-ce_0.7.1.linux_amd64.deb"]="9d6d5484f980d0a17f86c492c1262015c2afb66280bdb97215b79fde6a0261c5"
  ["sysbox-ce_0.7.1.linux_arm64.deb"]="04ca894ae0b53f0fa54eaacc173ce40363c9a95ea5450f773716a84ef650a69b"
)

# verify_checksum <file> <url> <artifact-name>
# If <artifact-name> is pinned in SYSBOX_SHA256 (the default release), the check
# is STRICT: a mismatch is fatal, never skipped. For an overridden version with
# no repo-pinned hash, fall back to the upstream .sha256 sidecar when published,
# and warn-and-continue only if there is none.
verify_checksum() {
  local file="$1" url="$2" name="$3"
  local actual; actual=$(sha256sum "$file" | awk '{print $1}')

  if [[ -n "${SYSBOX_SHA256[$name]:-}" ]]; then
    local expected="${SYSBOX_SHA256[$name]}"
    [[ "$expected" == "$actual" ]] \
      || err "Checksum mismatch for ${name} (repo-pinned).
Expected: $expected
Actual  : $actual
Refusing to install a package that does not match the pinned checksum."
    info "Checksum verified (repo-pinned)."
    return 0
  fi

  local sha_url="${url}.sha256"
  local sha_tmp; sha_tmp=$(mktemp)
  if curl -fsSL "$sha_url" -o "$sha_tmp" 2>/dev/null; then
    local expected; expected=$(awk '{print $1}' "$sha_tmp")
    rm -f "$sha_tmp"
    [[ "$expected" == "$actual" ]] \
      || err "Checksum mismatch for ${name}.
Expected: $expected
Actual  : $actual"
    info "Checksum verified (upstream sidecar)."
  else
    rm -f "$sha_tmp"
    if [[ "$ALLOW_UNVERIFIED_SYSBOX" == true ]]; then
      warn "No repo-pinned checksum for ${name} and no upstream sidecar at ${sha_url}."
      warn "Installing an UNVERIFIED package (--allow-unverified-sysbox)."
    else
      err "No repo-pinned checksum for ${name} and no upstream sidecar at ${sha_url}.
Refusing to install an unverified Sysbox package (it installs a kernel module as root).
Use the pinned default version, or pass --allow-unverified-sysbox to override."
    fi
  fi
}

# ── 0. Preflight ──────────────────────────────────────────────────────────────

[[ $EUID -eq 0 ]] \
  && err "Run as a regular user, not root. sudo is called internally where needed."
if [[ "$FILES_ONLY" == false ]]; then
  command -v docker >/dev/null 2>&1 \
    || err "Docker Engine is not installed. Install it first: https://docs.docker.com/engine/install/"
  command -v curl >/dev/null 2>&1 \
    || err "curl is not installed. Install it first: sudo apt-get install curl"
  [[ -f /etc/os-release ]] \
    || err "/etc/os-release not found. Cannot detect Linux distribution."
fi
[[ -d "$PROJECT_DIR" ]] \
  || err "Project directory does not exist: $PROJECT_DIR"
[[ -z "$PORT" || ( "$PORT" =~ ^[0-9]+$ && "$PORT" -ge 1 && "$PORT" -le 65535 ) ]] \
  || err "Invalid port: $PORT (must be 1–65535)"
CPUS_RE='^([0-9]+(\.[0-9]+)?|\.[0-9]+)$'
if [[ -n "$CPUS" ]]; then
  [[ "$CPUS" =~ $CPUS_RE ]] \
    || err "Invalid --cpus: $CPUS (must be a positive number, e.g. 2 or 1.5)"
  awk -v c="$CPUS" 'BEGIN { exit !(c > 0) }' \
    || err "Invalid --cpus: $CPUS (must be greater than 0)"
fi
MEMORY_RE='^[0-9]+[bkmgBKMG]?$'
if [[ -n "$MEMORY" ]]; then
  [[ "$MEMORY" =~ $MEMORY_RE ]] \
    || err "Invalid --memory: $MEMORY (must be a positive integer optionally suffixed b/k/m/g, e.g. 512m or 4g)"
  MEMORY_NUM="${MEMORY%[bkmgBKMG]}"
  [[ "$MEMORY_NUM" -eq 0 ]] 2>/dev/null \
    && err "Invalid --memory: $MEMORY (must be greater than 0)"
fi
[[ "$PROJECT_NAME" =~ ^[a-zA-Z0-9_.-]+$ ]] \
  || err "Project name '${PROJECT_NAME}' contains characters that are unsafe in JSON/shell. Rename the directory."

# ── 1. Auto-detect Node.js version from host ─────────────────────────────────

if [[ -z "$NODE_VERSION" ]]; then
  if command -v node >/dev/null 2>&1; then
    NODE_VERSION=$(node --version | sed 's/v\([0-9]*\).*/\1/')
    info "Detected Node.js ${NODE_VERSION} on host."
  else
    NODE_VERSION=22
    warn "node not found on host. Defaulting to Node.js ${NODE_VERSION}. Override with --node-version."
  fi
fi
[[ "$NODE_VERSION" =~ ^[0-9]+$ ]] \
  || err "Invalid Node.js version: $NODE_VERSION (must be a positive integer)"
[[ "$NODE_VERSION" -ge 18 ]] \
  || warn "Node.js ${NODE_VERSION} is end-of-life. Consider 20 or 22 (--node-version 22)."

# ── 2. Sysbox version (pinned default with a repo-tracked checksum) ───────────
# The default is PINNED, not "latest", so the download can be verified against a
# checksum committed to this repo (SYSBOX_SHA256 above). run.sh's daily update
# check still notifies when a newer release exists; install it with
# --sysbox-version, which reinstalls over a different installed version
# (verified via the upstream sidecar if published; see verify_checksum).
# 0.7.1 is the floor for Docker 29+: earlier Sysbox rejects the `time` namespace
# Docker 29 puts in the OCI spec, so every container fails to start with
# `namespace {"time" ""} does not exist` (nestybox/sysbox#1011).
SYSBOX_DEFAULT_VERSION="0.7.1"
SYSBOX_VERSION_EXPLICIT=false
[[ -n "$SYSBOX_VERSION" ]] && SYSBOX_VERSION_EXPLICIT=true
[[ -n "$SYSBOX_VERSION" ]] || SYSBOX_VERSION="$SYSBOX_DEFAULT_VERSION"
[[ "$SYSBOX_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
  || err "Invalid Sysbox version: $SYSBOX_VERSION (expected x.y.z format)"

# ── 3. Detect distro family and CPU architecture ──────────────────────────────

if [[ "$FILES_ONLY" == false ]]; then

# shellcheck source=/dev/null
source /etc/os-release
DISTRO_ID="${ID:-unknown}"

# Derivatives (Mint, Pop, Rocky, Alma, Manjaro, CachyOS, …) name their parent in
# ID_LIKE, so matching the family IDs covers them.
case " ${DISTRO_ID} ${ID_LIKE:-} " in
  *" debian "*|*" ubuntu "*)              PKG_FAMILY="deb"  ;;
  *" fedora "*|*" rhel "*|*" centos "*)   PKG_FAMILY="rpm"  ;;
  *" arch "*)                             PKG_FAMILY="arch" ;;
  *) err "Unsupported distro: $DISTRO_ID
Sysbox officially supports Debian/Ubuntu and RPM-based distros.
Arch Linux is supported via the community AUR package (unofficial).
See: https://github.com/nestybox/sysbox/blob/master/docs/user-guide/install-package.md" ;;
esac

ARCH_RAW=$(uname -m)
case "$ARCH_RAW" in
  x86_64)  DEB_ARCH="amd64";  RPM_ARCH="x86_64"  ;;
  aarch64) DEB_ARCH="arm64";  RPM_ARCH="aarch64"  ;;
  *)        err "Unsupported CPU architecture: $ARCH_RAW" ;;
esac

fi  # FILES_ONLY == false

# ── 3b. Named volume disambiguated by project path ────────────────────────────
# A path hash prevents collision between two projects with the same basename.
VOLUME_SUFFIX=$(printf '%s' "$PROJECT_DIR" | md5sum | cut -c1-8)
VOLUME_NAME="${PROJECT_NAME}-${VOLUME_SUFFIX}-docker-data"
# Same suffix as run.sh's broker_hash(), so both scripts name it identically.
AGENT_NET_NAME="cdev-net-${PROJECT_NAME}-${VOLUME_SUFFIX}"

# ── 3c. Per-project broker store (host-only; must match run.sh broker_store_dir)
# Holds real secret values, the manifest, and the mitmproxy CA. The CA subdir is
# mounted read-only into the container so the agent can trust the broker's CA for
# HTTPS credential injection. Created empty here; populated by `cdev-broker`
# and the broker's first run. Never holds anything if the broker is unused.
BROKER_STORE="${XDG_CONFIG_HOME:-$HOME/.config}/claude-devcontainer/${PROJECT_NAME}-${VOLUME_SUFFIX}"
mkdir -p "${BROKER_STORE}/mitmproxy"

# ── 3c-i. Host-owned container definition (must match run.sh container_dir) ────
# The devcontainer.json, Dockerfile and the scripts baked into the image live
# HERE, outside the project tree, not in the agent-writable workspace. run.sh
# launches with `--override-config "${CONTAINER_DIR}/devcontainer.json"`, so a
# rogue agent rewriting an in-workspace .devcontainer/ (initializeCommand on the
# host, dropping --runtime=sysbox-runc, mounting the host root, …) has no effect:
# the CLI never reads it. The Docker build context resolves relative to the
# devcontainer.json location, so the COPY sources are host-owned too.
CONTAINER_DIR="${BROKER_STORE}/container"

# ── 3c-ii. Claude Code version ───────────────────────────────────────────────
# Pinned into the image as a build arg so rebuilds are reproducible instead of
# silently pulling whatever npm currently calls "latest". `cdev-rebuild` bumps
# the pin to npm's latest before building. Re-running setup takes the newest of
# the existing pin, the host's claude, and the default, so it never downgrades
# a pin a rebuild already bumped.
CLAUDE_CODE_DEFAULT_VERSION="2.1.185"
if [[ -z "$CLAUDE_CODE_VERSION" ]]; then
  _cc_candidates=("$CLAUDE_CODE_DEFAULT_VERSION")
  _cc_pin=$(sed -nE 's/.*"CLAUDE_CODE_VERSION": "([0-9]+\.[0-9]+\.[0-9]+)".*/\1/p' \
    "${CONTAINER_DIR}/devcontainer.json" 2>/dev/null || true)
  [[ -n "$_cc_pin" ]] && _cc_candidates+=("$_cc_pin")
  if command -v claude >/dev/null 2>&1; then
    _cc_host=$(claude --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)
    [[ -n "$_cc_host" ]] && _cc_candidates+=("$_cc_host")
  fi
  CLAUDE_CODE_VERSION=$(printf '%s\n' "${_cc_candidates[@]}" | sort -V | tail -1)
fi
[[ "$CLAUDE_CODE_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
  || err "Invalid Claude Code version: $CLAUDE_CODE_VERSION (expected x.y.z)"
info "Claude Code: ${CLAUDE_CODE_VERSION}"

# ── 3d. Shared container Claude home (host-only; must match run.sh CLAUDE_HOME_STORE)
# The container's OWN persistent Claude login lives here, mounted read-write at
# /root/.claude. Shared across every project so you log in once. Decoupled from
# the host's own OAuth grant: its token refresh / logout never touches the host's.
CLAUDE_HOME_STORE="${XDG_CONFIG_HOME:-$HOME/.config}/claude-devcontainer/claude-home"
mkdir -p "${CLAUDE_HOME_STORE}"

# ── 3d-i. Shared npm cache (host-only, global, not per project) ──────────
# npm's cache dir for the root user (remoteUser is root; the Dockerfile installs
# Node + runs `npm install -g @anthropic-ai/claude-code`, and postCreateCommand
# runs `npm install`). Shared across every project, exactly like
# CLAUDE_HOME_STORE above, so a package fetched once is cached for every other
# project too. npm verifies each cached tarball's integrity hash before reuse,
# so one project cannot poison another through the cache. The cost is disk
# growth, as with the other global stores here.
NPM_CACHE_STORE="${XDG_CONFIG_HOME:-$HOME/.config}/claude-devcontainer/npm-cache"
mkdir -p "${NPM_CACHE_STORE}"

# ── 3d-ii. Shared Playwright browser cache (host-only, global) ───────────────
# The Playwright MCP server downloads Chromium on first use into
# ~/.cache/ms-playwright. Same sharing rationale as NPM_CACHE_STORE: mounted
# read-write so the download happens once and every project/container reuses
# it afterward instead of re-fetching on every rebuild.
PLAYWRIGHT_CACHE_STORE="${XDG_CONFIG_HOME:-$HOME/.config}/claude-devcontainer/playwright-cache"
mkdir -p "${PLAYWRIGHT_CACHE_STORE}"

# ── 3e. Host-authored methods, mounted read-only (see README "Session isolation")
# Named exception to "host ~/.claude never enters the container": these six
# dirs only, one at a time, read-only, never the ~/.claude root, so auth/
# session files are never reachable this way. Skipped if absent, so a host
# without them gets no mount (and no dir created on the host).
# plugins/ excluded: already shared via CLAUDE_HOME_STORE + settings.json, and
# Claude writes into plugins/cache + plugins/data at runtime (read-only would break it).
# hooks/ excluded: it holds the host's Bash guard, which stays out of the container.
HOST_CLAUDE="${HOST_CLAUDE:-$HOME/.claude}"
CLAUDE_METHOD_DIRS=(commands agents skills rules workflows output-styles)
METHOD_MOUNTS_JSON=""
for _d in "${CLAUDE_METHOD_DIRS[@]}"; do
  [[ -d "${HOST_CLAUDE}/${_d}" ]] || continue
  METHOD_MOUNTS_JSON+=$(printf ',\n    "source=%s/%s,target=/root/.claude/%s,type=bind,readonly=true"' \
    "${HOST_CLAUDE}" "${_d}" "${_d}")
done

# Some skill managers store skill content in ~/.agents/skills and leave only a
# relative symlink (../../.agents/skills/<name>) under ~/.claude/skills. Mount
# the same host path at the same container path so those symlinks still
# resolve. Otherwise they're dangling inside the container (~/.agents is
# never mounted anywhere else).
HOST_AGENTS_SKILLS="${HOME}/.agents/skills"
if [[ -d "${HOST_AGENTS_SKILLS}" ]]; then
  METHOD_MOUNTS_JSON+=$(printf ',\n    "source=%s,target=/root/.agents/skills,type=bind,readonly=true"' \
    "${HOST_AGENTS_SKILLS}")
fi

# Config repos (e.g. claude-config) that ~/.claude links into by absolute path
# (skills, rules, workflows, mods in CLAUDE_CODE_PLUGIN_DIRS) and that
# ~/.claude/CLAUDE.md imports as @~/…, colon-separated in CDEV_CLAUDE_CONFIG_DIRS.
# Each is mounted read-only at its host path, and at /root/<path under $HOME> so
# the @~/… imports resolve too. Read-only, because the host runs their code.
IFS=: read -r -a CLAUDE_CONFIG_DIRS <<< "${CDEV_CLAUDE_CONFIG_DIRS-$HOME/Projects/claude-config}"
for _c in "${CLAUDE_CONFIG_DIRS[@]}"; do
  [[ -n "$_c" && -d "$_c" ]] || continue
  METHOD_MOUNTS_JSON+=$(printf ',\n    "source=%s,target=%s,type=bind,readonly=true"' "$_c" "$_c")
  if [[ "$_c" == "$HOME"/* && "$HOME" != /root ]]; then
    METHOD_MOUNTS_JSON+=$(printf ',\n    "source=%s,target=/root/%s,type=bind,readonly=true"' \
      "$_c" "${_c#"$HOME"/}")
  fi
done

# keybindings.json is a single file, not one of CLAUDE_METHOD_DIRS above. Mount
# it the same read-only way so host keybinding customizations apply in the
# container too.
if [[ -f "${HOST_CLAUDE}/keybindings.json" ]]; then
  METHOD_MOUNTS_JSON+=$(printf ',\n    "source=%s/keybindings.json,target=/root/.claude/keybindings.json,type=bind,readonly=true"' \
    "${HOST_CLAUDE}")
fi

# The host status line (e.g. claude-statusbar's `cs`) is a host binary that the
# copied settings.json names by absolute path, so the container needs that exact
# path to exist. Mount the binary read-only at the same path it has on the host.
# Only paths under $HOME qualify: a system path (`bash -c …`, /usr/bin/…) would
# shadow a binary the image already provides.
if [[ -f "${HOST_CLAUDE}/settings.json" ]] && command -v node >/dev/null 2>&1; then
  HOST_STATUSLINE_BIN=$(node -e '
    const fs = require("fs");
    const [src, home] = process.argv.slice(1);
    try {
      const s = JSON.parse(fs.readFileSync(src, "utf8")).statusLine || {};
      if (s.type !== "command" || typeof s.command !== "string") process.exit(0);
      let bin = s.command.trim().split(/\s+/)[0].replace(/^["'"'"']|["'"'"']$/g, "");
      if (bin.startsWith("~/")) bin = home + bin.slice(1);
      if (bin.startsWith(home + "/")) process.stdout.write(bin);
    } catch {}
  ' "${HOST_CLAUDE}/settings.json" "$HOME" 2>/dev/null) || HOST_STATUSLINE_BIN=""
  if [[ -n "$HOST_STATUSLINE_BIN" && -x "$HOST_STATUSLINE_BIN" && -f "$HOST_STATUSLINE_BIN" ]]; then
    METHOD_MOUNTS_JSON+=$(printf ',\n    "source=%s,target=%s,type=bind,readonly=true"' \
      "$HOST_STATUSLINE_BIN" "$HOST_STATUSLINE_BIN")
  fi
fi

info "Project : $PROJECT_NAME  ($PROJECT_DIR)"
if [[ "$FILES_ONLY" == false ]]; then
  info "Distro  : $DISTRO_ID ($PKG_FAMILY, $ARCH_RAW)"
  info "Node.js : $NODE_VERSION  |  Sysbox : $SYSBOX_VERSION  |  Ports : standard set${PORT:+ + $PORT} → free host ports"
else
  info "Node.js : $NODE_VERSION  |  Ports : standard set${PORT:+ + $PORT} → free host ports  (files-only mode, host install skipped)"
fi

# ── 4. Install Sysbox on the host (skipped if already present) ────────────────

# Releases live on GitHub. Upstream dropped the `-0` build suffix from artifact
# names in v0.6.7, so probe the current name first and fall back to the older one,
# which keeps --sysbox-version working across the rename.
install_sysbox_deb() {
  local base="https://github.com/nestybox/sysbox/releases/download/v${SYSBOX_VERSION}"
  local deb url=""
  for deb in "sysbox-ce_${SYSBOX_VERSION}.linux_${DEB_ARCH}.deb" \
             "sysbox-ce_${SYSBOX_VERSION}-0.linux_${DEB_ARCH}.deb"; do
    if curl -fsIL -o /dev/null "${base}/${deb}"; then url="${base}/${deb}"; break; fi
  done
  [[ -n "$url" ]] \
    || err "No Sysbox ${SYSBOX_VERSION} .deb for ${DEB_ARCH} published at ${base}"
  local tmp; tmp=$(mktemp --suffix=.deb)
  trap 'rm -f "$tmp"' RETURN
  info "Downloading $deb..."
  curl -fsSL --progress-bar "$url" -o "$tmp"
  verify_checksum "$tmp" "$url" "$deb"
  info "Installing (requires sudo)..."
  sudo apt-get install -y "$tmp"
}

install_sysbox_rpm() {
  local rpm="sysbox-ce-${SYSBOX_VERSION}-0.linux.${RPM_ARCH}.rpm"
  local url="https://github.com/nestybox/sysbox/releases/download/v${SYSBOX_VERSION}/${rpm}"
  curl -fsIL -o /dev/null "$url" \
    || err "Sysbox ${SYSBOX_VERSION} publishes .deb packages only, no RPM for ${RPM_ARCH}.
Build from source: https://github.com/nestybox/sysbox/blob/master/docs/developers-guide/build.md"
  local tmp; tmp=$(mktemp --suffix=.rpm)
  trap 'rm -f "$tmp"' RETURN
  info "Downloading $rpm..."
  curl -fsSL --progress-bar "$url" -o "$tmp"
  verify_checksum "$tmp" "$url" "$rpm"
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
  warn "Installing via the community AUR package 'sysbox-ce-bin'."
  # Building an AUR package runs its PKGBUILD as code. Only skip the review
  # prompt under --force; otherwise let the helper show the PKGBUILD first.
  local confirm=()
  [[ "$FORCE" == true ]] && confirm=(--noconfirm)
  if command -v yay >/dev/null 2>&1; then
    yay -S "${confirm[@]}" sysbox-ce-bin
  elif command -v paru >/dev/null 2>&1; then
    paru -S "${confirm[@]}" sysbox-ce-bin
  else
    err "No AUR helper found (tried yay, paru). Install one first.
AUR page: https://aur.archlinux.org/packages/sysbox-ce-bin"
  fi

  # The AUR package tracks upstream on its own schedule, so it can land a version
  # below the Docker 29 floor (see SYSBOX_DEFAULT_VERSION).
  local got
  got=$(sysbox-runc --version 2>/dev/null | awk '/^\tversion:/{print $2}')
  if [[ -n "$got" ]] && ! printf '%s\n%s\n' "$SYSBOX_DEFAULT_VERSION" "$got" | sort -VC; then
    warn "AUR installed Sysbox ${got}, older than the ${SYSBOX_DEFAULT_VERSION} needed for Docker 29+."
    warn "Containers will fail to start with: namespace {\"time\" \"\"} does not exist"
    warn "Fix: build sysbox-ce-bin from a PKGBUILD bumped to ${SYSBOX_DEFAULT_VERSION}."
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

# IPv4 nameservers to pin for containers: the default saved by install.sh, else
# the live host resolver. IPv6/link-local/loopback are dropped, because inheriting them
# breaks DNS inside the container's network namespace.
_dns_servers() {
  local conf="${XDG_CONFIG_HOME:-$HOME/.config}/claude-devcontainer/dns.conf"
  if [[ -r "$conf" ]]; then
    awk '$1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && $1 !~ /^127\./ {print $1}' "$conf"
  else
    local f=/etc/resolv.conf
    [[ -r /run/systemd/resolve/resolv.conf ]] && f=/run/systemd/resolve/resolv.conf
    awk '/^[[:space:]]*nameserver/ && $2 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && $2 !~ /^127\./ {print $2}' "$f"
  fi
}

# Pin the same IPv4 nameservers as Docker's daemon-wide DNS, so IMAGE BUILDS
# resolve too. The container's runArgs --dns only covers the runtime container;
# `docker build` uses the daemon's DNS, which is the (possibly poisoned) host
# resolv.conf otherwise. That's what hangs a build for minutes on a dead
# IPv6 link-local nameserver. Merges into /etc/docker/daemon.json (other keys
# preserved) and restarts Docker only when the value actually changes.
pin_docker_dns() {
  local servers daemon="/etc/docker/daemon.json" current merged
  servers=$(_dns_servers | paste -sd, -)
  [[ -z "$servers" ]] && { info "No IPv4 DNS to pin for Docker builds; skipping."; return 0; }

  current=$(sudo cat "$daemon" 2>/dev/null || echo '{}')
  merged=$(DNS="$servers" CUR="$current" node -e '
    let j={}; try { j = JSON.parse(process.env.CUR || "{}"); } catch { j = {}; }
    const want = process.env.DNS.split(",");
    if (JSON.stringify(j.dns || []) === JSON.stringify(want)) { console.log("UNCHANGED"); process.exit(0); }
    j.dns = want; process.stdout.write(JSON.stringify(j, null, 2) + "\n");
  ' 2>/dev/null) || { warn "Could not compute Docker daemon DNS config; skipping."; return 0; }

  [[ "$merged" == "UNCHANGED" ]] && { success "Docker daemon DNS already pinned (${servers})."; return 0; }

  info "Pinning Docker daemon DNS for image builds: ${servers}  (→ ${daemon})"
  if [[ "$FORCE" != true ]]; then
    read -rp "Write it and restart Docker now? Running containers will stop. [y/N] " _c
    [[ "${_c,,}" == y* ]] || { warn "Skipped daemon DNS pin. Image builds may hang on DNS until set."; return 0; }
  fi
  printf '%s' "$merged" | sudo tee "$daemon" >/dev/null \
    || { warn "Could not write ${daemon}; skipping."; return 0; }
  restart_docker
  success "Docker daemon DNS pinned."
}

# Sysbox's post-install script restarts Docker to apply new network parameters.
# It requires ALL containers to be removed, including stopped ones, because
# even stopped containers hold network metadata that conflicts with Sysbox's
# network reconfiguration. This is a hard requirement of the Sysbox installer
# (it runs: docker rm $(docker ps -a -q) -f).
#
# Data safety: named volumes (Docker volumes) and bind mounts are NOT touched
# by docker rm; only each container's ephemeral writable layer is lost. Tools
# that keep persistent data in named volumes (ddev, for example) recreate their
# containers cleanly afterwards with all data intact.
remove_containers_for_sysbox() {
  local all
  all=$(docker ps -aq 2>/dev/null || true)
  [[ -z "$all" ]] && return 0

  warn "Sysbox requires ALL containers to be removed before Docker can restart."
  warn "Named volumes (database data, etc.) and bind-mounted project files are safe."
  warn "Only ephemeral container layers are lost. Recreate them afterwards (e.g. 'ddev start')."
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
    info "ddev detected. Running ddev poweroff..."
    ddev poweroff 2>/dev/null || true
  fi

  # docker rm -f handles running and stopped containers in one step (SIGKILL + remove).
  # Named volumes are preserved.
  all=$(docker ps -aq 2>/dev/null || true)
  if [[ -n "$all" ]]; then
    # shellcheck disable=SC2086
    docker rm -f $all
  fi

  info "Containers removed. Named volumes intact. Recreate your containers (e.g. 'ddev start')."
}

SYSBOX_INSTALLED=""
command -v sysbox-runc >/dev/null 2>&1 \
  && SYSBOX_INSTALLED=$(sysbox-runc --version 2>/dev/null | awk '/^\tversion:/{print $2}')

if [[ "$FILES_ONLY" == true ]]; then
  info "Files-only mode. Skipping the Sysbox host install."
elif docker info 2>/dev/null | grep -q "sysbox-runc" \
     && ! [[ "$SYSBOX_VERSION_EXPLICIT" == true && "$PKG_FAMILY" != arch \
             && -n "$SYSBOX_INSTALLED" && "$SYSBOX_INSTALLED" != "$SYSBOX_VERSION" ]]; then
  success "Sysbox ${SYSBOX_INSTALLED:-} already registered with Docker. Skipping host install."
else
  remove_containers_for_sysbox
  if [[ -n "$SYSBOX_INSTALLED" ]]; then
    info "Replacing Sysbox CE ${SYSBOX_INSTALLED} with ${SYSBOX_VERSION}..."
  else
    info "Sysbox not found. Installing Sysbox CE ${SYSBOX_VERSION}..."
  fi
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

# Pin Docker's daemon-wide DNS so image builds resolve (runArgs --dns below only
# covers the runtime container, not `docker build`). Host-install runs only.
[[ "$FILES_ONLY" == false ]] && pin_docker_dns

# ── 5. Guard against overwriting an existing container definition ─────────────
# The definition lives in the host-only store (CONTAINER_DIR), not the project.

if [[ -d "$CONTAINER_DIR" ]]; then
  if [[ "$FORCE" == true ]]; then
    warn "Container definition already exists. Overwriting (--force)."
  else
    warn "Container definition already exists for ${PROJECT_NAME} (${CONTAINER_DIR})"
    read -rp "Overwrite existing container files? [y/N] " CONFIRM
    [[ "${CONFIRM,,}" == "y" ]] || { info "Aborted. No files changed."; exit 0; }
  fi
fi

mkdir -p "$CONTAINER_DIR"

# ── 5b. Git identity for commits made inside the container ───────────────────
# The container runs as root with no .gitconfig, so without this every
# `git commit` inside the container fails with "Please tell me who you are".
# Captured at setup time from the project (falls back to global config) and
# passed as env vars; git reads GIT_AUTHOR_*/GIT_COMMITTER_* directly.

# Escape for a JSON string literal: backslash, then double-quote.
json_escape() {
  local s="${1//\\/\\\\}"
  printf '%s' "${s//\"/\\\"}"
}

GIT_NAME=$(git -C "$PROJECT_DIR" config --get user.name 2>/dev/null || true)
GIT_EMAIL=$(git -C "$PROJECT_DIR" config --get user.email 2>/dev/null || true)
GIT_ENV_JSON=""
if [[ -n "$GIT_NAME" && -n "$GIT_EMAIL" ]]; then
  info "Git identity inside container: ${GIT_NAME} <${GIT_EMAIL}>"
  GIT_ENV_JSON=$(cat <<JSON
  "containerEnv": {
    "GIT_AUTHOR_NAME": "$(json_escape "$GIT_NAME")",
    "GIT_AUTHOR_EMAIL": "$(json_escape "$GIT_EMAIL")",
    "GIT_COMMITTER_NAME": "$(json_escape "$GIT_NAME")",
    "GIT_COMMITTER_EMAIL": "$(json_escape "$GIT_EMAIL")"
  },
JSON
)
else
  warn "No git user.name/user.email found on host. Commits inside the container will need a manual identity."
fi

# ── 6. devcontainer.json ──────────────────────────────────────────────────────
# Uses <<EOF (unquoted) so bash expands $PROJECT_NAME, $NODE_VERSION,
# $CLAUDE_CODE_VERSION, $APP_PORTS_JSON, $VOLUME_NAME, $BROKER_STORE,
# $CLAUDE_HOME_STORE, $METHOD_MOUNTS_JSON and $GIT_ENV_JSON into absolute,
# host-owned values.
# remoteUser: "root" is required so Claude Code can manage the inner Docker daemon.
# Sysbox provides host isolation, so container-root does not mean host-root.
# Host ~/.claude root is NOT mounted (own login, no host auth/transcripts),
# except $METHOD_MOUNTS_JSON above, the named read-only method dirs.

info "Writing devcontainer.json..."

# Publish the standard port set (plus any --port extra) via "appPort", which the
# devcontainer CLI honors (it maps to `docker -p`). "forwardPorts" is a VS Code-only
# feature the CLI ignores, so it is NOT used here. The host port is left empty
# ("127.0.0.1::3000"), so Docker assigns a free ephemeral host port per container
# port, which lets several projects run at once without clashing on fixed host
# ports. `run.sh` prints the actual mapping each session. The explicit 127.0.0.1
# keeps publishing loopback-only (docker -p defaults to 0.0.0.0).
_app_ports=("${STD_PORTS[@]}")
[[ -n "$PORT" ]] && _app_ports+=("$PORT")
APP_PORTS_JSON=$(printf '%s\n' "${_app_ports[@]}" | sort -un \
  | while read -r p; do printf '    "127.0.0.1::%d",\n' "$p"; done)
APP_PORTS_JSON=${APP_PORTS_JSON%,}   # drop trailing comma from the last entry

# Pin the host's IPv4 nameservers as the container's runtime DNS (--dns), so it
# never inherits a poisoned host resolv.conf. _dns_servers is defined up top and
# shared with pin_docker_dns (which does the same for image builds).
DNS_RUNARGS_JSON=""
while IFS= read -r _ip; do
  [[ -n "$_ip" ]] || continue
  DNS_RUNARGS_JSON+=$(printf ',\n    "--dns=%s"' "$_ip")
done < <(_dns_servers)

# Some connections (PPPoE DSL, some VPNs) have a real path MTU below Ethernet's
# 1500, which Docker's default bridge doesn't know about. TCP then hangs on
# anything past a few small packets instead of failing fast. install.sh probes
# this into mtu.conf; only when it found actual clamping (not plain 1500) does
# the container get its own network at that MTU (created by run.sh) instead of
# the host-wide default bridge.
NET_RUNARGS_JSON=""
MTU_CONF="${XDG_CONFIG_HOME:-$HOME/.config}/claude-devcontainer/mtu.conf"
if [[ -r "$MTU_CONF" ]] && ! grep -qx 1500 "$MTU_CONF"; then
  NET_RUNARGS_JSON=$(printf ',\n    "--network=%s"' "$AGENT_NET_NAME")
fi

# Optional static resource caps baked into runArgs (docker run --cpus/--memory).
# Unset (default): no cap.
CPUS_RUNARGS_JSON=""
[[ -n "$CPUS" ]] && CPUS_RUNARGS_JSON=$(printf ',\n    "--cpus=%s"' "$CPUS")
MEMORY_RUNARGS_JSON=""
[[ -n "$MEMORY" ]] && MEMORY_RUNARGS_JSON=$(printf ',\n    "--memory=%s"' "$MEMORY")

cat > "${CONTAINER_DIR}/devcontainer.json" <<EOF
{
${GIT_ENV_JSON}
  "name": "${PROJECT_NAME}",
  "build": {
    "dockerfile": "${CONTAINER_DIR}/Dockerfile",
    "context": "${CONTAINER_DIR}",
    "args": {
      "NODE_VERSION": "${NODE_VERSION}",
      "CLAUDE_CODE_VERSION": "${CLAUDE_CODE_VERSION}"
    }
  },
  "runArgs": [
    "--runtime=sysbox-runc"${DNS_RUNARGS_JSON}${NET_RUNARGS_JSON}${CPUS_RUNARGS_JSON}${MEMORY_RUNARGS_JSON}
  ],
  "mounts": [
    "source=${VOLUME_NAME},target=/var/lib/docker,type=volume",
    "source=${CLAUDE_HOME_STORE},target=/root/.claude,type=bind,consistency=cached",
    "source=${NPM_CACHE_STORE},target=/root/.npm,type=bind,consistency=cached",
    "source=${PLAYWRIGHT_CACHE_STORE},target=/root/.cache/ms-playwright,type=bind,consistency=cached",
    "source=${BROKER_STORE}/mitmproxy,target=/usr/local/share/cdev-ca,type=bind,readonly=true"${METHOD_MOUNTS_JSON}
  ],
  "appPort": [
${APP_PORTS_JSON}
  ],
  "postCreateCommand": "bash -c '[ ! -f package.json ] || npm install'",
  "postStartCommand": "/usr/local/bin/cdev-start",
  "remoteUser": "root"
}
EOF

# ── 7. Dockerfile ─────────────────────────────────────────────────────────────
# Uses <<'EOF' (quoted) so bash expands nothing: Docker resolves ARG NODE_VERSION
# and the shell inside RUN resolves $(dpkg --print-architecture) etc. at build time.

info "Writing Dockerfile..."
cat > "${CONTAINER_DIR}/Dockerfile" <<'EOF'
FROM ubuntu:24.04
# Both passed from devcontainer.json build args (setup.sh owns the values).
ARG NODE_VERSION
ARG CLAUDE_CODE_VERSION
ENV DEBIAN_FRONTEND=noninteractive
# Tell Claude Code this is an isolated sandbox environment, allowing
# bypassPermissions mode to work even though the container runs as root.
# Sysbox provides the actual security boundary, not Claude's permission prompts.
ENV IS_SANDBOX=1
# Relocate .claude.json (the OAuth session) from $HOME into the already-shared
# /root/.claude bind mount, so logging in once in any container makes every
# other container (same or different project) already logged in, using this
# store's OWN grant, never the host's ~/.claude (which is never mounted).
ENV CLAUDE_CONFIG_DIR=/root/.claude
# Claude Code's own auto-updater self-modifies the global npm install at
# runtime, defeating the version pin above (reproducible images) and, if a
# container is killed mid-update, corrupting the install (bin/claude.exe left
# as the pre-postinstall stub, /usr/bin/claude symlink gone). Disable it.
ENV DISABLE_AUTOUPDATER=1

# ── System tools + Docker CE ──────────────────────────────────────────────────
RUN apt-get update && apt-get install -y ca-certificates curl gnupg lsb-release git \
       ripgrep jq less \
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

# ── Node.js via the NodeSource signed apt repo (version from build arg) ───────
# Mirrors the Docker CE setup above: add the key to a keyring and pin the repo
# with signed-by so apt verifies signatures, instead of piping NodeSource's
# setup script straight into bash.
RUN curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
       -o /etc/apt/keyrings/nodesource.asc \
  && chmod a+r /etc/apt/keyrings/nodesource.asc \
  && echo \
       "deb [signed-by=/etc/apt/keyrings/nodesource.asc] \
       https://deb.nodesource.com/node_${NODE_VERSION}.x nodistro main" \
       > /etc/apt/sources.list.d/nodesource.list \
  && apt-get update && apt-get install -y nodejs \
  && rm -rf /var/lib/apt/lists/*

# ── Playwright system deps (for the Playwright MCP server) ────────────────────
# OS-level libraries Chromium needs (fonts, gtk, nss, …) only, not the browser
# binary itself, which downloads lazily on first use into ~/.cache/ms-playwright,
# a bind-mounted host cache (PLAYWRIGHT_CACHE_STORE) so it survives rebuilds.
# Pinned like the rest of the image. Bump after testing: npm info playwright version
RUN npx -y playwright@1.64.1 install-deps chromium \
  && rm -rf /var/lib/apt/lists/*

# ── Claude Code CLI (version pinned via build arg for reproducible images) ────
RUN npm install -g @anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}

# ── Git inside the container ──────────────────────────────────────────────────
# - safe.directory '*': the workspace is bind-mounted with the host user's UID;
#   git as container root refuses to touch it ("dubious ownership") otherwise.
#   '*' is fine here because Sysbox isolates the whole container anyway.
# - core.hooksPath -> empty dir (layer A): repo hooks in .git/hooks do NOT run
#   for commits made inside the container, and the agent can't rely on hooks.
#   Best-effort: a repo-local core.hooksPath can override this; the hard stop
#   against hook write-through to the host is the read-only .git/hooks mask
#   applied at container start (see start-docker.sh).
RUN git config --system --add safe.directory '*' \
  && install -d -m 0755 /etc/git-hooks-disabled \
  && git config --system core.hooksPath /etc/git-hooks-disabled

# ── Git push guard ────────────────────────────────────────────────────────────
# /usr/local/bin precedes /usr/bin in PATH, so `git` resolves to the guard,
# which rejects `push` and execs the real git for everything else. A wrapper
# instead of a pre-push hook because hooks are bypassed by `git push
# --no-verify`. This is a guardrail against the agent pushing on its own, not
# a security boundary. The hard layer is that no push credentials (SSH keys,
# .git-credentials, credential helpers) ever enter the container.
COPY git-guard.sh /usr/local/bin/git
RUN chmod 0755 /usr/local/bin/git

# ── Container start script baked into the image (postStartCommand) ────────────
# Baked in from the host-owned build context (not the agent-writable workspace),
# so the agent cannot edit the script that applies the startup masks. The build
# context resolves relative to the host-owned devcontainer.json, so this COPY
# source is host-owned too.
COPY start-docker.sh /usr/local/bin/cdev-start
RUN chmod 0755 /usr/local/bin/cdev-start
EOF

# ── 7b. git-guard.sh ──────────────────────────────────────────────────────────
# Installed as /usr/local/bin/git in the image (see Dockerfile above).

info "Writing git-guard.sh..."
cat > "${CONTAINER_DIR}/git-guard.sh" <<'EOF'
#!/usr/bin/env bash
# git wrapper: blocks `git push` inside the devcontainer so changes are
# reviewed and pushed from the host. All other git commands pass through.
REAL_GIT=/usr/bin/git

# Find the first non-option argument (the subcommand), skipping global
# options that take a separate value argument.
sub=""
args=("$@")
i=0
while (( i < ${#args[@]} )); do
  case "${args[$i]}" in
    -C|-c|--git-dir|--work-tree|--namespace|--exec-path|--config-env) i=$((i + 2)) ;;
    -*) i=$((i + 1)) ;;
    *)  sub="${args[$i]}"; break ;;
  esac
done

if [[ "$sub" == "push" ]]; then
  echo "[devcontainer] git push is disabled inside this container." >&2
  echo "[devcontainer] Review the changes on the host, then push from there." >&2
  exit 1
fi
exec "$REAL_GIT" "$@"
EOF
chmod +x "${CONTAINER_DIR}/git-guard.sh"

# ── 8. start-docker.sh ────────────────────────────────────────────────────────

info "Writing start-docker.sh..."
cat > "${CONTAINER_DIR}/start-docker.sh" <<'EOF'
#!/usr/bin/env bash
# Runs on every container start (postStartCommand), baked into the image at
# /usr/local/bin/cdev-start from a host-owned build context.
# 1. Ensures a bypass Claude settings.json exists (host ~/.claude is NOT mounted).
# 2. Trusts the broker's mitmproxy CA (when the broker is configured).
# 3. Hardens .git: re-mounts hooks/config (and submodule gitdirs) read-only.
# 4. Starts the inner Docker daemon (Sysbox makes this safe; no --privileged).
set -euo pipefail

# ── Claude config ────────────────────────────────────────────────────────────
# The container keeps its OWN persistent Claude login in the read-write store
# mounted at /root/.claude (shared across projects). CLAUDE_CONFIG_DIR=/root/.claude
# (set in the Dockerfile) relocates .claude.json (which holds the OAuth session,
# not just .credentials.json) into that same mount, so logging in once in any
# container makes every other container already logged in. The host's ~/.claude is
# NOT mounted into the container at all. Host credentials (.credentials.json,
# .claude.json) and past-session transcripts (projects/, history, todos/) never
# enter the container, so a rogue agent cannot read or exfiltrate them and there
# is no in-container mask for it to lift. run.sh copies an allowlist of non-auth
# host PREFERENCES (settings.json with sandbox stripped + bypass forced, CLAUDE.md)
# into the store before the session starts; here we only guarantee that a bypass
# settings.json exists so the agent runs without permission prompts (Sysbox, not
# the prompts, is the boundary).
if [[ ! -f /root/.claude/settings.json ]]; then
  printf '{"permissions":{"defaultMode":"bypassPermissions"}}\n' > /root/.claude/settings.json
fi

if [[ -f /root/.claude/.credentials.json ]]; then
  echo "[devcontainer] Claude config ready (container keeps its own login)."
else
  echo "[devcontainer] No container login yet. Log in once with: claude"
fi

# ── Trust the broker's mitmproxy CA (HTTPS credential injection) ──────────────
# If the broker is configured, run.sh starts mitmproxy (which generates this CA)
# before the container comes up, so the cert is present here. Installing it into
# the system trust store covers curl/git/openssl/python; Node uses the
# NODE_EXTRA_CA_CERTS env var that run.sh passes into the session. Harmless no-op
# when the broker is unused (the mounted dir is empty).
if [[ -f /usr/local/share/cdev-ca/mitmproxy-ca-cert.pem ]]; then
  if cp /usr/local/share/cdev-ca/mitmproxy-ca-cert.pem \
        /usr/local/share/ca-certificates/cdev-mitm.crt 2>/dev/null \
     && update-ca-certificates >/dev/null 2>&1; then
    echo "[devcontainer] Trusted broker (mitmproxy) CA."
  fi
fi

# ── Protect the host-shared .git directory (layers B + C) ─────────────────────
# The workspace, including .git, is bind-mounted read-write from the host, and
# several git knobs make the HOST execute code on a plain commit/status/diff:
#   - .git/hooks/*                      (pre-commit, post-checkout, …)
#   - .git/config: core.fsmonitor, filter.*.clean/smudge, core.sshCommand,
#                  diff.*.command, core.hooksPath
# Re-mount both read-only so nothing in the container can plant a payload that
# fires later on the host. Guardrail, not a hard wall: container root holds
# CAP_SYS_ADMIN and could umount these. It still stops the non-malicious agent,
# generic prompt injection, and dependency postinstall scripts, and any bypass
# (a umount on a workspace path) shows in the session log.
# Cost: inside the container, `git config`, `git remote add` and submodule
# registration fail (commit/branch/diff/stash still work; identity comes via
# GIT_AUTHOR_*/GIT_COMMITTER_* env vars).
is_ro_mount() {
  findmnt -rno TARGET,OPTIONS 2>/dev/null \
    | awk -v t="$1" '$1==t {print $2}' | grep -qw ro
}
mask_ro() {
  local target="$1"
  [[ -e "$target" ]] || return 0
  is_ro_mount "$target" && return 0   # idempotent if postStart re-runs
  if mount --bind "$target" "$target" 2>/dev/null \
     && mount -o remount,ro,bind "$target" 2>/dev/null; then
    echo "[devcontainer] read-only: ${target#"$PWD"/}"
  else
    echo "[devcontainer] warning: could not protect ${target#"$PWD"/}"
  fi
}
mask_gitdir() { mask_ro "$1/hooks"; mask_ro "$1/config"; }
# Submodule gitdirs live at <gitdir>/modules/<name>/ (possibly nested). Mask each.
mask_modules() {
  [[ -d "$1/modules" ]] || return 0
  local h
  while IFS= read -r h; do mask_gitdir "${h%/hooks}"; done \
    < <(find "$1/modules" -type d -name hooks 2>/dev/null)
}

# Resolve the real gitdir even when .git is a file (worktree/submodule), not just
# a directory, so those repos are protected too.
gitdir=""
if [[ -d "${PWD}/.git" ]]; then
  gitdir="${PWD}/.git"
elif [[ -f "${PWD}/.git" ]]; then
  rel=$(sed -n 's/^gitdir: //p' "${PWD}/.git" | head -1)
  if [[ -n "$rel" ]]; then
    [[ "$rel" = /* ]] || rel="${PWD}/${rel}"
    gitdir="$rel"
  fi
fi

if [[ -n "$gitdir" && -d "$gitdir" ]]; then
  # A linked worktree's hooks/config live in the shared common dir (commondir),
  # not in its own gitdir; a submodule's gitdir holds its own. Mask both.
  common="$gitdir"
  if [[ -f "$gitdir/commondir" ]]; then
    crel=$(cat "$gitdir/commondir" 2>/dev/null)
    [[ -n "$crel" ]] && { [[ "$crel" = /* ]] || crel="${gitdir}/${crel}"; common="$crel"; }
  fi
  mask_gitdir "$common"
  [[ "$gitdir" != "$common" ]] && mask_gitdir "$gitdir"
  mask_modules "$common"
elif [[ -e "${PWD}/.git" ]]; then
  echo "[devcontainer] could not resolve .git dir. Skipping git hardening."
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

chmod +x "${CONTAINER_DIR}/start-docker.sh"

# ── 8b. Keep .env (secrets run.sh injects) out of the project's git history ──
# Only an existing .gitignore is amended; none is created.

GITIGNORE="${PROJECT_DIR}/.gitignore"
ensure_ignored() {
  local entry="$1" pattern="$2"
  grep -qE "$pattern" "$GITIGNORE" && return 0
  # guard against a final line without trailing newline
  [[ -s "$GITIGNORE" && -n $(tail -c1 "$GITIGNORE") ]] && echo >> "$GITIGNORE"
  printf '%s\n' "$entry" >> "$GITIGNORE"
  info "Added '${entry}' to .gitignore"
}

if [[ -f "$GITIGNORE" ]]; then
  ensure_ignored '.env' '^\.env$'
else
  warn "No .gitignore in ${PROJECT_DIR}. Make sure .env is not committed."
fi

# ── 8c. Keep container-created files editable on the host ────────────────────
# Sysbox mounts the workspace as an idmapped bind whose map is the identity
# across the container userns (on-disk uid N ↔ container uid N), so the session
# (which runs as container root, see remoteUser above) creates files owned by
# real host root. A default POSIX ACL granting the invoking user rwX makes every
# such file writable on the host anyway, and is inherited by container-created
# subdirectories, so it keeps applying as the tree grows. A default ACL also
# overrides the creating process's umask, so the container needs no umask
# change. The -m pass covers files that already exist.
_acl_user=$(id -un)
if setfacl -R -m "u:${_acl_user}:rwX" -d -m "u:${_acl_user}:rwX" "$PROJECT_DIR" 2>/dev/null; then
  info "Default ACL set. Files the container creates stay editable by ${_acl_user}."
else
  warn "Could not set ACLs on ${PROJECT_DIR} (no setfacl, or the filesystem lacks"
  warn "  ACL support). Files created inside the container will be owned by root"
  warn "  on the host and need 'sudo chown' before you can edit them."
fi

# ── 9. Summary ────────────────────────────────────────────────────────────────

success "Container definition written (host-only, outside the project):"
info "  ${CONTAINER_DIR}"
info "  devcontainer.json · Dockerfile · start-docker.sh · git-guard.sh"
info "  The agent-writable workspace never defines the container, so a rogue"
info "  .devcontainer/ in the project is ignored by 'cdev'."
echo ""
info "Named volume: ${VOLUME_NAME} (inner Docker image cache, survives rebuilds)."
echo ""
info "To open a Claude session:"
info "  ${SCRIPT_DIR}/run.sh --project-dir ${PROJECT_DIR}"
echo ""
info "Auth: first 'cdev' opens Claude in the container. Log in once there; it is"
info "  shared across projects. The host's own Claude login is never used."
