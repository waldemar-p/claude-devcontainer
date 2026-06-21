# claude-devcontainer

Isolated Claude Code sessions inside a [Sysbox](https://github.com/nestybox/sysbox) devcontainer with full Docker-in-Docker support and auto-approved tool calls.

## How it works

- **`setup.sh`** — one-time per machine/project: installs Sysbox on the host and writes `.devcontainer/` files into a target project directory.
- **`run.sh`** — daily driver: starts the container and opens a Claude Code session (or a shell). Checks for software updates once per day.
- Authentication uses your existing Claude team account. Credentials are synced from `~/.claude` on the host into the container on every start — no API key required.

## Prerequisites

- Linux host (Debian/Ubuntu, Fedora/RHEL/Rocky, or Arch)
- [Docker Engine](https://docs.docker.com/engine/install/) installed and running
- Claude Code installed and authenticated on the host (`claude` — log in once via your team account)

## Installation

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/waldemar-p/claude-devcontainer/main/install.sh)
```

This clones the repo to `~/.local/share/claude-devcontainer` and wires the shell aliases into `~/.zshrc` / `~/.bashrc`. Then reload your shell:

```bash
source ~/.zshrc   # or ~/.bashrc
```

## Quick start

```bash
# 1. Set up a project (once per project)
cdev-setup --project-dir ~/code/myapp

# 2. Open a Claude session
cd ~/code/myapp && cdev
```

## Aliases

| Command | Description |
|---------|-------------|
| `cdev` | Open Claude Code in the current project |
| `cdev-setup` | Write `.devcontainer/` files into the current project |
| `cdev-shell` | Open a bash session inside the container |
| `cdev-rebuild` | Rebuild the container image, then open Claude |
| `cdev-stop` | Stop the running container |

All aliases accept the same flags as the underlying scripts.

## run.sh flags

| Flag | Description |
|------|-------------|
| `--project-dir DIR` | Target project (default: current directory) |
| `--shell` | Open bash instead of Claude Code |
| `--stop` | Stop the running container |
| `--rebuild` | Rebuild the image before starting |
| `--help` | Show usage |

## setup.sh flags

| Flag | Description |
|------|-------------|
| `--project-dir DIR` | Target project (default: current directory) |
| `--port PORT` | Port to forward from the container (default: `3000`) |
| `--node-version N` | Node.js major version (default: auto-detected from host) |
| `--sysbox-version X.Y.Z` | Sysbox CE version (default: latest from GitHub) |
| `--force` | Overwrite existing `.devcontainer/` without prompting |
| `--help` | Show usage |

## Update checker

On first run each day, three checks run in parallel:

- `@devcontainers/cli` — host npm package
- `sysbox-ce` — host package vs. GitHub releases
- `@anthropic-ai/claude-code` — version inside the running container

If updates are found, a notice is printed before the session opens. Run `cdev-rebuild` to apply a Claude Code update.

## Named volumes

Each project gets a dedicated Docker volume for its inner image cache, named `<project>-<path-hash>-docker-data`. The hash disambiguates projects that share the same directory basename. Volumes persist across container rebuilds.
