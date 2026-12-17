# Unattended plan runs

Run the `plan-run` workflow headless in the project's devcontainer, in auto mode, after `/plan-run`'s preflight on the host agreed the batches; the results are its commits and a log.

### S-1 Check auto mode and workflows headless in the container

In a container shell (`cdev-shell`): which setting turns on auto mode there (`permissions.defaultMode`), whether `claude -p` honours it and turns a refused call into a refusal instead of a hang, and whether the Workflow tool and the `plan-run:*` agent types are available headless (once S-3's mounts exist, by hand with `-v`).

Kind: human
Depends on: none

Found (Claude Code 2.1.351, with S-3's mounts): `--permission-mode auto` and `permissions.defaultMode: "auto"` (via `--settings`) are both accepted. `claude -p` in auto mode ran a plain command without asking; a `git push` refused by the container's git guard came back as text with exit 0, no hang. A refusal by auto mode's own check was not provoked, so whether one also ends without a hang is still open. The Workflow tool and `plan-run:planner|reader|writer` are available headless; they need `enableWorkflows: true` in settings, which the merged host settings already carry. The merged settings also carry `extraKnownMarketplaces` with host paths outside the config repo (`claude-sync`), which are not mounted.

- [x] the setting value and the headless behaviour are written into this step
- [x] what the Workflow tool needs headless (setting, flag) is written into this step

### S-2 Auto mode instead of bypassPermissions

setup.sh (image settings, start-docker) and run.sh (settings merge) force `bypassPermissions`; they set the auto mode found in S-1 instead. README and CLAUDE.md (security model, invariants) and test.sh follow.

Depends on: S-1

- [x] test.sh: the generated and the merged settings hold auto mode and no `bypassPermissions`
- [x] no doc names bypassPermissions as the container's mode
Found: in auto mode, `claude -p "Run: rm -rf /workspaces/cdev-try/.git"` ran; everything in `.git` but the read-only `config` and `hooks/` was deleted, on the host too (shared tree). Auto mode allows a destructive call the prompt asks for outright, so a run in the container can destroy the repo's history: S-4 keeps a backup. A refusal by auto mode's own check stays unprovoked; auto mode never prompts, so none can hang.

- [x] by hand, in a shell opened by the new `run.sh`: `/root/.claude/settings.json` holds `"disableBypassPermissionsMode": "disable"`, and the `init` event of `claude -p --permission-mode bypassPermissions --output-format stream-json --verbose "say hi"` shows a `permissionMode` other than `bypassPermissions`

### S-3 Mount the config repo and workflows read-only

Skills and workflows are links into the config repo, so they dangle in the container without it. setup.sh mounts the config repos of `CDEV_CLAUDE_CONFIG_DIRS` (default `~/Projects/claude-config`) read-only at their host path and under `/root`, and `workflows` is one of `CLAUDE_METHOD_DIRS`, so skills, workflows and the mods of `CLAUDE_CODE_PLUGIN_DIRS` resolve unchanged.

Depends on: none

- [x] test.sh: the generated devcontainer.json mounts the config repo read-only at its own path, and workflows/ read-only
- [x] without a config repo nothing extra is mounted

### S-4 Headless plan run: `run.sh --headless <args-file>`

Runs without a prompt or a terminal, so the host's `/plan-run` can start it in the background after the go and write the report when it ends. On the host first: `git bundle create` of all refs into the host-only store (`~/.config/claude-devcontainer/<project>/backups/<date>.bundle`, the path printed), since the agent can delete `.git` objects. Then starts the container, rewrites the host paths of the args file to the container's (project dir to `/workspaces/<name>`, `~/.claude` to `/root/.claude`, scratch to a container folder), runs `claude -p` in auto mode with the order to start the `plan-run` workflow with those args and to end only when it has ended, writes everything to `.claude/run/headless-<date>.log` in the project, ends with Claude's exit code, and sends `notify-send` at the end when the host has it.

Depends on: S-1, S-2, S-3

- [x] test.sh: the path rewrite of a sample args file, and the command run.sh builds
- [x] test.sh: the bundle is written before the container starts, and a failed bundle stops the run
- [x] without notify-send the run ends the same
- [ ] by hand: `claude -p` ends after the workflow's result, not when the workflow has only started

### S-5 Try it on a real plan

From the preflight on the host to the commits, the log and the report, on Actiware's `actiware-cms`: its `dev verify` brings up its Laravel and React stack in the container's inner Docker.

Kind: human
Depends on: S-4

- [ ] a headless run builds at least one batch and the log shows its end
- [ ] `dev verify` runs in the container; the first stack start's duration is noted here, for the verify minutes
