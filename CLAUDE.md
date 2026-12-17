# claude-devcontainer: operating guide

This repo is tooling that runs **isolated Claude Code sessions** inside a
[Sysbox](https://github.com/nestybox/sysbox) devcontainer. `install.sh` bootstraps the tool
onto a new machine (clone + shell alias wiring); `setup.sh` installs Sysbox and writes the
container definition into a host-only store (outside the project tree); `run.sh` (aliased
`cdev`) launches the container from that definition (`--override-config`) and opens a session.
Before starting, `run.sh` checks that the `sysbox` systemd service is active and, if not,
prompts to start it (`sudo systemctl start sysbox`), which covers the common post-reboot case.
See `README.md` for the full user-facing docs. Open follow-ups live in `TODO.md`.

`install.sh` defaults to HTTPS clone; pass `--ssh` for SSH or `--url=<url>` for a custom
repo URL.

## Forwarded ports

`setup.sh` publishes a fixed set of popular dev-server ports for every project (`STD_PORTS`:
3000 3001 4200 5000 5173 8000 8080 8888 9000). Each is published to a **free ephemeral host
port that Docker picks** (not a fixed number), so several projects can run at once without
clashing on the same host ports. `run.sh` prints the actual `container → localhost:<port>`
mapping each session (from `docker port`), so you always know where a server landed.

Key facts when touching this:

- The list lives in `STD_PORTS` in `setup.sh`; `--port N` adds one more container port (also
  published to a free host port).
- Published via **`appPort`** in the generated `devcontainer.json`, not `forwardPorts`. The
  devcontainer CLI (`devcontainer up`, the path `cdev` uses) ignores `forwardPorts` and only
  honors `appPort` (which maps to `docker -p`). Do not switch back to `forwardPorts`.
- Each entry is `"127.0.0.1::<container>"`: empty host port (Docker assigns a free one) with
  the loopback address pinned. Keep the `127.0.0.1:` prefix: `docker -p` defaults to `0.0.0.0`,
  so dropping it would expose every app port on all host interfaces and break the "published
  ports are loopback-only" invariant. Do not put a fixed host port back (it reintroduces the
  cross-project `port is already allocated` clash).
- Servers must bind `0.0.0.0`, not `127.0.0.1`, to be reachable through the publish (e.g.
  `vite --host`, `next dev -H 0.0.0.0`, `python3 -m http.server --bind 0.0.0.0`).

## Claude Code version pin

The image installs `@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}`, a build arg pinned in
the generated `devcontainer.json` so container recreation is reproducible.
`run.sh --rebuild` (`cdev-rebuild`) rewrites that pin to npm's latest
(`bump_claude_code_version`) before building; if the lookup fails, the old pin stays. A setup
re-run (`cdev-setup`, `--regen-config`) takes the newest of the existing pin, the host's
`claude --version`, and `CLAUDE_CODE_DEFAULT_VERSION`, so it never downgrades a pin a rebuild
already bumped. The Dockerfile `ARG`s carry no defaults; `setup.sh` is the single owner of
both values.

## Container DNS

`setup.sh` pins the host's **IPv4** nameservers into the generated `devcontainer.json`
`runArgs` as `--dns=<ip>`. Without this the container inherits the host `resolv.conf`
verbatim, and an IPv6 link-local nameserver there (`fe80::…%N`, e.g. from a router
advertisement) is invalid inside the container netns and kills DNS (symptom: Claude
"ECONNREFUSED api.anthropic.com", `curl` "could not resolve host"). Source order: the
default saved by `install.sh` at `<config>/claude-devcontainer/dns.conf`, else the live
host resolver (`/run/systemd/resolve/resolv.conf` if present, else `/etc/resolv.conf`).
IPv6, link-local, and loopback (`127.x`, the systemd stub) entries are always dropped. The
value is baked at setup time: re-run `setup.sh` if the host's IPv4 nameservers change.

`install.sh` appends two public fallbacks (Quad9 `9.9.9.9`, DNS4EU `86.54.11.100`) after the
detected host nameserver(s), capped at 3 total because glibc only reads the first 3
`nameserver` lines, so a router/ISP DNS outage doesn't take out container DNS entirely.

Two layers, because `--dns` runArgs only cover the **runtime** container:

- **Runtime**: `--dns` in `runArgs` (above). Applies when the container is *created*, so a
  plain `cdev` that reuses an existing container won't pick up a change; recreate it
  (`cdev-rebuild`, or `docker rm -f` the container) after re-running setup.
- **Image builds**: `setup.sh` (host-install path only) also pins the same servers as
  Docker's daemon-wide DNS via `pin_docker_dns`, which merges `{"dns":[…]}` into
  `/etc/docker/daemon.json` (other keys preserved, idempotent, restarts Docker only on change,
  prompts unless `--force`). `docker build` uses the *daemon's* DNS, not `runArgs`, so without
  this a build can hang for minutes on the poisoned host resolver during `apt`/`npm` steps.
  `_dns_servers` is the single shared derivation for both layers.

