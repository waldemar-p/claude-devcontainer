#!/usr/bin/env bash
# aliases.sh — shell functions for claude-devcontainer.
# Source this file from ~/.bashrc or ~/.zshrc:
#
#   source ~/.local/share/claude-devcontainer/aliases.sh

# Bypass the custom cd() from ~/.bash_profile that runs ls -la after every
# directory change — if used inside $(...), its output would be captured into
# the variable instead of just the pwd result.
_cdev_cd() { builtin cd "$@"; }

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
