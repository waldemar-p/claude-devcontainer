#!/usr/bin/env bash
# run.sh — daily driver: starts the Sysbox devcontainer for a project and opens
# a Claude Code session (or a shell) inside it. Run this whenever you want to
# work in the isolated environment.
#
# Prerequisites:
#   - Sysbox installed on the host  (run setup.sh once per machine)
#   - .devcontainer/ present in the project  (run setup.sh once per project)
#   - ANTHROPIC_API_KEY exported in your shell
#
# Usage:
#   ./run.sh                              # uses current directory, opens claude
#   ./run.sh --project-dir ~/code/myapp  # explicit project directory
#   ./run.sh --shell                      # open bash instead of claude
#   ./run.sh --rebuild                    # rebuild the image, then open claude
#   ./run.sh --stop                       # stop the running container
#   ./run.sh --help                       # show this message
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# ── Pinned CLI version ────────────────────────────────────────────────────────
# Bump after testing: npm info @devcontainers/cli version
DEVCONTAINER_CLI_VERSION="0.75.0"

# ── Update-check config ───────────────────────────────────────────────────────
UPDATE_CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/claude-devcontainer"
UPDATE_STAMP="${UPDATE_CACHE_DIR}/last-check"
UPDATE_INTERVAL=$((24 * 3600))   # check at most once per day

# ── Defaults ──────────────────────────────────────────────────────────────────

PROJECT_DIR="$PWD"
OPEN_SHELL=false
OPEN_STOP=false
OPEN_REBUILD=false

# ── Argument parsing ──────────────────────────────────────────────────────────

while [[ $# -gt 0 ]]; do
  case "$1" in
    --project-dir)
      [[ $# -gt 1 ]] || { printf 'Error: --project-dir requires an argument\n' >&2; exit 1; }
      PROJECT_DIR="$2"; shift 2 ;;
    --shell)       OPEN_SHELL=true;   shift ;;
    --stop)        OPEN_STOP=true;    shift ;;
    --rebuild)     OPEN_REBUILD=true; shift ;;
    --help)
      cat <<'HELP'
Usage: ./run.sh [OPTIONS]

Options:
  --project-dir DIR   Target project directory (default: current directory)
  --shell             Open a bash session instead of Claude Code
  --stop              Stop the running devcontainer
  --rebuild           Rebuild the container image, then open the session
  --help              Show this message

Prerequisites:
  - Sysbox installed on the host (run setup.sh once per machine)
  - .devcontainer/ present in the project (run setup.sh once per project)
  - Authenticated via Claude team account on the host (run claude once to log in)

Examples:
  ./run.sh                               open Claude in the current project
  ./run.sh --project-dir ~/code/myapp    open Claude in a specific project
  ./run.sh --shell                       open a bash session instead
  ./run.sh --rebuild                     rebuild image then open Claude
  ./run.sh --stop                        stop the running container
HELP
      exit 0
      ;;
    *) printf 'Unknown option: %s\n' "$1" >&2; exit 1 ;;
  esac
done

PROJECT_DIR=$(realpath "$PROJECT_DIR")

# ── Helpers ───────────────────────────────────────────────────────────────────

info()    { printf '\e[0;34m[run]\e[0m %s\n' "$*"; }
success() { printf '\e[0;32m[ok]\e[0m %s\n' "$*"; }
err()     { printf '\e[0;31m[err]\e[0m %s\n' "$*" >&2; exit 1; }
update()  { printf '\e[0;33m[update]\e[0m %s\n' "$*"; }

# Runs at most once per day. Spawns three background jobs in parallel
# (devcontainer CLI, Sysbox CE, Claude Code inside the container),
# waits for all, then prints any update notices as a group.
check_updates() {
  if [[ -f "$UPDATE_STAMP" ]]; then
    local last; last=$(cat "$UPDATE_STAMP" 2>/dev/null || echo 0)
    [[ "$last" =~ ^[0-9]+$ ]] || last=0
    (( $(date +%s) - last < UPDATE_INTERVAL )) && return 0
  fi

  info "Checking for software updates..."
  local tmp; tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' RETURN

  # @devcontainers/cli (host npm package)
  {
    local cur lat
    cur=$(devcontainer --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)
    lat=$(timeout 5 npm info @devcontainers/cli version 2>/dev/null || true)
    if [[ -n "$cur" && -n "$lat" && "$cur" != "$lat" ]]; then
      printf '@devcontainers/cli  %s → %s\n' "$cur" "$lat"
      printf '    npm install -g @devcontainers/cli@%s\n' "$lat"
    fi
  } > "${tmp}/devcon" 2>/dev/null &

  # Sysbox CE (host package, GitHub releases)
  {
    local cur lat
    cur=$(dpkg -l sysbox-ce 2>/dev/null | awk '/sysbox-ce/{print $3}' | sed 's/-.*//' | head -1 \
      || rpm -q sysbox-ce --queryformat '%{VERSION}' 2>/dev/null || true)
    if [[ -n "$cur" ]]; then
      lat=$(timeout 5 curl -fsSL https://api.github.com/repos/nestybox/sysbox/releases/latest \
        2>/dev/null | grep '"tag_name"' | sed 's/.*"v\([^"]*\)".*/\1/' || true)
      if [[ -n "$lat" && "$cur" != "$lat" ]]; then
        printf 'sysbox-ce  %s → %s\n' "$cur" "$lat"
        printf '    re-run: setup.sh --sysbox-version %s\n' "$lat"
      fi
    fi
  } > "${tmp}/sysbox" 2>/dev/null &

  # @anthropic-ai/claude-code (inside the devcontainer image)
  {
    local cur lat
    cur=$(timeout 10 devcontainer exec --workspace-folder "$PROJECT_DIR" -- \
      npm list -g --depth=0 @anthropic-ai/claude-code 2>/dev/null \
      | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)
    lat=$(timeout 5 npm info @anthropic-ai/claude-code version 2>/dev/null || true)
    if [[ -n "$cur" && -n "$lat" && "$cur" != "$lat" ]]; then
      printf '@anthropic-ai/claude-code  %s → %s\n' "$cur" "$lat"
      printf '    run with --rebuild to update\n'
    fi
  } > "${tmp}/claude" 2>/dev/null &

  wait || true

  local any=false
  for f in "${tmp}/devcon" "${tmp}/sysbox" "${tmp}/claude"; do
    if [[ -s "$f" ]]; then
      $any || { update "Updates available:"; any=true; }
      while IFS= read -r line; do
        update "  $line"
      done < "$f"
    fi
  done
  $any && echo ""

  mkdir -p "$UPDATE_CACHE_DIR"
  date +%s > "$UPDATE_STAMP"
}

