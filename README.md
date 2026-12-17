# claude-devcontainer

Isolated Claude Code sessions inside a [Sysbox](https://github.com/nestybox/sysbox) devcontainer with full Docker-in-Docker support and Claude in auto mode.

Inside the container, Claude runs as container root in auto mode (a check approves or refuses each tool call without a prompt; bypass mode is disabled) and with its own inner Docker daemon. **Sysbox is the security boundary, not Claude's prompts.** Container root maps to an unprivileged user on the host, so a misbehaving session cannot touch the host system.

## Components

| File | Role |
|------|------|
| `setup.sh` | One-time: installs Sysbox on the host (once per machine) and writes the container definition into a host-only store (once per project) |
| `run.sh` | Daily driver: starts the container, runs the secret broker, injects `.env`, opens Claude Code or a shell |
| `aliases.sh` | Shell shortcuts (`cdev`, `cdev-setup`, …) |
| `broker/` | Local secret broker: `wizard.mjs` (per-var setup), `lib.mjs` (shared logic), `recipes.json` (provider routing), `mitm-inject.py` (HTTPS injection addon), `render.mjs` (runtime config). See [Brokered secrets](#brokered-secrets-advanced). |

`setup.sh` generates these files into a host-only store (`~/.config/claude-devcontainer/<project>-<hash>/container/`), outside the agent-writable project tree. `run.sh` launches every container with `--override-config` pointing at this copy, so a rogue `.devcontainer/` placed in the workspace is ignored:

| File | Role |
|------|------|
| `devcontainer.json` | Container config: Sysbox runtime, mounts, published ports, resource caps, git identity |
| `Dockerfile` | Ubuntu 24.04 + Docker CE + Node.js + Claude Code + dev tools (ripgrep, jq, less) |
| `start-docker.sh` | Baked into the image as `/usr/local/bin/cdev-start`; runs on every container start: trusts the broker CA, hardens `.git`, starts the inner Docker daemon |
| `git-guard.sh` | Installed as `/usr/local/bin/git` in the image; blocks `git push` (see below) |

## Prerequisites

- Linux host (Debian/Ubuntu, Fedora/RHEL/Rocky, or Arch)
- [Docker Engine](https://docs.docker.com/engine/install/) installed and running
- Node.js + npm on the host (`run.sh` installs `@devcontainers/cli` if missing)
- A Claude account (team or individual). The container has its own login: on the first `cdev` you authenticate once inside the container. The host's own `claude` login (if any) is never used.

## Installation

Recommended: clone, then run the installer, so you can read `install.sh` before running it.

```bash
git clone https://github.com/waldemar-p/claude-devcontainer.git ~/.local/share/claude-devcontainer
~/.local/share/claude-devcontainer/install.sh
```

Or use the one-liner. Review the script first, since it runs with your shell's privileges:

```bash
curl -fsSL https://raw.githubusercontent.com/waldemar-p/claude-devcontainer/main/install.sh | less   # read it
bash <(curl -fsSL https://raw.githubusercontent.com/waldemar-p/claude-devcontainer/main/install.sh)   # then run it
```

Either way the installer clones (or updates) the repo at `~/.local/share/claude-devcontainer` and wires the shell aliases into `~/.zshrc` / `~/.bashrc`. Then reload your shell:

```bash
source ~/.zshrc   # or ~/.bashrc
```

## Quick start

```bash
# 1. Set up a project (once per project; installs Sysbox on first ever run)
cdev-setup --project-dir ~/code/myapp

# 2. Open a Claude session
cd ~/code/myapp && cdev
```

On the first `cdev` the container image is built (a few minutes) and you log in to Claude once inside the container. After that, sessions open in seconds and reuse that login.

While the container starts, `cdev` shows a live status line: a rough `~NN%` (elapsed time compared with the last successful start for this project), elapsed time, and the current step from the build/startup log. When the log stops growing, the line adds `(quiet Ns)`. A big `npm install` or image-layer pull can pause that long and still be fine. Every 30s of quiet, `cdev` runs one DNS probe inside the container and prints the result: *DNS OK, just slow* or *DNS failing, stuck on the network*. If no container exists yet, it reports that the image is still building. Full detail streams to a per-run log (path printed at start).

## Daily usage

- `cdev` opens a Claude session. When it ends, the container keeps running, so the next `cdev` is instant. Stop it with `cdev-stop` when you're done for the day. After a reboot, if Sysbox isn't running, `cdev` prompts to start it (`sudo systemctl start sysbox`).
- Edited `.env`? Exit the session and run `cdev` again. Variables are re-read and re-injected on every session start, with no container restart or rebuild.
- `cdev-rebuild` updates Claude Code to the latest npm release, rebuilds the image, then opens a session.
- `cdev-shell` opens plain bash in the same container for debugging, without Claude and without `.env` masking.
- `cdev-logout` logs every devcontainer out of Claude (clears the shared container login); the host is unaffected.
- Run your app inside the container and open it from the host browser. See [Accessing your dev server](#accessing-your-dev-server) below.

## Accessing your dev server

A standard set of popular dev-server ports is published for every project, so you never have to
reconfigure forwarding per project: 3000, 3001, 4200, 5000, 5173, 8000, 8080, 8888, 9000 (Node,
Angular, Flask/.NET, Vite, Django/FastAPI, Webpack/Java, Jupyter, PHP, …). Each is published to
a free host port that Docker picks, so you can run several projects at once without their
forwards clashing. `cdev` prints the mapping at startup:

```
[run] Forwarded ports (container → host, this session):
[run]     3000  → localhost:49712
[run]     5173  → localhost:49713
[run]     8000  → localhost:49714
```

Three things to know:

- Bind to `0.0.0.0`, not `127.0.0.1`. A server listening only on localhost inside the
  container isn't reachable from the host. Most frameworks need a flag: `vite --host`,
  `next dev -H 0.0.0.0`, `python3 -m http.server --bind 0.0.0.0`.
- Host ports change per session. Docker assigns a free port each run, which is what lets
  several projects run at once. Check the `cdev` startup output for the current mapping.
  Inside the session the mapping is in `$CDEV_PORTS` (e.g. `3000=localhost:49712 5173=localhost:49713`):
  run `echo $CDEV_PORTS` or ask Claude which host port a server is on.
- Need another port? Pass `--port N` to `setup.sh` (or `cdev-setup`) to publish one extra
  container port. It lands on a free host port like the rest.

## Container DNS

Containers otherwise inherit the host's `resolv.conf` verbatim. If your host picks up an
IPv6 link-local nameserver (`fe80::…%N`, e.g. from a router advertisement), that entry is
invalid inside the container's network namespace and breaks DNS entirely. The symptom is
Claude reporting `ECONNREFUSED api.anthropic.com` (and `curl` "could not resolve host") even
though the network is fine.

To prevent this, `cdev` pins the host's IPv4 nameservers into the container:

- `install.sh` detects them once, appends two public fallbacks (Quad9 `9.9.9.9`, DNS4EU
  `86.54.11.100`) so a router/ISP DNS outage doesn't kill container DNS, and saves the result
  to `~/.config/claude-devcontainer/dns.conf` (edit or delete to change). It keeps at most 3,
  because glibc only reads 3 `nameserver` lines.
- `setup.sh` bakes them into the project's container as `--dns=<ip>` (source: `dns.conf`, else
  the live host resolver). IPv6, link-local, and loopback (the systemd stub) entries are dropped.

The value is baked at setup time, so re-run `cdev-setup` if your host's IPv4 nameservers
change, then `cdev-rebuild` to recreate the container with the new setting. `runArgs` like
`--dns` only apply when the container is *created*, so a plain `cdev` that reuses an existing
container keeps the old value.

## Container network MTU

Some connections (PPPoE DSL, some VPNs) have a real path MTU below Ethernet's 1500, which
Docker's default bridge doesn't know about. TCP then hangs on anything past a few small
packets instead of failing fast (symptom: Claude replies once, then hangs on the next request).
`install.sh` probes this once (a DF-flagged ping) and saves it to
`~/.config/claude-devcontainer/mtu.conf`. When it's below 1500, `setup.sh` gives the project's
container its own Docker network pinned to that MTU (`run.sh` creates it). At 1500 the
container stays on Docker's default bridge.

## Resource caps

By default the container has no CPU or memory limit; it can use as much of the host as any
other process. Pass `--cpus N` / `--memory SIZE` to `setup.sh` (or `cdev-setup`) to bake static
`docker run --cpus=N` / `--memory=SIZE` caps into the container definition, e.g.:

```bash
cdev-setup --cpus 2 --memory 4g --project-dir ~/code/myapp
```

Like `--dns` and the MTU `--network`, these are `runArgs`, so they only apply when the container
is *created*. Re-run `cdev-setup` then `cdev-rebuild` to change or remove a cap on an existing
container, or run `cdev-rebuild --regen-config` to do both in one step. Re-specify `--cpus`,
`--memory` and `--port` each time you regenerate; they aren't persisted.

## Commands

| Command | Description |
|---------|-------------|
| `cdev` | Open Claude Code in the current project |
| `cdev-setup` | Write the current project's container definition (into the host-only store) |
| `cdev-shell` | Open a bash session inside the container |
| `cdev-rebuild` | Update Claude Code, rebuild the container image, then open Claude |
| `cdev-stop` | Stop the current project's container |
| `cdev-stop-all` | Stop every running devcontainer |
| `cdev-purge` | List the current project's container, volume and image, ask, then delete them: see [Purging](#purging) |
| `cdev-purge-all` | The same for every project |
| `cdev-logout` | Log every devcontainer out of Claude (clears the shared login) |
| `cdev-status` | List running devcontainers and their projects |
| `cdev-broker` | Run the secret wizard over this project's `.env` |
| `cdev-broker-restore` | Restore this project's secret store from its host backup |
| `cdev-help` | Show the command list |

All commands accept the flags of the underlying scripts.

### run.sh flags

| Flag | Description |
|------|-------------|
| `--project-dir DIR` | Target project (default: current directory) |
| `--shell` | Open bash instead of Claude Code |
| `--stop` | Stop the running container |
| `--rebuild` | Bump the Claude Code pin to npm's latest and rebuild the image before starting |
| `--broker-import` | Run the secret wizard over this project's `.env` |
| `--broker-restore` | Restore this project's secret store from its host backup |
| `--regen-config` | Rewrite the container definition (`setup.sh --force --files-only`) before starting/rebuilding |
| `--purge` | Delete the project's container, sidecars, networks, volume and image: see [Purging](#purging) |
| `--all` | With `--purge`: every project that has a container definition |
| `--backups` | With `--purge`: also the git bundles of the unattended plan runs |
| `--force` | Skip confirmation prompts (`--broker-restore`, `--purge`) |
| `--no-broker-prompt` | Don't auto-launch the secret wizard for unhandled `.env` vars |
| `--headless FILE` | Run the `plan-run` workflow unattended with the args in `FILE` (a JSON file inside the project, as `/plan-run` writes it): see [Unattended plan runs](#unattended-plan-runs) |
| `--help` | Show usage |

### Purging

`cdev-purge` frees the space of a project you won't need soon. It lists what it would delete with the sizes, then asks. Without a terminal it only lists; `--force` deletes without asking.

- **Deleted**: the container, also a stopped one, the broker's sidecars, the project's networks, the image, and the inner Docker volume with the images, containers and **databases** in it.
- **Kept**: the project folder, the container definition, the secrets, the Claude login, and the npm and Playwright caches all projects share. The git bundles of unattended plan runs go only with `--backups`.

A project without a container definition is refused, since other tools such as VS Code label their devcontainers the same way. The next `cdev` works without a new setup, but builds the image again. A project with an open Claude session is skipped; end the session or run `cdev-stop` first.

### install.sh flags

| Flag | Description |
|------|-------------|
| `--ssh` | Clone via SSH (`git@github.com:…`) instead of HTTPS |
| `--url=URL` | Clone from a custom repository URL |

### setup.sh flags

| Flag | Description |
|------|-------------|
| `--project-dir DIR` | Target project (default: current directory) |
| `--port PORT` | Publish one extra container port on top of the [standard set](#accessing-your-dev-server) (to a free host port Docker picks) |
| `--cpus N` | CPU limit for the container (`docker run --cpus`), e.g. `2` or `1.5` (default: no cap) |
| `--memory SIZE` | Memory limit for the container (`docker run --memory`), e.g. `512m` or `4g` (default: no cap) |
| `--node-version N` | Node.js major version (default: auto-detected from host) |
| `--sysbox-version X.Y.Z` | Sysbox CE version to install, replacing a different installed version on Debian/RPM hosts (default: pinned, checksum-verified) |
| `--allow-unverified-sysbox` | Permit installing a `--sysbox-version` with no repo-pinned or upstream checksum (default: refuse) |
| `--force` | Overwrite an existing container definition without prompting |
| `--files-only` | Only write the container definition; skip Sysbox install and Docker checks (used by `test.sh`) |
| `--help` | Show usage |

## Unattended plan runs

`run.sh --headless <args-file>` runs the `plan-run` workflow in the container without a prompt or a terminal, in auto mode. The args file is the workflow's input as `/plan-run` agrees it on the host; it must lie inside the project, and its `repo` and `planRoot` too, since only the project is mounted.

1. Before the container starts, every repo the args name (`repo`, `planRoot`) is bundled with all its refs into `~/.config/claude-devcontainer/<project>-<hash>/backups/<date>-<repo>.bundle`: the agent can delete `.git` objects in the shared working tree. A failed backup starts nothing. Restore with `git clone <bundle>` or `git fetch <bundle> 'refs/*:refs/*'`.
2. The args are copied to `<args>.container.json` with the host paths swapped for the container's: the project folder for `/workspaces/<name>`, `~/.claude` for `/root/.claude`, the scratch folder for `/tmp/plan-run-scratch`.
3. `claude -p` starts the workflow and ends with its result. Everything goes to `.claude/run/headless-<date>.log` in the project.
4. At the end, also after a timeout, `run.sh` ends what the run left running and stops the container, unless it ran before the run or another Claude session is open in it. The log's `Container:` line says which. Image and volume stay, so the next start is quick; `cdev-purge` deletes them.
5. `run.sh` ends with Claude's exit code and, when the host has `notify-send`, shows a notification, also after an early failure.

## What setup.sh changes in your project

- Writes the four files into the host-only store (`~/.config/claude-devcontainer/<project>-<hash>/container/`), outside the project tree, so the agent-writable workspace never defines the container. It prompts before overwriting an existing definition unless `--force`.
- Amends `.gitignore` (only if one exists): adds `.env` unless already present, since `.env` holds secrets `run.sh` injects into the container.
- Captures your git identity (`user.name` / `user.email`, project-local config wins over global) into the container's environment so commits made inside the container are attributed correctly.
- Sets a default ACL on the project directory so files the container creates stay editable by you on the host.

## Secrets / .env files

`run.sh` parses the project's `.env` on the host and pipes the variables into the container over stdin, so they never appear as command-line arguments or in the host's process list. Inside the container they are staged in a root-only file that the Claude session sources and deletes before Claude starts. For the rest of the session the secrets exist only in the process environment.

The `.env` path inside the container is also overlaid with an empty bind mount, so the file exists at the expected path but reads as empty.

Because injection happens per session, editing `.env` and re-running `cdev` refreshes the variables in an already-running container.

Shell sessions (`cdev-shell`) skip injection and masking so you can inspect the file if needed.

What plain `.env` should contain: non-sensitive defaults and per-project config. Claude can read its own process environment (`env`), so plainly-injected variables are visible to the agent *by design*. Masking keeps them off disk; it does not hide them from the session. For secrets the agent must not be able to read or exfiltrate, use the broker below.

## Brokered secrets (advanced)

Plain `.env` injection puts the secret in the agent's process environment, so the agent (or a prompt injection, or a compromised dependency) can read and exfiltrate it. The secret broker removes the secret from the container entirely: the real value lives only on the host, and the agent gets the *use* of it without ever holding it.

It runs two off-the-shelf tools as per-project sibling containers. A separate container's memory is unreadable to the agent, the same boundary Sysbox gives the host.

- **mitmproxy**: a forward proxy that injects the real credential into outbound HTTPS requests for allowlisted hosts only, and passes all other traffic through untouched. The agent gets `HTTPS_PROXY` + the proxy's CA and never holds the token. Injection is keyed on the real destination host, requires HTTPS, and requires the `Host` header to match that destination, so a request to a non-allowlisted host gets nothing, including one that spoofs an allowlisted `Host` header.
- **boky/postfix**: an SMTP relay. The app points its mailer at the relay with no credentials; the relay forwards to the real upstream (Mailtrap/SendGrid/…) with the credentials it holds.

Neither image needs anything installed on the host; they're pulled on first use.

### The wizard

An interactive wizard walks through every variable in `.env`, so nothing is silently ignored, and lets you choose per variable:

- **broker** it (when it matches a built-in recipe, e.g. Stripe, SendGrid, OpenAI, Anthropic, GitHub, or an SMTP group);
- **create a recipe** for an unknown secret: the wizard asks for the destination host(s), the HTTP header, and the injection scheme (`Bearer`, raw, or HTTP Basic), saves it for reuse, and brokers the variable;
- keep it **plain** (acknowledged; stays in `.env`, injected as a normal env var);
- **skip** it (decide later; it comes back next time).

```bash
cd ~/code/myapp
cdev-broker          # walk every .env var and decide what to do
cdev                 # broker starts automatically; app works unchanged
```

You rarely need to run `cdev-broker` by hand: `cdev` checks on every run and launches the wizard whenever `.env` has variables that haven't been handled yet (including ones you just added). Decisions are remembered, so handled variables aren't re-asked. Disable the auto-launch with `--no-broker-prompt` or `CDEV_NO_BROKER_PROMPT=1`.

When you broker a variable the wizard:
- moves the real value to a host-only store at `~/.config/claude-devcontainer/<project>-<hash>/secrets.env` (mode `0600`, outside any container mount);
- writes a manifest (`broker.manifest.json`) describing each secret's destination and injection method, and records your per-variable choices in `broker.decisions.json`;
- rewrites `./.env` in place so the container only ever sees placeholders and the broker's address. No `.env.bak` is written to the project tree, because a backup there would be bind-mounted and readable by the agent. The second host-only copy lives in the backup store (see below).

Recipes you create are saved to `~/.config/claude-devcontainer/recipes.custom.json` (honors `XDG_CONFIG_HOME`) and merged on top of the built-in `broker/recipes.json`, so a recipe defined once is reused across projects.

Edit `secrets.env` to rotate a value; no re-run needed (the next `cdev` re-syncs the backup).

The broker's per-project sidecar containers are named after the project (`cdev-mitm-<project>-<hash>` / `cdev-smtp-<project>-<hash>`), so they're easy to spot in `docker ps`. The agent devcontainer's own name is assigned by the devcontainer CLI from the folder.

### Store backup & restore

The host store is the only copy of your real secrets. Deleting it (an `rm`, a reimage, or moving the project so the path hash changes) loses them, since nothing is kept in the project tree. To guard against that, the store is mirrored to a second host-only copy:

- Default location: `~/.config/claude-devcontainer/_backups/<project-name>/` (a `backup.meta.json` records which absolute project path it belongs to). Override the base with `CDEV_BROKER_BACKUP_DIR`, e.g. to point it at a synced folder. It must be outside the project directory, because a backup inside would be agent-readable; `run.sh` refuses otherwise.
- Refreshed when the wizard brokers a secret and on every `cdev` run, copying only when contents changed (so manual edits and rotations to `secrets.env`, and new wizard decisions, are captured too).
- It is still a `0600` host-only file, never placed in the project tree or any container mount.

Restore is manual and content-aware:

```bash
cdev-broker-restore        # restore this project's store from its backup
```

It compares the backup with the current store. It errors if there's no backup, restores if the store is missing or empty, and reports "already matches" if they're identical. If they differ, it shows which keys are only in the backup and which only in the current store, then prompts before overwriting (`--force` skips the prompt). If a normal `cdev` notices the store is empty but a backup exists, it warns you to run this.

### What can and cannot be brokered

| `.env` content | Handling |
|---|---|
| SMTP creds (`MAIL_*` / `SMTP_*`) | SMTP relay; real creds held by postfix |
| HTTPS API tokens with a known provider | mitmproxy header injection |
| HTTPS API tokens, unknown provider | the wizard offers to create a recipe (destination host + header + scheme); until you do, it stays plain in `.env` |
| Local/throwaway DB creds | left as-is (a localhost-only dev credential is harmless if leaked) |
| In-process secrets (`SECRET_KEY_BASE`, `JWT_SECRET`, …) | cannot be brokered, because the app needs the raw value in memory; keep these to non-production values |

### What the broker does not prevent

The broker keeps the credential out of the agent's reach, but the agent can still use the capability during a session. While the agent can ask the broker to send a request, a compromised agent can too (the *confused-deputy* problem). A brokered Stripe key can't be exfiltrated, but the agent can still make Stripe calls within that key's scope while the session is live. Limit the damage with least-privilege or test-tier keys and short-lived tokens. DB and SSH credentials are not brokered.

The broker's conversion logic and injection/no-leak behavior are unit-tested (`test.sh`). The container orchestration (sibling containers, network, CA trust) needs a live Docker host to test end to end.

## Blocking `git push`

The image installs a wrapper at `/usr/local/bin/git` that rejects `git push` with a notice and passes every other git command through. Workflow: Claude commits inside the container, you review the result on the host (`git log -p`, `git diff`) and push yourself.

A wrapper is used instead of a `pre-push` hook because `git push --no-verify` skips hooks, and agents commonly use it. The wrapper is a guardrail, not a security boundary: code running as container root could bypass it. The hard layer is that the container never receives push credentials. No SSH keys, `.git-credentials`, or credential helpers are mounted or synced, so an authenticated push is impossible even if the wrapper is bypassed. Keep it that way: don't put push-capable tokens in `.env`.

## Protecting the shared `.git` directory

The workspace, including `.git`, is bind-mounted read-write, and several git settings make the host execute code on a routine `git commit`/`status`/`diff`:

- `.git/hooks/*`: `pre-commit`, `post-checkout`, etc.
- `.git/config`: `core.fsmonitor`, `filter.*.clean/smudge`, `core.sshCommand`, `diff.*.command`, `core.hooksPath`

Three layers reduce this:

- **A.** The image sets `core.hooksPath` to an empty directory, so repo hooks don't run for commits made *inside* the container (and the agent can't rely on them).
- **B / C.** On every container start, `start-docker.sh` re-mounts `.git/hooks` and `.git/config` read-only (including a linked worktree's shared common dir and submodule gitdirs), so nothing in the container can plant a payload that fires later on the host. As a result, `git config`, `git remote add`, and submodule registration fail inside the container. Commit, branch, diff and stash still work, and commit identity comes from `GIT_AUTHOR_*`/`GIT_COMMITTER_*` env vars.

Same caveat as the push guard: container root holds `CAP_SYS_ADMIN` and could `umount` these masks, so they are guardrails, not hard walls. They still stop the non-malicious agent, generic prompt injection, and dependency `postinstall` scripts, and any bypass (a `umount` on a workspace path) is visible in the session log. The only hard guarantee against hook write-through is on the host: configure your host git to ignore repo-local hooks (`git config --global core.hooksPath ~/.git-hooks`) and/or review `.git/hooks` before committing on the host.

## Session isolation

- The container has its own persistent Claude login: a separate OAuth grant stored in `~/.config/claude-devcontainer/claude-home` (shared across all your projects), mounted read-write at `/root/.claude`. `CLAUDE_CONFIG_DIR=/root/.claude` (set in the Dockerfile) keeps the OAuth session (`.claude.json`, not just `.credentials.json`) inside that mount too. Logging in once in any devcontainer (concurrent or sequential, same or different project) leaves every other one already logged in.
- **The host's `~/.claude` root is never mounted.** Before each session `run.sh` copies only an allowlist of non-auth preferences (`settings.json` with sandbox and the claude-sync plugin and marketplace stripped, auto mode forced and bypass mode disabled, global `CLAUDE.md`) into the container's store. Host credentials (`.credentials.json`, `.claude.json`) and past-session transcripts (`projects/`, history, `todos/`) never enter the container, so the host's grant can be neither read, used, nor revoked.
- Skills, commands, agents, rules, workflows and output-styles are mounted read-only from the host's `~/.claude/{commands,agents,skills,rules,workflows,output-styles}`, one named directory at a time and only if it exists. Every project gets the same methods, and an edit on the host is live in every container immediately, with no rebuild. `plugins/` is shared differently: through the read-write login store above (plus the copied `settings.json`), because Claude writes into it at runtime and a read-only mount would break that. `hooks/` stays on the host, since it holds the host's Bash guard.
- Config repos such as claude-config are mounted read-only, so the links `~/.claude` holds into them (skills, rules, workflows), the mods in `CLAUDE_CODE_PLUGIN_DIRS` and the `@~/…` imports in `CLAUDE.md` resolve in the container. Each is mounted at its host path and, when under `$HOME`, also at the same path under `/root`. Set the list, colon-separated, in `CDEV_CLAUDE_CONFIG_DIRS` before running `cdev-setup` (default `~/Projects/claude-config`, empty for none); a missing folder is skipped. Read-only means Claude in the container can't edit or commit there (e.g. new lessons). claude-sync and the Bash guard stay on the host.
- Your status line follows you in. The copied `settings.json` names the status-line command by absolute path (e.g. `~/.local/bin/cs render` for [claude-statusbar](https://github.com/leeguooooo/claude-code-usage-bar)), so `setup.sh` mounts that binary read-only at the same path inside the container. Only commands under `$HOME` are mounted; a system command (`/usr/bin/…`) is left to the image. It's a container-creation mount like the others, so installing or moving the status line after setup needs `cdev-rebuild`.
- Because the container's grant is independent, its token refresh and logout never affect the host. The container's login persists across sessions.
- To revoke the container's login (all devcontainers at once), run `cdev-logout`.

## Update checker

On first run each day, three checks run in parallel:

- `@devcontainers/cli`: host npm package
- `sysbox-ce`: host package vs. GitHub releases
- `@anthropic-ai/claude-code`: version inside the running container

If updates are found, a notice is printed before the session opens. `cdev-rebuild` applies a Claude Code update; `setup.sh --sysbox-version X.Y.Z` applies a Sysbox one.

## Named volumes & shared caches

Each project gets a dedicated Docker volume for its inner image cache, named `<project>-<path-hash>-docker-data`. The hash disambiguates projects that share the same directory basename. Volumes persist across container rebuilds.

A separate global npm cache (`~/.config/claude-devcontainer/npm-cache`, mounted read-write at `/root/.npm`) is shared across every project, so a package downloaded once is cached for all of them. npm verifies each cached package's integrity hash before reuse, so sharing it is safe; the cost is disk space.

## Testing

```bash
./test.sh
```

Runs entirely on the host and needs only bash, git and node (shellcheck is used if installed); no Docker, Sysbox, sudo or network. It tests the real shipped code: `setup.sh` runs in `--files-only` mode against throwaway projects, and the generated `git-guard.sh` / `start-docker.sh` are exercised directly. Covered:

- syntax for all scripts, plus shellcheck when installed
- generated `devcontainer.json` validity (Sysbox runtime, writable container-login store mount, baked-in `cdev-start` postStart, published ports incl. loopback-only ephemeral mapping, git identity incl. JSON escaping)
- build pinning: Claude Code version arg, no `@latest` installs, a setup re-run keeps a newer Claude Code pin, `--rebuild`'s pin bump (and keeping the pin when the npm lookup fails)
- `.gitignore` amendment (`.env` appended, idempotency, trailing-newline repair, existing file required)
- input validation (unsafe project names, bad port/Node version)
- git-guard: `push` blocked in every form, including `git push --no-verify`, while `commit -m push`, `stash push`, `log --grep push` etc. pass through
- `.env` parser round-trip (spaces, quotes, `$`, backslashes, empty values, malformed lines)
- `run.sh` preferences sync (allowlist copied to the host-only store; settings merge strips `sandbox` and claude-sync, forces auto mode, disables bypass mode, keeps host prefs) and container start (auto-mode `settings.json` guaranteed; container's own login and memory dirs preserved)
- `run.sh --headless`: the args path rewrite (whole paths only; repo or planRoot outside the project refused), the backup bundles and their order before the container starts, the session command and order, the notification with and without `notify-send`, and whole runs against a fake Docker: the container stopped or left running, also after a timeout
- `run.sh --purge` against a fake Docker: listing without a terminal, deleting with `--force`, `--all`, `--backups`, the skipped open session, and the refused mix with other modes
- host method dirs (`commands`/`agents`/`skills`/`rules`/`workflows`/`output-styles`) and config repos (`CDEV_CLAUDE_CONFIG_DIRS`) mounted read-only only when present; `hooks/` and auth/session paths (`.claude.json`, `.credentials.json`, `projects/`) never mounted this way
- git hardening: masks `.git/hooks` and `.git/config` read-only, including a linked worktree's common dir and submodule gitdirs; idempotent on restart; `core.hooksPath` disabled in the image
- broker import: secret classification + recipe matching, manifest generation, host-only `0600` store, in-place `.env` rewrite (placeholders + relay host, real values gone from the tree), unrouted-secret reporting
- broker injection: the mitmproxy addon injects for allowlisted hosts over HTTPS only, renders Bearer/Basic/raw header templates, and never attaches a secret to a non-allowlisted host, a spoofed `Host` header, or plain HTTP; `render.mjs` emits the postfix relay env-file with the real upstream creds

## Security model & residual risks

What keeps the host safe:

- The container runs under `sysbox-runc` (user-namespaced, no `--privileged`); container root maps to an unprivileged host user. `run.sh` verifies the started container's runtime is actually `sysbox-runc` and hard-stops the session otherwise.
- The container is launched from a host-only definition (`--override-config`), not the project's `.devcontainer/`, so an agent rewriting an in-workspace `.devcontainer/` cannot alter how its own container is built or run.
- The container authenticates with its own Claude login (a separate OAuth grant in a host-side store), never the host's. The host's `~/.claude` root is never mounted; only an allowlist of non-auth preferences is copied in, plus read-only mounts of specific method directories (`commands`, `agents`, `skills`, `rules`, `workflows`, `output-styles`) and the config repos. Host credentials never enter the container, and the host's access is never used or revoked.
- `.env` secrets are injected per session via stdin (not visible in host `ps`), masked as a file, and live only in the session's process environment.
- No push credentials (SSH keys, credential helpers, `.git-credentials`) ever enter the container; `git push` is also blocked by a wrapper.
- `.git/hooks` and `.git/config` are re-mounted read-only on container start, so the container can't plant hooks or config that the host later executes.
- Brokered secrets (when enabled) never enter the container. The real value lives only in a host-only store and is injected by sibling-container brokers, so the agent can't read or exfiltrate it.
- Published ports are bound to `127.0.0.1` only (the generated `appPort` entries pin the loopback address), so they are never exposed on the host's network interfaces.

Residual risks to be aware of:

- **The container has unrestricted outbound network access** (it needs it for npm, the Anthropic API, etc.). A malicious tool call, prompt-injected instruction, or compromised dependency can POST out anything readable in the session. Sysbox contains the *host*, not the *network*. For secrets, use the [broker](#brokered-secrets-advanced): a brokered secret is never in the session, so it can't be exfiltrated (only its capability can be abused while the session is live). For values still injected as plain `.env`, only use ones you can afford to rotate. The container's own Claude credentials and source code remain readable during the session.
- The workspace is mounted read-write. Anything in the container can edit project files like `package.json` scripts or a `Makefile` that you might run on the host. The `.git/hooks` + `.git/config` masks close the automatic-execution paths, but still review the diff before running project commands on the host.
- Developing this repo inside its own devcontainer is a special case. The workspace then contains the tool's own host-executed scripts (`run.sh`, `setup.sh`, `broker/render.mjs`, `broker/wizard.mjs`), which run on the host as you, not in the container. The `.git` masks don't cover them. Review the diff to these files before re-running `./run.sh` or `./setup.sh` on the host, the same way you review before pushing.
- The container's own Claude credentials are readable during the session (Claude needs them to run). They are the container's independent login, not the host's, so exposure is limited to that grant. Revoke it any time with `cdev-logout`.
- Injected env vars are readable by Claude; that's their purpose. Don't inject anything the agent must never see.
