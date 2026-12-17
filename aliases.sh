#!/usr/bin/env bash
# aliases.sh: shell functions for claude-devcontainer.
# Source this file from ~/.bashrc or ~/.zshrc:
#
#   source ~/.local/share/claude-devcontainer/aliases.sh

# builtin cd skips any user cd() wrapper whose output (e.g. an ls after every
# change) would otherwise end up captured by the $(...) below.
_cdev_cd() { builtin cd "$@" || return; }

# Resolve the directory of this file (bash and zsh compatible)
_CDEV_DIR="$( _cdev_cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd )"

# Open a Claude Code session in the current (or given) project
cdev()        { "$_CDEV_DIR/run.sh" "$@"; }

# Set up a project's devcontainer for the first time
cdev-setup()  { "$_CDEV_DIR/setup.sh" "$@"; }

# Open a bash shell inside the container instead of Claude
cdev-shell()  { "$_CDEV_DIR/run.sh" --shell "$@"; }

# Rebuild the container image (e.g. to update Claude Code), then open Claude
cdev-rebuild(){ "$_CDEV_DIR/run.sh" --rebuild "$@"; }

# Stop the running container
cdev-stop()   { "$_CDEV_DIR/run.sh" --stop "$@"; }

# Log every devcontainer out of Claude (clears the shared container login)
cdev-logout() { "$_CDEV_DIR/run.sh" --logout "$@"; }

# Run the secret wizard over the current project's .env
cdev-broker() { "$_CDEV_DIR/run.sh" --broker-import "$@"; }

# Restore the current project's secret store from its host backup
cdev-broker-restore() { "$_CDEV_DIR/run.sh" --broker-restore "$@"; }

# List all running devcontainers and the project each belongs to
cdev-status() {
  docker ps --filter "label=devcontainer.local_folder" \
    --format 'table {{.Names}}\t{{.Status}}\t{{.Label "devcontainer.local_folder"}}'
}

# Stop every running devcontainer (all projects)
# xargs instead of unquoted expansion, because zsh does not word-split by default
cdev-stop-all() {
  local ids
  ids=$(docker ps -q --filter "label=devcontainer.local_folder")
  if [ -n "$ids" ]; then
    printf '%s\n' "$ids" | xargs docker stop
  else
    echo "No running devcontainers."
  fi
}

# Delete the project's container, inner Docker volume and image, after showing them and asking
cdev-purge()     { "$_CDEV_DIR/run.sh" --purge "$@"; }

# The same for every project
cdev-purge-all() { "$_CDEV_DIR/run.sh" --purge --all "$@"; }

# Show this command list
cdev-help() {
  cat <<'HELP'
claude-devcontainer commands:
  cdev           open Claude Code in the current project
  cdev-setup     write this project's container definition (host-only store)
  cdev-shell     open a bash session inside the container
  cdev-rebuild   rebuild the container image, then open Claude
  cdev-stop      stop the current project's container
  cdev-stop-all  stop every running devcontainer
  cdev-purge     list, then delete this project's container, volume and image
  cdev-purge-all the same for every project
  cdev-logout    log every devcontainer out of Claude (clears the shared login)
  cdev-status    list running devcontainers
  cdev-broker    run the secret wizard over this project's .env
  cdev-broker-restore  restore this project's secret store from backup
  cdev-help      show this list

All commands accept the flags of the underlying run.sh / setup.sh
(e.g. cdev --project-dir ~/code/myapp). See also: run.sh --help.
HELP
}
