# Unattended plan runs

Run the `plan-run` workflow headless in the project's devcontainer, in auto mode, after `/plan-run`'s preflight on the host agreed the batches; the results are its commits and a log.

### S-1 Check auto mode and workflows headless in the container

In a container shell (`cdev-shell`): which setting turns on auto mode there (`permissions.defaultMode`), whether `claude -p` honours it and turns a refused call into a refusal instead of a hang, and whether the Workflow tool and the `plan-run:*` agent types are available headless (once S-3's mounts exist, by hand with `-v`).

Kind: human
Depends on: none

- [ ] the setting value and the headless behaviour are written into this step
- [ ] what the Workflow tool needs headless (setting, flag) is written into this step

### S-2 Auto mode instead of bypassPermissions

setup.sh (image settings, start-docker) and run.sh (settings merge) force `bypassPermissions`; they set the auto mode found in S-1 instead. README and CLAUDE.md (security model, invariants) and test.sh follow.

Depends on: S-1

- [ ] test.sh: the generated and the merged settings hold auto mode and no `bypassPermissions`
- [ ] no doc names bypassPermissions as the container's mode

### S-3 Mount the config repo and workflows read-only

Skills and workflows are links into the config repo, so they dangle in the container today. setup.sh mounts the config repo read-only at its host path (from `CDEV_CONFIG_REPO`, by default the repo the `~/.claude/workflows` links point into) and adds `workflows` to `CLAUDE_METHOD_DIRS`, so skills, workflows and the mods of `CLAUDE_CODE_PLUGIN_DIRS` resolve unchanged.

Depends on: none

- [ ] test.sh: the generated devcontainer.json mounts the config repo read-only at its own path, and workflows/ read-only
- [ ] without a config repo nothing extra is mounted

### S-4 Headless plan run: `run.sh --headless <args-file>`

Starts the container, rewrites the host paths of the args file to the container's (project dir to `/workspaces/<name>`, `~/.claude` to `/root/.claude`, scratch to a container folder), runs `claude -p` in auto mode with the order to start the `plan-run` workflow with those args, writes everything to `.claude/run/headless-<date>.log` in the project, ends with Claude's exit code, and sends `notify-send` at the end when the host has it.

Depends on: S-1, S-2, S-3

- [ ] test.sh: the path rewrite of a sample args file, and the command run.sh builds
- [ ] without notify-send the run ends the same

### S-5 Try it on a real plan

From the preflight on the host to the commits and the log, on keymap-editor (claude-config's S-7).

Kind: human
Depends on: S-4

- [ ] a headless run builds at least one batch and the log shows its end