## Container network MTU

Some connections (PPPoE DSL, some VPNs) have a real path MTU below Ethernet's 1500, which
Docker's default bridge doesn't know about. TCP then hangs on anything past a few small
packets instead of failing fast (symptom: Claude replies once, then hangs on the next request
with a slow retry). `install.sh` probes this once (a DF-flagged ping to `1.1.1.1`; the kernel
reports the real MTU on failure) into `<config>/claude-devcontainer/mtu.conf` (1500 = no
clamping needed). When it's below 1500, `setup.sh` bakes a
`--network=cdev-net-<project>-<hash>` runArg and `run.sh`'s `agent_net_up` creates that
network with `--opt com.docker.network.driver.mtu=<mtu>` before `devcontainer up` runs. It is
scoped to the project, unlike the daemon-wide DNS pin, so it never touches Docker's default
bridge or other containers on the host. At 1500 none of this happens (no runArg, no network
created), since Docker's default bridge is already correct.

## Shared Claude login

`/root/.claude` is bind-mounted to a host-only store shared across all projects, but by
default Claude Code writes the OAuth session (`.claude.json`, not just `.credentials.json`)
to `$HOME`, outside that mount, so each container would re-prompt login. The Dockerfile
sets `ENV CLAUDE_CONFIG_DIR=/root/.claude`, which relocates the whole config tree (including
`.claude.json`) into the mount. Logging in once in any devcontainer therefore leaves every
other one (concurrent or sequential, same or different project) already logged in, using the
store's own OAuth grant, never the host's (whose `~/.claude` root is never mounted). Baked
into the image at build time: recreate the container (`cdev-rebuild`) to pick up a change here.

## Shared Claude methods (skills/commands/agents/rules/workflows/output-styles)

`setup.sh` mounts these six host `~/.claude/<dir>` subdirectories **read-only** into the
container's `/root/.claude/<dir>`, one at a time, only if present (`CLAUDE_METHOD_DIRS` in
setup.sh). This is the one named exception to "host `~/.claude` never enters the container".
It is scoped to these dirs alone, never the `~/.claude` root, so auth/session files stay
unreachable regardless of what else lives in the host's `~/.claude`. `plugins/` is excluded on
purpose: it is already shared via the read-write login store + copied `settings.json`, and
Claude writes into `plugins/cache`/`plugins/data` at runtime, which a read-only mount would
break. Static at container creation like the DNS/broker-CA mounts: `cdev-rebuild` after adding
a method dir on the host for the first time.

Some skill managers store skill content in `~/.agents/skills` and leave only a relative
symlink (`../../.agents/skills/<name>`) under `~/.claude/skills`. `setup.sh` also mounts
`~/.agents/skills` read-only at the same container path (`/root/.agents/skills`), only if
present, so those symlinks resolve inside the container instead of dangling.

`~/.claude/keybindings.json` is a single file, not a `CLAUDE_METHOD_DIRS` directory, so it gets
its own read-only file mount (same only-if-present, `cdev-rebuild`-to-pick-up-changes rules).

## Host status line