# ── 0. Preflight ──────────────────────────────────────────────────────────────

[[ -d "$PROJECT_DIR" ]] \
  || err "Project directory does not exist: $PROJECT_DIR"

command -v docker >/dev/null 2>&1 \
  || err "Docker is not installed or not in PATH."

docker info >/dev/null 2>&1 \
  || err "Docker daemon is not running. Start it first: sudo systemctl start docker"

info "Project : $(basename "$PROJECT_DIR")  ($PROJECT_DIR)"

# ── 1. Stop mode (does not require devcontainer.json) ─────────────────────────

if [[ "$OPEN_STOP" == true ]]; then
  info "Looking for running devcontainer..."
  CONTAINER_ID=$(docker ps -q \
    --filter "label=devcontainer.local_folder=${PROJECT_DIR}" 2>/dev/null \
    | head -1 || true)
  if [[ -z "$CONTAINER_ID" ]]; then
    info "No running devcontainer found for $PROJECT_DIR."
  else
    docker stop "$CONTAINER_ID"
    success "Container stopped."
  fi
  exit 0
fi

# ── 2. Continue preflight for start/exec modes ────────────────────────────────

[[ -f "${PROJECT_DIR}/.devcontainer/devcontainer.json" ]] \
  || err "No .devcontainer/devcontainer.json found in $PROJECT_DIR
Run setup.sh first:  ${SCRIPT_DIR}/setup.sh --project-dir $PROJECT_DIR"

docker info 2>/dev/null | grep -q "sysbox-runc" \
  || err "Sysbox is not registered with Docker.
Run setup.sh to install it:  ${SCRIPT_DIR}/setup.sh"

# ── 3. Ensure @devcontainers/cli is installed ─────────────────────────────────

if ! command -v devcontainer >/dev/null 2>&1; then
  command -v npm >/dev/null 2>&1 \
    || err "npm is not installed. Install Node.js first: https://nodejs.org"
  info "Installing @devcontainers/cli@${DEVCONTAINER_CLI_VERSION}..."
  npm install -g "@devcontainers/cli@${DEVCONTAINER_CLI_VERSION}"
  success "@devcontainers/cli installed."
fi

# ── 3b. Rebuild mode ──────────────────────────────────────────────────────────

if [[ "$OPEN_REBUILD" == true ]]; then
  info "Rebuilding devcontainer image (this may take a few minutes)..."
  devcontainer build --workspace-folder "$PROJECT_DIR" \
    || err "devcontainer build failed — see output above."
  success "Image rebuilt."
fi

# ── 4. Start the container (no-op if already running) ────────────────────────

info "Starting devcontainer (building image on first run — this may take a few minutes)..."
# When stdout is captured via $(), devcontainer detects the missing TTY and routes
# all progress to stdout — leaving the terminal silent. Instead: merge stdout+stderr,
# strip spinner \r chars, show everything live via tee /dev/tty, and save to a temp
# file so we can extract the final JSON outcome line.
up_tmp=$(mktemp)
trap 'rm -f "$up_tmp"' EXIT
devcontainer up --workspace-folder "$PROJECT_DIR" 2>&1 \
  | tr -d '\r' | tee /dev/tty > "$up_tmp" \
  || err "devcontainer up failed — see output above."
UP_JSON=$(grep '"outcome"' "$up_tmp" | tail -1)

printf '%s\n' "$UP_JSON" | grep -q '"outcome":"success"' \
  || err "Container did not start successfully.
Result: $UP_JSON"

success "Container is up."

# ── 5. Software update notifications (once per day) ───────────────────────────
check_updates

# ── 6. Open Claude Code (or a shell) inside the container ────────────────────

if [[ "$OPEN_SHELL" == true ]]; then
  info "Opening bash session inside container..."
  devcontainer exec --workspace-folder "$PROJECT_DIR" -- bash -l
else
  info "Opening Claude Code session inside container..."
  # claude runs as an interactive TUI — devcontainer exec inherits the calling
  # terminal's TTY, so colours and keyboard input work normally.
  # If you see display issues, use --shell to inspect the environment first.
  devcontainer exec --workspace-folder "$PROJECT_DIR" --remote-env IS_SANDBOX=1 -- claude
fi
