# claude-devcontainer — operating guide

This repo is tooling that runs **isolated Claude Code sessions** inside a
[Sysbox](https://github.com/nestybox/sysbox) devcontainer. `setup.sh` installs Sysbox and
writes a project's `.devcontainer/`; `run.sh` (aliased `cdev`) starts the container and opens
a session. See `README.md` for the full user-facing docs.

## Security invariants — do not weaken these

- **Sysbox is the boundary, not Claude's prompts.** The agent runs as container root with all
  permissions bypassed; container root maps to an unprivileged host user. Host safety comes
  from Sysbox, the read-only `~/.claude` mount + per-start hard reset, the read-only `.git`
  masks, and no push credentials ever entering the container.
- **`.env` secrets** are injected per session over **stdin** (never as argv, never on disk in
  the container) and the `.env` path is masked. Anything injected as a plain env var **is
  readable by the agent by design**.

## The secret broker

For secrets the agent must never be able to read/exfiltrate, the **broker** keeps the real
value out of the agent container entirely — it lives only on the host and is injected by
sibling containers (mitmproxy for HTTPS header injection on allowlisted hosts; postfix for
SMTP). Key facts when working on broker code (`broker/`):

- **`broker/lib.mjs`** holds the shared logic (parse/classify/merge/recipes/writers). Both
  `import.mjs` (headless) and `wizard.mjs` (interactive) build on it — change shared behavior
  there, not in one copy.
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