`run.sh` copies the host `settings.json`, whose `statusLine.command` is an absolute **host**
path (e.g. claude-statusbar's `~/.local/bin/cs render`), so that path has to exist in the
container or the bar renders nothing. `setup.sh` reads the command's first token and mounts
that binary read-only at the identical path inside the container. Only tokens resolving under
`$HOME` are mounted, because a system path (`/usr/bin/env`, `bash -c …`) would shadow a binary
the image already provides. Same only-if-present, `cdev-rebuild`-to-pick-up-changes rules as
the method mounts.

## Workspace file ownership on the host

Sysbox mounts the workspace as an **idmapped** bind whose map is the identity across the
container userns: on-disk uid N is container uid N, in both directions (check with
`findmnt` / `/proc/self/mountinfo` inside the container; the `idmapped` flag is on the
`/workspaces/<project>` line). The session runs as container root (`remoteUser: "root"`), so
every file it creates lands on the host owned by **real host root**, and the host user cannot
edit it.

`setup.sh` therefore sets a **default POSIX ACL** on the project dir granting the invoking user
`rwX` (section 8c), which container-created files and subdirectories inherit as the tree grows,
so they stay host-editable. A default ACL overrides the creating process's umask, so the
container needs no umask change; the non-default `-m` pass covers files that already exist.
Ownership itself stays root: `chmod`/`chown` by the host user still fail, while editing,
deleting and git work. A filesystem without ACL support (or a missing `setfacl`) warns and
continues.

Re-running `setup.sh` re-applies it; files created before the first ACL run need a one-time
`sudo chown`.

## Startup progress & the "is it stuck?" probe

`run.sh` streams `devcontainer up` to a per-run log (line-buffered via `stdbuf`) and shows a
live status line: a self-calibrating `~NN%` (elapsed ÷ the last successful start, persisted to
`<store>/logs/last-up-secs`, 240s seed), elapsed time, and the current step. When the log stops
growing it appends `(quiet Ns)`, which means only that the log stopped growing. Every 30s of
quiet it runs one active DNS probe **inside** the container (`getent hosts registry.npmjs.org`)
to tell working-but-slow (probe passes) from stuck-on-network (probe fails), or reports the
image-build phase when no container exists yet.

## Security invariants: do not weaken these

- **Sysbox is the boundary, not Claude's prompts.** The agent runs as container root in auto
  mode, with bypass mode disabled; container root maps to an unprivileged host user. Host safety comes
  from Sysbox, launching the container from a host-only definition (`--override-config`, so an
  in-workspace `.devcontainer/` is ignored), a runtime check that the container actually runs
  under `sysbox-runc`, the host `~/.claude` **root** staying on the host (only a non-auth
  preferences allowlist is copied into the container's store, plus read-only mounts of six
  named method dirs and the config repos; see "Shared Claude methods" above), the read-only `.git` masks, and no
  push credentials ever entering the container.
- **`.env` secrets** are injected per session over **stdin** (never as argv, never on disk in
  the container) and the `.env` path is masked. Anything injected as a plain env var **is
  readable by the agent by design**.
- **A headless run backs up first.** `run.sh --headless` bundles the repos its args name into
  the host-only store before the container starts, and starts nothing when that fails: auto
  mode lets the agent delete `.git` objects in the shared tree when asked to.

## The secret broker

For secrets the agent must never be able to read or exfiltrate, the **broker** keeps the real
value out of the agent container entirely. It lives only on the host and is injected by
sibling containers (mitmproxy for HTTPS header injection on allowlisted hosts; postfix for
SMTP). Key facts when working on broker code (`broker/`):

- **`broker/lib.mjs`** holds the shared logic (parse/classify/merge/recipes/writers).
  `wizard.mjs` (the sole front-end; runs headless when fed `/dev/null`) and `render.mjs`
  build on it, so change shared behavior there.
- **`wizard.mjs`** is the user entry point (`cdev-broker`, and auto-launched by `cdev` when
  `.env` has unhandled vars). It walks every var; per-var choice is broker / create-recipe /
  plain / skip. Decisions persist in `<store>/broker.decisions.json`; a var is "handled" when
  brokered or acknowledged plain, or when its `.env` value is already a placeholder or blank
  (which is why empty vars never nag). EOF/empty answers take the shown default, so piping
  answers (tests) and non-interactive runs both work.
- **`mitm-inject.py`** keys injection on `flow.request.host` (the real destination), only over
  `https`, and only when `pretty_host` (which follows the client-supplied `Host` header)
  agrees. Keying on `pretty_host` alone would let the agent send `Host: api.stripe.com` to
  evil.com and receive the real key. `render.mjs` output is grepped by `run.sh`, never
  `eval`ed, because `render.mjs` lives in the agent-writable workspace.
- **Store = the host source of truth**: `~/.config/claude-devcontainer/<project>-<hash>/`
  (honors `XDG_CONFIG_HOME`), `0600`, never in the project tree or a container mount. There is
  **no `.env.bak`** in the project tree on purpose.
- **Backup**: the store (secrets, manifest, decisions) is mirrored to a second host-only copy
  (default `~/.config/claude-devcontainer/_backups/<project-name>/`, override
  `CDEV_BROKER_BACKUP_DIR`) on import and on every `cdev` run, copy-only-if-changed. Restore is
  manual and content-aware (`cdev-broker-restore`). The backup must stay outside the project
  dir, and `run.sh` enforces it.
- **Custom recipes** the wizard creates go to `~/.config/claude-devcontainer/recipes.custom.json`
  and merge over the shipped `broker/recipes.json`, reusable across projects.
- Custom recipe templates use the `${VALUE}` / `Bearer ${VALUE}` / `Basic ${BASIC:user:VALUE}`
  syntax that `broker/mitm-inject.py` renders. Keep those in sync.

## Tests

`./test.sh` runs the whole suite **host-only** (bash + git + node; shellcheck if installed),
with no Docker, Sysbox, sudo, or network. It exercises the real shipped scripts (setup in
`--files-only` mode; the generated `start-docker.sh`/`git-guard.sh`; the broker via node and
the early no-Docker `run.sh` paths). Add a test alongside any behavior change and keep it
green (`0 failed`, shellcheck clean).
