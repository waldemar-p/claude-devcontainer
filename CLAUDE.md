# claude-devcontainer — operating guide

This repo is tooling that runs **isolated Claude Code sessions** inside a
[Sysbox](https://github.com/nestybox/sysbox) devcontainer. `install.sh` bootstraps the tool
onto a new machine (clone + shell alias wiring); `setup.sh` installs Sysbox and writes the
container definition into a host-only store (outside the project tree); `run.sh` (aliased
`cdev`) launches the container from that definition (`--override-config`) and opens a session.
Before starting, `run.sh` checks that the `sysbox` systemd service is active and, if not,
prompts to start it (`sudo systemctl start sysbox`) — covers the common post-reboot case.
See `README.md` for the full user-facing docs.

`install.sh` defaults to HTTPS clone; pass `--ssh` for SSH or `--url=<url>` for a custom
repo URL.

## Forwarded ports

`setup.sh` publishes a fixed set of popular dev-server ports for every project, each on the
host at **container port + 10000** (a predictable, scarcely-used range that won't clash with
host services on the standard ports). So a server on `3000` in the container is reachable at
`http://localhost:13000` on the host.

| Container | Host  | | Container | Host  |
|-----------|-------|-|-----------|-------|
| 3000      | 13000 | | 8000      | 18000 |
| 3001      | 13001 | | 8080      | 18080 |
| 4200      | 14200 | | 8888      | 18888 |
| 5000      | 15000 | | 9000      | 19000 |
| 5173      | 15173 | |           |       |

Key facts when touching this:

- The list lives in `STD_PORTS` in `setup.sh`; `--port N` adds one more container port (also
  published at `N + 10000`).
- Published via **`appPort`** in the generated `devcontainer.json`, not `forwardPorts` — the
  devcontainer CLI (`devcontainer up`, the path `cdev` uses) ignores `forwardPorts` and only
  honors `appPort` (which maps to `docker -p`). Do not switch back to `forwardPorts`.
- Each entry pins the loopback address (`"127.0.0.1:<host>:<container>"`). Keep the
  `127.0.0.1:` prefix: `docker -p` defaults to `0.0.0.0`, so dropping it would expose every
  app port on all host interfaces and break the "published ports are loopback-only" invariant.
- Servers must bind `0.0.0.0`, not `127.0.0.1`, to be reachable through the publish (e.g.
  `vite --host`, `next dev -H 0.0.0.0`, `python3 -m http.server --bind 0.0.0.0`).

## Security invariants — do not weaken these

- **Sysbox is the boundary, not Claude's prompts.** The agent runs as container root with all
  permissions bypassed; container root maps to an unprivileged host user. Host safety comes
  from Sysbox, launching the container from a host-only definition (`--override-config`, so an
  in-workspace `.devcontainer/` is ignored), a runtime check that the container actually runs
  under `sysbox-runc`, the host `~/.claude` staying on the host (only a non-auth preferences
  allowlist is copied into the container's store), the read-only `.git` masks, and no push
  credentials ever entering the container.
- **`.env` secrets** are injected per session over **stdin** (never as argv, never on disk in
  the container) and the `.env` path is masked. Anything injected as a plain env var **is
  readable by the agent by design**.

## The secret broker

For secrets the agent must never be able to read/exfiltrate, the **broker** keeps the real
value out of the agent container entirely — it lives only on the host and is injected by
sibling containers (mitmproxy for HTTPS header injection on allowlisted hosts; postfix for
SMTP). Key facts when working on broker code (`broker/`):

- **`broker/lib.mjs`** holds the shared logic (parse/classify/merge/recipes/writers).
  `wizard.mjs` (the sole front-end; runs headless when fed `/dev/null`) and `render.mjs`
  build on it — change shared behavior there.
- **`wizard.mjs`** is the user entry point (`cdev-broker`, and auto-launched by `cdev` when
  `.env` has unhandled vars). It walks every var; per-var choice is broker / create-recipe /
  plain / skip. Decisions persist in `<store>/broker.decisions.json`; a var is "handled" when
  brokered or acknowledged plain (or its `.env` value is already a placeholder/blank — which
  is why empty vars never nag). EOF/empty answers take the shown default, so piping answers
  (tests) and non-interactive runs both work.
- **Store = the host source of truth**: `~/.config/claude-devcontainer/<project>-<hash>/`
  (honors `XDG_CONFIG_HOME`), `0600`, never in the project tree or a container mount. There is
  **no `.env.bak`** in the project tree on purpose.
- **Backup**: the store is mirrored to a second host-only copy (default
  `~/.config/claude-devcontainer/_backups/<project-name>/`, override `CDEV_BROKER_BACKUP_DIR`)
  on import and on every `cdev` run, copy-only-if-changed. Restore is manual and content-aware
  (`cdev-broker-restore`). The backup must stay outside the project dir — `run.sh` enforces it.
- **Custom recipes** the wizard creates go to `~/.config/claude-devcontainer/recipes.custom.json`
  and merge over the shipped `broker/recipes.json`, reusable across projects.
- Custom recipe templates use the `${VALUE}` / `Bearer ${VALUE}` / `Basic ${BASIC:user:VALUE}`
  syntax that `broker/mitm-inject.py` renders — keep those in sync.

## Tests

`./test.sh` runs the whole suite **host-only** (bash + git + node; shellcheck if installed) —
no Docker, Sysbox, sudo, or network. It exercises the real shipped scripts (setup in
`--files-only` mode; the generated `start-docker.sh`/`git-guard.sh`; the broker via node and
the early no-Docker `run.sh` paths). Add a test alongside any behavior change and keep it
green (`0 failed`, shellcheck clean).
