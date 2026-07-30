# claude-devcontainer

Isolated Claude Code sessions inside a [Sysbox](https://github.com/nestybox/sysbox) devcontainer with full Docker-in-Docker support and auto-approved tool calls.

Inside the container, Claude runs with all permission prompts bypassed, as container root, with its own inner Docker daemon — **Sysbox is the security boundary, not Claude's prompts**. Container root maps to an unprivileged user on the host, so a misbehaving session cannot touch the host system.

## Components

| File | Role |
|------|------|
| `setup.sh` | One-time: installs Sysbox on the host (once per machine) and writes the container definition into a host-only store (once per project) |
| `run.sh` | Daily driver: starts the container, runs the secret broker, injects `.env`, opens Claude Code or a shell |
| `aliases.sh` | Shell shortcuts (`cdev`, `cdev-setup`, …) |
| `broker/` | Local secret broker: `wizard.mjs` (per-var setup), `lib.mjs` (shared logic), `recipes.json` (provider routing), `mitm-inject.py` (HTTPS injection addon), `render.mjs` (runtime config) — see [Brokered secrets](#brokered-secrets-advanced) |

`setup.sh` generates these files into a **host-only store** (`~/.config/claude-devcontainer/<project>-<hash>/container/`), *outside* the agent-writable project tree. `run.sh` launches every container with `--override-config` pointing at this copy, so a rogue `.devcontainer/` placed in the workspace is ignored:

| File | Role |
|------|------|
| `devcontainer.json` | Container config: Sysbox runtime, mounts, published ports, resource caps, git identity |
| `Dockerfile` | Ubuntu 24.04 + Docker CE + Node.js + Claude Code + dev tools (ripgrep, jq, less) |
| `start-docker.sh` | Baked into the image as `/usr/local/bin/cdev-start`; runs on every container start: trusts the broker CA, hardens `.git`, starts the inner Docker daemon |
| `git-guard.sh` | Installed as `/usr/local/bin/git` in the image — blocks `git push` (see below) |

## Prerequisites

- Linux host (Debian/Ubuntu, Fedora/RHEL/Rocky, or Arch)
- [Docker Engine](https://docs.docker.com/engine/install/) installed and running
- Node.js + npm on the host (`run.sh` installs `@devcontainers/cli` if missing)
- A Claude account (team or individual). The container has its **own** login — on the first `cdev` you authenticate once inside the container; the host's own `claude` login (if any) is never used.

## Installation

Recommended — clone, then run the installer (so you can read `install.sh` before running it):

```bash
git clone https://github.com/waldemar-p/claude-devcontainer.git ~/.local/share/claude-devcontainer
~/.local/share/claude-devcontainer/install.sh
```

Or the one-liner — **review the script first**, since it runs with your shell's privileges:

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

On the first `cdev` the container image is built (a few minutes) and you log in to Claude once inside the container; afterwards sessions open in seconds and reuse that login.

While the container starts, `cdev` shows a live status line — a rough `~NN%` (elapsed vs. the last successful start for this project, so it self-calibrates), elapsed time, and the current step from the build/startup log. If the log goes quiet for a while it appends `(quiet Ns)` — a fact, not an error; a big `npm install` or image-layer pull can legitimately pause. To turn "quiet" into a real answer, every 30s of quiet `cdev` runs one **DNS probe inside the container** and prints a verdict: *DNS OK — working, just slow* vs *DNS failing — stuck on the network* (or *still building the image* if there's no container yet). Full detail streams to a per-run log (path printed at start).

## Daily usage

- `cdev` opens a Claude session. When it ends, the **container keeps running**, so the next `cdev` is instant. Stop it with `cdev-stop` when you're done for the day. After a system reboot, if Sysbox isn't running `cdev` will prompt to start it (`sudo systemctl start sysbox`).
- **Edited `.env`?** Exit the session and run `cdev` again — variables are re-read and re-injected on every session start. No container restart or rebuild needed.
- `cdev-rebuild` rebuilds the image (e.g. to pick up a Claude Code update), then opens a session.
- `cdev-shell` opens plain bash in the same container for debugging — no Claude, no `.env` masking.
- `cdev-logout` logs every devcontainer out of Claude (clears the shared container login); the host is unaffected.
- Run your app inside the container and open it from the host browser — see [Accessing your dev server](#accessing-your-dev-server) below.

## Accessing your dev server

A standard set of popular dev-server ports is published for every project, so you never have to
reconfigure forwarding per project: 3000, 3001, 4200, 5000, 5173, 8000, 8080, 8888, 9000 (Node,
Angular, Flask/.NET, Vite, Django/FastAPI, Webpack/Java, Jupyter, PHP, …). Each is published to
a **free host port that Docker picks**, so you can run several projects at once without their
forwards clashing. `cdev` prints the mapping at startup:

```
[run] Forwarded ports (container → host, this session):
[run]     3000  → localhost:49712
[run]     5173  → localhost:49713
[run]     8000  → localhost:49714
```

Two things to know:

- **Bind to `0.0.0.0`, not `127.0.0.1`.** A server listening only on localhost inside the
  container isn't reachable from the host. Most frameworks need a flag: `vite --host`,
  `next dev -H 0.0.0.0`, `python3 -m http.server --bind 0.0.0.0`.
- **Host ports change per session.** Docker assigns a free port each run, so check the
  `cdev` startup output for the current mapping. This is what lets multiple projects run
  concurrently — fixed host ports would collide. **From inside the session** the mapping is
  in `$CDEV_PORTS` (e.g. `3000=localhost:49712 5173=localhost:49713`) — run `echo $CDEV_PORTS`
  or just ask Claude which host port a server is on.
- **Need another port?** Pass `--port N` to `setup.sh` (or `cdev-setup`) to publish one extra
  container port — it lands on a free host port like the rest.

## Container DNS

Containers otherwise inherit the host's `resolv.conf` verbatim. If your host picks up an
**IPv6 link-local nameserver** (`fe80::…%N`, e.g. from a router advertisement), that entry is
invalid inside the container's network namespace and **breaks DNS entirely** — the symptom is
Claude reporting `ECONNREFUSED api.anthropic.com` (and `curl` "could not resolve host") even
though the network is fine.

To prevent this, `cdev` pins the host's **IPv4** nameservers into the container:

- `install.sh` detects them once, appends two public fallbacks (Quad9 `9.9.9.9`, DNS4EU
  `86.54.11.100`) so a router/ISP DNS hiccup doesn't kill container DNS, and saves the result
  (max 3 — glibc only reads 3 `nameserver` lines) to `~/.config/claude-devcontainer/dns.conf`
  (edit or delete to change).
- `setup.sh` bakes them into the project's container as `--dns=<ip>` (source: `dns.conf`, else
  the live host resolver). IPv6, link-local, and loopback (the systemd stub) entries are dropped.

The value is baked at setup time, so **re-run `cdev-setup` if your host's IPv4 nameservers
change**, then `cdev-rebuild` to recreate the container with the new setting. (`runArgs` like
`--dns` only apply when the container is *created*, so a plain `cdev` that reuses an existing
container won't pick up the change.)

## Container network MTU

Some connections (PPPoE DSL, some VPNs) have a real path MTU below Ethernet's 1500, which
Docker's default bridge doesn't know about — TCP then hangs on anything past a few small
packets instead of failing fast (symptom: Claude replies once, then hangs on the next request).
`install.sh` probes this once (a DF-flagged ping) and saves it to
`~/.config/claude-devcontainer/mtu.conf`. When it's below 1500, `setup.sh` gives the project's
container its own Docker network pinned to that MTU (`run.sh` creates it); a plain 1500 is a
no-op — the container stays on Docker's default bridge.

## Resource caps

By default the container has **no CPU or memory limit** — it can use as much of the host as any
other process. Pass `--cpus N` / `--memory SIZE` to `setup.sh` (or `cdev-setup`) to bake static
`docker run --cpus=N` / `--memory=SIZE` caps into the container definition, e.g.:

```bash
cdev-setup --cpus 2 --memory 4g --project-dir ~/code/myapp
```

Like `--dns` and MTU's `--network`, these are `runArgs` — they only apply when the container is
*created*. Re-run `cdev-setup` then `cdev-rebuild` to change or remove a cap on an existing
container — or `cdev-rebuild --regen-config` to do both in one step (re-specify `--cpus`/
`--memory`/`--port` if you want to keep a prior customization; they aren't persisted).

## Commands

| Command | Description |
|---------|-------------|
| `cdev` | Open Claude Code in the current project |
| `cdev-setup` | Write the current project's container definition (into the host-only store) |
| `cdev-shell` | Open a bash session inside the container |
| `cdev-rebuild` | Rebuild the container image, then open Claude |
| `cdev-stop` | Stop the current project's container |
| `cdev-stop-all` | Stop every running devcontainer |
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
| `--rebuild` | Rebuild the image before starting |
| `--broker-import` | Run the secret wizard over this project's `.env` |
| `--broker-restore` | Restore this project's secret store from its host backup |
| `--regen-config` | Rewrite the container definition (`setup.sh --force --files-only`) before starting/rebuilding |
| `--force` | Skip confirmation prompts (e.g. `--broker-restore`) |
| `--no-broker-prompt` | Don't auto-launch the secret wizard for unhandled `.env` vars |
| `--help` | Show usage |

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
| `--cpus N` | CPU limit for the container (`docker run --cpus`), e.g. `2` or `1.5` (default: unset — no cap) |
| `--memory SIZE` | Memory limit for the container (`docker run --memory`), e.g. `512m` or `4g` (default: unset — no cap) |
| `--node-version N` | Node.js major version (default: auto-detected from host) |
| `--sysbox-version X.Y.Z` | Sysbox CE version (default: pinned, checksum-verified) |
| `--allow-unverified-sysbox` | Permit installing a `--sysbox-version` with no repo-pinned or upstream checksum (default: refuse) |
| `--force` | Overwrite an existing container definition without prompting |
| `--files-only` | Only write the container definition; skip Sysbox install and Docker checks (used by `test.sh`) |
| `--help` | Show usage |

## What setup.sh changes in your project

- Writes the four files into the host-only store (`~/.config/claude-devcontainer/<project>-<hash>/container/`), outside the project tree — the agent-writable workspace never defines the container (prompts before overwriting an existing one unless `--force`).
- **Amends `.gitignore`** (only if one exists): adds `.env` unless already present, since `.env` holds secrets `run.sh` injects into the container.
- **Captures your git identity** (`user.name` / `user.email`, project-local config wins over global) into the container's environment so commits made inside the container are attributed correctly.

## Secrets / .env files

`run.sh` parses the project's `.env` **on the host** and pipes the variables into the container over **stdin** — they never appear as command-line arguments, so they are not visible in the host's process list. Inside the container they are staged in a root-only file that the Claude session sources and **deletes before Claude starts**; for the rest of the session the secrets exist only in the process environment, never on disk.

The `.env` path inside the container is additionally overlaid with an empty bind mount, so the file exists at the expected path but is unreadable.

Because injection happens per session, **editing `.env` and re-running `cdev` refreshes the variables in an already-running container** — no restart needed.

Shell sessions (`cdev-shell`) skip injection and masking so you can inspect the file if needed.

**What plain `.env` should contain:** non-sensitive defaults and per-project config. Claude can read its own process environment (`env`), so plainly-injected variables are visible to the agent *by design* — masking keeps them off disk, it does not hide them from the session. For secrets you don't want the agent to be able to read or exfiltrate at all, use the **broker** below instead of plain `.env` injection.

## Brokered secrets (advanced)

Plain `.env` injection puts the secret in the agent's process environment, so the agent (or a prompt-injection / a compromised dependency) can read and exfiltrate it. The **secret broker** removes the secret from the container entirely: the real value lives only on the host, and the agent gets the *use* of it without ever holding it.

It runs two off-the-shelf tools as **per-project sibling containers** (a separate container's memory is unreadable to the agent, same boundary Sysbox gives the host):

- **mitmproxy** — a forward proxy that injects the real credential into outbound HTTPS requests **for allowlisted hosts only**, and passes all other traffic through untouched (so research stays unlimited). The agent gets `HTTPS_PROXY` + the proxy's CA; it never holds the token. An exfiltration attempt to a non-allowlisted host gets nothing.
- **boky/postfix** — an SMTP relay. The app points its mailer at the relay with no credentials; the relay forwards to the real upstream (Mailtrap/SendGrid/…) with the credentials it holds.

Neither image needs anything installed on the host; they're pulled on first use.

### The wizard

Brokering is driven by an interactive **wizard** that walks through **every** variable in `.env` — so nothing is silently ignored — and lets you choose, per variable:

- **broker** it (when it matches a built-in **recipe**, e.g. Stripe, SendGrid, OpenAI, Anthropic, GitHub, or an SMTP group);
- **create a recipe** for an unknown secret — the wizard asks for the destination host(s), the HTTP header, and the injection scheme (`Bearer`, raw, or HTTP Basic), saves it for reuse, and brokers the variable;
- keep it **plain** (acknowledged — stays in `.env`, injected as a normal env var);
- **skip** it (decide later — it resurfaces next time).

```bash
cd ~/code/myapp
cdev-broker          # walk every .env var and decide what to do
cdev                 # broker starts automatically; app works unchanged
```

You normally don't even need to run `cdev-broker` by hand: **`cdev` checks on every run** and launches the wizard automatically whenever `.env` has variables that haven't been handled yet (including ones you just added). Decisions are remembered, so handled variables aren't re-asked. Disable the auto-launch with `--no-broker-prompt` or `CDEV_NO_BROKER_PROMPT=1`.

When you broker a variable the wizard:
- **moves the real value to a host-only store** at `~/.config/claude-devcontainer/<project>-<hash>/secrets.env` (mode `0600`, outside any container mount);
- writes a **manifest** (`broker.manifest.json`) describing each secret's destination + injection method, and records your per-variable choices in `broker.decisions.json`;
- **rewrites `./.env` in place** so the container only ever sees placeholders + the broker's address. *No `.env.bak` is left in the project tree on purpose* — a backup there would be bind-mounted and readable by the agent. (The off-machine copy lives in the backup store — see below.)

Recipes you create are saved to `~/.config/claude-devcontainer/recipes.custom.json` (honors `XDG_CONFIG_HOME`) and merged on top of the built-in `broker/recipes.json`, so a recipe defined once is reused across projects.

Edit `secrets.env` to rotate a value; no re-run needed (the next `cdev` re-syncs the backup).

The broker's per-project sidecar containers are named after the project — `cdev-mitm-<project>-<hash>` / `cdev-smtp-<project>-<hash>` — so they're easy to spot in `docker ps`. (The agent devcontainer's own name is assigned by the devcontainer CLI from the folder.)

### Store backup & restore

The host store is the **only** copy of your real secrets — deleting it (an `rm`, a reimage, or moving the project so the path-hash changes) loses them, since nothing is kept in the project tree. To guard against that, the store is mirrored to a **second host-only copy**:

- Default location: `~/.config/claude-devcontainer/_backups/<project-name>/` (a `backup.meta.json` records which absolute project path it belongs to). Override the base with **`CDEV_BROKER_BACKUP_DIR`** — e.g. point it at a synced folder. It must be **outside** the project directory (a backup inside would be agent-readable); `run.sh` refuses otherwise.
- Refreshed automatically when the wizard brokers a secret **and on every `cdev` run**, copying only when contents changed (so manual edits/rotations to `secrets.env` are captured too).
- It is still a `0600` host-only file — never placed in the project tree or any container mount.

Restore is manual and **content-aware**:

```bash
cdev-broker-restore        # restore this project's store from its backup
```

It compares the backup with the current store and: errors if there's no backup; restores if the store is missing/empty; reports "already in sync" if identical; and if they **differ**, shows which keys are only-in-backup vs only-in-current and prompts before overwriting (`--force` to skip the prompt). If a normal `cdev` notices the store is empty but a backup exists, it warns you to run this.

### What can and cannot be brokered

| `.env` content | Handling |
|---|---|
| SMTP creds (`MAIL_*` / `SMTP_*`) | SMTP relay — real creds held by postfix |
| HTTPS API tokens with a known provider | mitmproxy header injection |
| HTTPS API tokens, unknown provider | the wizard offers to **create a recipe** (destination host + header + scheme); until you do, it stays plain in `.env` |
| Local/throwaway DB creds | left as-is (out of scope — leaking a localhost-only dev credential is harmless) |
| In-process secrets (`SECRET_KEY_BASE`, `JWT_SECRET`, …) | **cannot** be brokered — the app needs the raw value in memory; keep these to non-production values |

### The irreducible limit

The broker makes the **credential** unstealable, but it cannot make the **capability** unusable during a session — while the agent can ask the broker to send a request, a compromised agent can too (the *confused-deputy* problem). So a brokered Stripe key can't be exfiltrated, but the agent can still make Stripe calls within that key's scope while the session is live. Bound that residual the normal way: least-privilege/test-tier keys, short-lived tokens, and the broker logs every mediated call. DB and SSH brokering are intentionally **not** included yet (the mature open-source option is in maintenance mode) — the architecture leaves a slot for it.

> **Status:** the broker's conversion logic and injection/no-leak behavior are unit-tested (`test.sh`). The container orchestration (sibling containers, network, CA trust) requires a live Docker host to validate end-to-end — in particular confirm the `boky/postfix` env-var names and the `mitmdump` invocation against the current images on first real run.

## Blocking `git push`

The image installs a wrapper at `/usr/local/bin/git` that rejects `git push` with a notice and passes every other git command through. Workflow: Claude commits inside the container, you review the result on the host (`git log -p`, `git diff`) and push yourself.

A wrapper is used instead of a `pre-push` hook because hooks are silently bypassed by `git push --no-verify`, which agents commonly use. Note this is a **guardrail, not a security boundary** — code running as container root could bypass it. The hard layer is that the container never receives push credentials: no SSH keys, no `.git-credentials`, no credential helper are mounted or synced, so an authenticated push is not possible even if the wrapper is circumvented. Keep it that way — don't put push-capable tokens in `.env`.

## Protecting the shared `.git` directory

The workspace — including `.git` — is bind-mounted read-write, and several git settings make **the host** execute code on a routine `git commit`/`status`/`diff`:

- `.git/hooks/*` — `pre-commit`, `post-checkout`, etc.
- `.git/config` — `core.fsmonitor`, `filter.*.clean/smudge`, `core.sshCommand`, `diff.*.command`, `core.hooksPath`

Three layers reduce this:

- **A.** The image sets `core.hooksPath` to an empty directory, so repo hooks don't run for commits made *inside* the container (and the agent can't rely on them).
- **B / C.** On every container start, `start-docker.sh` re-mounts `.git/hooks` and `.git/config` **read-only**, so nothing in the container can plant a payload that fires later on the host. Inside the container `git config`, `git remote add`, and submodule registration therefore fail — commit/branch/diff/stash still work, and commit identity is supplied via `GIT_AUTHOR_*`/`GIT_COMMITTER_*` env vars.

Same caveat as the push guard: container root holds `CAP_SYS_ADMIN` and could `umount` these masks, so they are guardrails, not hard walls — but they stop the non-malicious agent, generic prompt injection, and dependency `postinstall` scripts, and any bypass (a `umount` on a workspace path) is glaringly visible in the session log. The only *hard* guarantee against hook write-through is host-side: configure your host git to ignore repo-local hooks (`git config --global core.hooksPath ~/.git-hooks`) and/or review `.git/hooks` before committing on the host.

## Session isolation

- The container has its **own persistent Claude login** — a separate OAuth grant stored in `~/.config/claude-devcontainer/claude-home` (shared across all your projects), mounted read-write at `/root/.claude`. `CLAUDE_CONFIG_DIR=/root/.claude` (set in the Dockerfile) keeps the OAuth session (`.claude.json`, not just `.credentials.json`) inside that mount too, so logging in **once** in any devcontainer — concurrent or sequential, same or different project — leaves every other one already logged in.
- The host's `~/.claude` **root is never mounted**. Before each session `run.sh` copies only an allowlist of non-auth preferences (`settings.json` with sandbox stripped and `bypassPermissions` forced, global `CLAUDE.md`) into the container's store. Host credentials (`.credentials.json`, `.claude.json`) and past-session transcripts (`projects/`, history, `todos/`) never enter the container, so the host's grant can be neither read, used, nor revoked.
- **Skills/commands/agents/hooks/output-styles are mounted read-only** straight from the host's `~/.claude/{commands,agents,skills,hooks,output-styles}`, one named directory at a time (only if it exists — nothing is mounted if you don't have one) — so every project gets the same methods and an edit on the host is live in every container immediately, with no rebuild. `plugins/` is not part of this: it's already shared via the read-write login store above (plus the copied `settings.json`), and Claude writes into it at runtime, which a read-only mount would break.
- **Your status line follows you in.** The copied `settings.json` names the status-line command by absolute path (e.g. `~/.local/bin/cs render` for [claude-statusbar](https://github.com/leeguooooo/claude-code-usage-bar)), so `setup.sh` mounts that binary read-only at the same path inside the container. Only commands under `$HOME` are mounted; a system command (`/usr/bin/…`) is left to the image. It's a container-creation mount like the others — installing or moving the status line after setup needs `cdev-rebuild`.
- Because the container's grant is independent, its token refresh and logout never affect the host. There is no logout on session exit; the container's login persists.
- To revoke the container's login (all devcontainers at once), run `cdev-logout`.

## Update checker

On first run each day, three checks run in parallel:

- `@devcontainers/cli` — host npm package
- `sysbox-ce` — host package vs. GitHub releases
- `@anthropic-ai/claude-code` — version inside the running container

If updates are found, a notice is printed before the session opens. Run `cdev-rebuild` to apply a Claude Code update.

## Named volumes & shared caches

Each project gets a dedicated Docker volume for its inner image cache, named `<project>-<path-hash>-docker-data`. The hash disambiguates projects that share the same directory basename. Volumes persist across container rebuilds.

A separate **global** npm cache (`~/.config/claude-devcontainer/npm-cache`, mounted read-write at `/root/.npm`) is shared across *every* project — not per-project like the volume above — so a package downloaded once is cached for all of them. npm verifies each cached package's integrity hash before reuse, so sharing it is safe; the only cost is disk space.

## Testing

```bash
./test.sh
```

Runs entirely on the host — needs only bash, git and node (shellcheck is used if installed); no Docker, Sysbox, sudo or network. It tests the real shipped code, not copies: `setup.sh` runs in `--files-only` mode against throwaway projects, and the generated `git-guard.sh` / `start-docker.sh` are exercised directly. Covered:

- syntax + shellcheck for all scripts
- generated `devcontainer.json` validity (Sysbox runtime, writable container-login store mount, baked-in `cdev-start` postStart, published ports incl. loopback-only ephemeral mapping, git identity incl. JSON escaping)
- `.gitignore` amendment (`.env` appended, idempotency, trailing-newline repair, existing file required)
- input validation (unsafe project names, bad port/Node version)
- **git-guard: `push` blocked in every form — including `git push --no-verify` — while `commit -m push`, `stash push`, `log --grep push` etc. pass through**
- `.env` parser round-trip (spaces, quotes, `$`, backslashes, empty values, malformed lines)
- `run.sh` preferences sync (allowlist copied to the host-only store; settings merge strips `sandbox`, forces `bypassPermissions`, keeps host prefs) and container start (bypass `settings.json` guaranteed; container's own login and memory dirs preserved)
- host method dirs (`commands`/`agents`/`skills`/`hooks`/`output-styles`) mounted read-only only when present; auth/session paths (`.claude.json`, `.credentials.json`, `projects/`) never mounted this way
- git hardening: masks `.git/hooks` and `.git/config` read-only, resolves and masks worktree/submodule gitdirs, idempotent on restart; `core.hooksPath` disabled in the image
- broker import: secret classification + recipe matching, manifest generation, host-only `0600` store, in-place `.env` rewrite (placeholders + relay host, real values gone from the tree), unrouted-secret reporting
- broker injection: mitmproxy addon injects for allowlisted hosts only, renders Bearer/Basic/raw header templates, and **never** attaches a secret to a non-allowlisted host (exfil negative test); `render.mjs` emits the postfix relay env-file with the real upstream creds

## Security model & residual risks

What keeps the host safe:

- The container runs under `sysbox-runc` (user-namespaced, no `--privileged`); container root maps to an unprivileged host user. `run.sh` verifies the started container's runtime is actually `sysbox-runc` and hard-stops the session otherwise.
- The container is launched from a **host-only definition** (`--override-config`), not the project's `.devcontainer/`, so an agent rewriting an in-workspace `.devcontainer/` cannot alter how its own container is built or run.
- The container authenticates with its **own** Claude login (a separate OAuth grant in a host-side store), never the host's. The host's `~/.claude` root is never mounted; only an allowlist of non-auth preferences is copied in, plus read-only mounts of specific method directories (`commands`, `agents`, `skills`, `hooks`, `output-styles`) — so host credentials never enter the container and the host's access is never used or revoked.
- `.env` secrets are injected per session via stdin (not visible in host `ps`), masked as a file, and live only in the session's process environment.
- No push credentials (SSH keys, credential helpers, `.git-credentials`) ever enter the container; `git push` is additionally blocked by a wrapper.
- `.git/hooks` and `.git/config` are re-mounted read-only on container start, so the container can't plant hooks/config that the host later executes.
- Brokered secrets (when enabled) never enter the container at all — the real value lives only in a host-only store and is injected by sibling-container brokers, so it can't be read or exfiltrated by the agent.
- Published ports are bound to `127.0.0.1` only (the generated `appPort` entries pin the loopback address, so they are never exposed on the host's network interfaces).

Residual risks to be aware of:

- **The container has unrestricted outbound network** (it needs it for npm, the Anthropic API, etc.). Anything readable in the session can in principle be POSTed out by a malicious tool call, prompt-injected instruction, or compromised dependency — Sysbox contains the *host*, not the *network*. For **secrets**, the [broker](#brokered-secrets-advanced) is the answer: a brokered secret is never in the session, so it can't be exfiltrated (only its capability can be abused while the session is live). For values still injected as plain `.env`, only use ones you can afford to rotate. The container's own Claude credentials and source code remain readable during the session.
- **The workspace is mounted read-write.** Anything in the container can edit project files like `package.json` scripts or a `Makefile` that you might run on the host. The `.git/hooks` + `.git/config` masks close the automatic-execution paths, but still review the diff before running project commands on the host.
- **Developing this repo inside its own devcontainer is a special case.** Then the workspace contains the tool's own *host-executed* scripts — `run.sh`, `setup.sh`, `broker/render.mjs`, `broker/wizard.mjs` — which run on the host as you, not in the container. The `.git` masks don't cover them. Review the diff to these files before re-running `./run.sh` or `./setup.sh` on the host, the same way you review before pushing.
- **The container's own Claude credentials are readable during the session** (they must be, for Claude to run). They are the container's independent login, not the host's, so exposure is limited to that grant — revoke it any time with `cdev-logout`.
- **Injected env vars are readable by Claude** — that's their purpose. Don't inject anything the agent must never see.
