#!/usr/bin/env bash
# run.sh: daily driver. starts the Sysbox devcontainer for a project and opens
# a Claude Code session (or a shell) inside it. Run this whenever you want to
# work in the isolated environment.
#
# Prerequisites:
#   - Sysbox installed on the host  (run setup.sh once per machine)
#   - A container definition for the project  (run setup.sh once per project)
#   - A Claude account (you log in once inside the container on first run)
#
# Usage:
#   ./run.sh                              # uses current directory, opens claude
#   ./run.sh --project-dir ~/code/myapp  # explicit project directory
#   ./run.sh --shell                      # open bash instead of claude
#   ./run.sh --rebuild                    # rebuild the image, then open claude
#   ./run.sh --rebuild --regen-config     # rewrite container definition, then rebuild
#   ./run.sh --stop                       # stop the running container
#   ./run.sh --purge                      # list, then delete the project's container, volume and image
#   ./run.sh --headless <args-file>       # run the plan-run workflow unattended
#   ./run.sh --help                       # show this message
set -euo pipefail

# ── Pinned CLI version ────────────────────────────────────────────────────────
# Bump after testing: npm info @devcontainers/cli version
# Must stay >=0.80.2 on Docker 29+: earlier CLI versions check `docker events`
# JSON for a `status` field, which Docker 29 dropped in favor of `Action`;
# without the fix, `up`/`rebuild` hang forever after "Container started" with
# zero output (github.com/devcontainers/cli#1102, fixed in 0.80.2). Pinned to
# 0.86.1, not the current 0.87.0+, because 0.87.0 turned on lockfile writes
# (devcontainer-lock.json in the project dir) by default.
DEVCONTAINER_CLI_VERSION="0.86.1"

# ── Update-check config ───────────────────────────────────────────────────────
UPDATE_CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/claude-devcontainer"
UPDATE_STAMP="${UPDATE_CACHE_DIR}/last-check"
UPDATE_INTERVAL=$((24 * 3600))   # check at most once per day

# ── Defaults ──────────────────────────────────────────────────────────────────

PROJECT_DIR="$PWD"
OPEN_SHELL=false
OPEN_STOP=false
OPEN_LOGOUT=false
OPEN_REBUILD=false
OPEN_BROKER_IMPORT=false
OPEN_BROKER_RESTORE=false
OPEN_REGEN_CONFIG=false
PURGE=false
PURGE_ALL=false
PURGE_BACKUPS=false
FORCE=false
NO_BROKER_PROMPT="${CDEV_NO_BROKER_PROMPT:-false}"
HEADLESS_ARGS=""

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
BROKER_DIR="${SCRIPT_DIR}/broker"

# ── Argument parsing ──────────────────────────────────────────────────────────

while [[ $# -gt 0 ]]; do
  case "$1" in
    --project-dir)
      [[ $# -gt 1 ]] || { printf 'Error: --project-dir requires an argument\n' >&2; exit 1; }
      PROJECT_DIR="$2"; shift 2 ;;
    --shell)           OPEN_SHELL=true;          shift ;;
    --stop)            OPEN_STOP=true;           shift ;;
    --logout)          OPEN_LOGOUT=true;         shift ;;
    --rebuild)         OPEN_REBUILD=true;        shift ;;
    --broker-import)   OPEN_BROKER_IMPORT=true;  shift ;;
    --broker-restore)  OPEN_BROKER_RESTORE=true; shift ;;
    --regen-config)    OPEN_REGEN_CONFIG=true;   shift ;;
    --purge)           PURGE=true;               shift ;;
    --all)             PURGE_ALL=true;           shift ;;
    --backups)         PURGE_BACKUPS=true;       shift ;;
    --force)           FORCE=true;               shift ;;
    --no-broker-prompt) NO_BROKER_PROMPT=true;   shift ;;
    --headless)
      [[ $# -gt 1 ]] || { printf 'Error: --headless requires an args file\n' >&2; exit 1; }
      HEADLESS_ARGS="$2"; NO_BROKER_PROMPT=true; shift 2 ;;
    --help)
      cat <<'HELP'
Usage: ./run.sh [OPTIONS]

Options:
  --project-dir DIR   Target project directory (default: current directory)
  --shell             Open a bash session instead of Claude Code
  --stop              Stop the running devcontainer
  --logout            Log every devcontainer out of Claude (clears the shared login)
  --rebuild           Rebuild the container image, then open the session
  --broker-import     Run the secret wizard: walk this project's .env and decide
                      per variable what to broker (real values move to a host-only
                      store; .env is rewritten to placeholders)
  --broker-restore    Restore this project's secret store from its backup copy
  --regen-config      Rewrite this project's container definition (setup.sh --force
                      --files-only) before starting/rebuilding, e.g. to pick up a
                      setup.sh template change. Re-specify --port/--cpus/--memory if
                      you'd previously customized them; they aren't persisted.
  --purge             List this project's container, sidecars, networks, inner Docker
                      volume (images, databases) and image with their sizes, ask,
                      then delete them. Skips a project with an open Claude session.
                      Without a terminal it only lists; add --force to delete.
  --all               With --purge: every project that has a container definition
  --backups           With --purge: also the git bundles of the --headless runs
  --force             Skip confirmation prompts (--broker-restore, --purge)
  --no-broker-prompt  Don't auto-launch the secret wizard on unhandled .env vars
  --headless FILE     Run the plan-run workflow unattended with the args in FILE
                      (inside the project): backs up the repos as git bundles in
                      the host-only store, logs to .claude/run/headless-<date>.log,
                      stops the container at the end if it was not running before,
                      ends with Claude's exit code and notifies via notify-send
  --help             Show this message

Prerequisites:
  - Sysbox installed on the host (run setup.sh once per machine)
  - A container definition for the project (run setup.sh once per project)
  - A Claude account (you log in once inside the container on first run)

Examples:
  ./run.sh                               open Claude in the current project
  ./run.sh --project-dir ~/code/myapp    open Claude in a specific project
  ./run.sh --shell                       open a bash session instead
  ./run.sh --rebuild                     rebuild image then open Claude
  ./run.sh --rebuild --regen-config      rewrite container definition, then rebuild
  ./run.sh --stop                        stop the running container
  ./run.sh --purge --all                 delete every project's container, volume and image
  ./run.sh --logout                      log every devcontainer out of Claude
  ./run.sh --headless .claude/run/x/args.json   run a plan unattended
HELP
      exit 0
      ;;
    *) printf 'Unknown option: %s\n' "$1" >&2; exit 1 ;;
  esac
done

PROJECT_DIR=$(realpath "$PROJECT_DIR")
PROJECT_NAME=$(basename "$PROJECT_DIR")

# ── Helpers ───────────────────────────────────────────────────────────────────

info()    { printf '\e[0;34m[run]\e[0m %s\n' "$*"; }
success() { printf '\e[0;32m[ok]\e[0m %s\n' "$*"; }
warn()    { printf '\e[0;33m[warn]\e[0m %s\n' "$*"; }
err()     { printf '\e[0;31m[err]\e[0m %s\n' "$*" >&2; exit 1; }
update()  { printf '\e[0;33m[update]\e[0m %s\n' "$*"; }

# Claude may start --headless and --purge outside its sandbox, where a permission rule asks before --purge --force.
# Refusing every mix keeps the --headless call from purging past that rule.
if [[ "$PURGE" == true ]]; then
  [[ -z "$HEADLESS_ARGS" && "$OPEN_SHELL$OPEN_STOP$OPEN_LOGOUT$OPEN_REBUILD$OPEN_BROKER_IMPORT$OPEN_BROKER_RESTORE$OPEN_REGEN_CONFIG" != *true* ]] \
    || err "--purge goes only with --project-dir, --all, --backups and --force."
elif [[ "$PURGE_ALL$PURGE_BACKUPS" == *true* ]]; then
  err "--all and --backups need --purge."
fi

# ── Headless run helpers (--headless) ─────────────────────────────────────────
# Copy the plan-run args file with the host paths swapped for the container's:
# the scratch folder for /tmp/plan-run-scratch, the project folder for
# /workspaces/<name>, ~/.claude for /root/.claude. Fails unless the file is JSON
# whose "repo" and "planRoot" lie inside the project, since only it is mounted.
headless_rewrite_args() {  # <src> <dst> <project-dir> <container-project-dir> <host-claude>
  # shellcheck disable=SC2016  # JavaScript, not shell
  node -e '
    const fs = require("fs");
    const [src, dst, proj, cproj, hc] = process.argv.slice(1);
    const a = JSON.parse(fs.readFileSync(src, "utf8"));
    for (const k of ["repo", "planRoot"]) {
      const p = a[k];
      if (typeof p !== "string" || !(p === proj || p.startsWith(proj + "/")))
        throw new Error(`args.${k} must lie inside ${proj}`);
    }
    const esc = s => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    const pairs = [[proj, cproj], [hc, "/root/.claude"]];
    if (a.scratch) pairs.unshift([a.scratch, "/tmp/plan-run-scratch"]);
    const rules = pairs.map(([from, to]) => [new RegExp(esc(from) + "(?=/|$|[^\\w.-])", "g"), to]);
    const swap = v => typeof v === "string" ? rules.reduce((s, [re, to]) => s.replace(re, to), v)
      : Array.isArray(v) ? v.map(swap)
      : v && typeof v === "object" ? Object.fromEntries(Object.entries(v).map(([k, x]) => [k, swap(x)]))
      : v;
    fs.writeFileSync(dst, JSON.stringify(swap(a), null, 2) + "\n");
  ' "$@"
}

# Bundle all refs of the repos the args file names (repo, planRoot; each once)
# into the host-only store before the container starts, since the agent can
# delete .git objects in the shared working tree.
headless_backup() {  # <args-file> <backup-dir> <stamp>
  local dir top bundle seen=$'\n'
  mkdir -p "$2" || return 1
  while IFS= read -r dir; do
    top=$(git -C "$dir" rev-parse --show-toplevel) || return 1
    [[ "$seen" == *$'\n'"$top"$'\n'* ]] && continue
    seen+="$top"$'\n'
    bundle="$2/$3-$(basename "$top").bundle"
    git -C "$top" bundle create "$bundle" --all || return 1
    info "Backup: $bundle"
  done < <(node -e 'const a = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    console.log(a.repo); console.log(a.planRoot)' "$1")
}

# The order Claude gets in a headless run.
headless_order() {  # <container-args-file>
  printf 'Start the Workflow tool with name "plan-run" and, as its args, the JSON object in %s, read with the Read tool and passed unchanged as an object. Then wait for its completion notification and reply with only its result JSON. Change nothing yourself.' "$1"
}

headless_notify() {  # <exit-code> <log>
  command -v notify-send >/dev/null 2>&1 || return 0
  notify-send "cdev: plan run ended (exit $1)" "$2" || true
}

# Runs in the container: ends every process that carries the run's CDEV_RUN, so Claude and all it started.
# `docker exec` leaves its process running when the host side dies, e.g. on a timeout.
# shellcheck disable=SC2016  # expands inside the container
HEADLESS_KILL='
  for sig in TERM KILL; do
    found=
    for env in /proc/[0-9]*/environ; do
      grep -qzxF "CDEV_RUN=$1" "$env" 2>/dev/null || continue
      pid=${env#/proc/}; kill -s "$sig" "${pid%/environ}" 2>/dev/null && found=1
    done
    [ -n "$found" ] || break
    sleep 2
  done'

# End what is left of the run, and stop the container unless someone else uses it.
headless_release() {  # <run id> <container that ran before the run, or empty>
  local cid; cid=$(agent_cid)
  [[ -n "$cid" ]] || return 0
  docker exec "$cid" bash -c "$HEADLESS_KILL" _ "$1" || true
  if [[ -n "$2" ]]; then
    info "Container: still running, as before the run."
  elif session_active "$cid"; then
    info "Container: still running, another Claude session is open in it."
  elif docker stop "$cid" >/dev/null; then
    info "Container: stopped."
  else
    warn "Container: could not be stopped, still running."
  fi
}

# The command the session runs inside the container: interactive claude, or
# with --headless the order in $CDEV_ORDER in print mode, streaming JSON.
session_cmd() {
  local claude='claude'
  # shellcheck disable=SC2016  # $CDEV_ORDER expands inside the container
  [[ -z "${HEADLESS_ARGS:-}" ]] || claude='claude -p --output-format stream-json --verbose "$CDEV_ORDER"'
  printf '%s' "if [ -f /root/.cdev-env ]; then set -a; . /root/.cdev-env; set +a; rm -f /root/.cdev-env; fi; $claude"
}

# ── Broker helpers ────────────────────────────────────────────────────────────
# Per-project host store (outside any container mount): holds the real secret
# values, the manifest, the mitmproxy CA, and the generated postfix env-file.
# Sidecar images are pinned by digest, not ":latest", because these containers hold the
# real brokered secrets (mitmproxy: secrets.env mount; postfix: env-file), so a
# malicious upstream re-tag of "latest" must not be able to swap them out.
# Refresh with: docker buildx imagetools inspect <repo>:latest --format '{{.Manifest.Digest}}'
# (pinned 2026-06-21)
MITM_IMAGE="mitmproxy/mitmproxy@sha256:00b77b5d8804c8ad18cb6caefbf9d5849e895e8986c5ce011f4ae30f4385962f"
SMTP_IMAGE="boky/postfix@sha256:aafc772384232497bed875e1eb66b4d3e54ba1ebc86e2e185a6dc1dbc48182ef"

# 8-char hash of the absolute path keeps two same-named projects distinct.
broker_hash() { printf '%s' "$PROJECT_DIR" | md5sum | cut -c1-8; }
broker_store_dir() {
  printf '%s/claude-devcontainer/%s-%s' "${XDG_CONFIG_HOME:-$HOME/.config}" "$PROJECT_NAME" "$(broker_hash)"
}
broker_active() { [[ -f "$(broker_store_dir)/broker.manifest.json" ]]; }
# ID of this project's running agent container, or empty.
agent_cid() { docker ps -q --filter "label=devcontainer.local_folder=${PROJECT_DIR}" 2>/dev/null | head -1 || true; }
# Whether Claude runs in the container. An unreadable process list counts as yes, since the callers stop or delete.
session_active() {  # <container>
  local procs
  procs=$(docker top "$1" -eo pid,args 2>/dev/null) || return 0
  grep -qE '(^|[/[:space:]])claude([[:space:]]|$)' <<<"$procs"
}
# Host-owned container definition written by setup.sh, outside the project tree.
# Passed to every devcontainer up/exec/build via --override-config so the CLI
# never reads (and an agent can never weaponise) an in-workspace .devcontainer/.
container_cfg() { printf '%s/container/devcontainer.json' "$(broker_store_dir)"; }
# Sidecar/network names embed the project name so `docker ps` is readable; the
# hash suffix keeps them unique. The in-container DNS aliases (cdev-mitm/cdev-smtp)
# are fixed and set via --network-alias, so renaming these does not affect the app.
broker_net()       { printf 'cdev-broker-%s-%s' "$PROJECT_NAME" "$(broker_hash)"; }
broker_smtp_name() { printf 'cdev-smtp-%s-%s'   "$PROJECT_NAME" "$(broker_hash)"; }
broker_mitm_name() { printf 'cdev-mitm-%s-%s'   "$PROJECT_NAME" "$(broker_hash)"; }

# Docker's default bridge MTU (1500) can exceed the host's real path MTU (e.g.
# PPPoE DSL, often 1492). TCP then hangs on anything past a few small packets
# instead of failing fast. setup.sh only bakes a --network=<name> runArg when
# install.sh's probe (mtu.conf) found actual clamping, so this is a no-op on a
# plain 1500 connection. Same name formula as setup.sh's AGENT_NET_NAME.
agent_net() { printf 'cdev-net-%s-%s' "$PROJECT_NAME" "$(broker_hash)"; }
agent_net_up() {
  local mtu; mtu=$(cat "${XDG_CONFIG_HOME:-$HOME/.config}/claude-devcontainer/mtu.conf" 2>/dev/null || true)
  [[ "$mtu" =~ ^[0-9]+$ && "$mtu" != 1500 ]] || return 0
  docker network inspect "$(agent_net)" >/dev/null 2>&1 && return 0
  docker network create --opt "com.docker.network.driver.mtu=${mtu}" "$(agent_net)" >/dev/null
}

# Start the per-project broker sidecars BEFORE the agent container, so the
# mitmproxy CA exists when the agent's postStart trusts it. Idempotent.
broker_up() {
  broker_active || return 0
  local store net has_smtp=0 has_http=0
  store=$(broker_store_dir)

  # render postfix.env (secrets) + learn which transports are configured.
  # Parse only the two boolean facts render.mjs is contracted to print; never
  # eval its stdout: render.mjs lives in the read-write workspace.
  local _render_out
  _render_out=$(node "${BROKER_DIR}/render.mjs" --store-dir "$store") \
    || { warn "Broker: render.mjs failed; skipping broker sidecars."; return 0; }
  grep -qx 'HAS_SMTP=1' <<<"$_render_out" && has_smtp=1
  grep -qx 'HAS_HTTP=1' <<<"$_render_out" && has_http=1

  net=$(broker_net)
  docker network inspect "$net" >/dev/null 2>&1 || docker network create "$net" >/dev/null

  if [[ "$has_http" == "1" ]]; then
    mkdir -p "${store}/mitmproxy"
    if ! docker ps -q --filter "name=^$(broker_mitm_name)$" | grep -q .; then
      docker rm -f "$(broker_mitm_name)" >/dev/null 2>&1 || true
      info "Starting credential-injection proxy (mitmproxy)..."
      docker run -d --rm --name "$(broker_mitm_name)" \
        --network "$net" --network-alias cdev-mitm \
        -v "${store}/mitmproxy:/home/mitmproxy/.mitmproxy" \
        -v "${BROKER_DIR}/mitm-inject.py:/cdev/mitm-inject.py:ro" \
        -v "${store}/broker.manifest.json:/cdev/broker.manifest.json:ro" \
        -v "${store}/secrets.env:/cdev/secrets.env:ro" \
        -e CDEV_MANIFEST=/cdev/broker.manifest.json \
        -e CDEV_SECRETS=/cdev/secrets.env \
        "$MITM_IMAGE" \
        mitmdump --quiet --listen-port 8080 --set block_global=false \
                 -s /cdev/mitm-inject.py >/dev/null \
        || err "Failed to start mitmproxy broker."
    fi
    # Wait for the CA so the agent's postStart (start-docker.sh) can trust it.
    local ca="${store}/mitmproxy/mitmproxy-ca-cert.pem"
    local _w; for _w in $(seq 1 15); do [[ -f "$ca" ]] && break; sleep 1; done
    [[ -f "$ca" ]] || warn "mitmproxy CA not generated within 15s. HTTPS injection may fail this session."
  fi

  if [[ "$has_smtp" == "1" ]]; then
    if ! docker ps -q --filter "name=^$(broker_smtp_name)$" | grep -q .; then
      docker rm -f "$(broker_smtp_name)" >/dev/null 2>&1 || true
      info "Starting SMTP relay (postfix)..."
      docker run -d --rm --name "$(broker_smtp_name)" \
        --network "$net" --network-alias cdev-smtp \
        --env-file "${store}/postfix.env" \
        "$SMTP_IMAGE" >/dev/null \
        || err "Failed to start SMTP relay broker."
    fi
  fi
}

# After the agent container is up, attach it to the broker network so it can
# resolve cdev-mitm / cdev-smtp, and emit --remote-env args for the session.
BROKER_ENV_ARGS=()
broker_connect() {
  broker_active || return 0
  local net cid
  net=$(broker_net)
  cid=$(agent_cid)
  [[ -n "$cid" ]] || { warn "Broker: could not find agent container to attach to network."; return 0; }
  docker network connect "$net" "$cid" 2>/dev/null || true   # ignore "already connected"

  if docker ps -q --filter "name=^$(broker_mitm_name)$" | grep -q .; then
    BROKER_ENV_ARGS+=(
      --remote-env "HTTP_PROXY=http://cdev-mitm:8080"
      --remote-env "HTTPS_PROXY=http://cdev-mitm:8080"
      --remote-env "http_proxy=http://cdev-mitm:8080"
      --remote-env "https_proxy=http://cdev-mitm:8080"
      --remote-env "NO_PROXY=localhost,127.0.0.1,cdev-smtp"
      # Trust the mitmproxy CA: system bundle (curl/git/openssl, refreshed by
      # start-docker.sh) for most tools; NODE_EXTRA_CA_CERTS for Node.
      --remote-env "NODE_EXTRA_CA_CERTS=/usr/local/share/cdev-ca/mitmproxy-ca-cert.pem"
      --remote-env "REQUESTS_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt"
    )
  fi
}

broker_teardown() {
  broker_active || return 0
  docker rm -f "$(broker_mitm_name)" "$(broker_smtp_name)" >/dev/null 2>&1 || true
  docker network rm "$(broker_net)" >/dev/null 2>&1 || true
}

# ── Broker store backup ──────────────────────────────────────────────────────
# A second host-only copy of the secret store so an accidental delete / reimage
# doesn't lose the only copy. Same 0600 host file, never in the project tree or
# a container mount. Location is configurable; default sits beside the stores.
broker_backup_base() {
  printf '%s' "${CDEV_BROKER_BACKUP_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/claude-devcontainer/_backups}"
}
broker_backup_dir() {
  local base dir meta
  base=$(realpath -m "$(broker_backup_base)")
  # Never let the backup land inside the project (it would be bind-mounted and
  # become readable by the agent, the exact thing the broker prevents).
  case "$base/" in
    "$PROJECT_DIR"/*) err "CDEV_BROKER_BACKUP_DIR must be outside the project directory ($PROJECT_DIR)." ;;
  esac
  dir="${base}/${PROJECT_NAME}"
  meta="${dir}/backup.meta.json"
  # Name collision: a backup already exists for a DIFFERENT project path, so use
  # a hash-suffixed dir so we don't clobber the other project's backup.
  if [[ -f "$meta" ]] && ! grep -q "\"projectPath\": \"${PROJECT_DIR//\//\\/}\"" "$meta" 2>/dev/null; then
    dir="${base}/${PROJECT_NAME}-$(broker_hash)"
    [[ -d "$dir" ]] || warn "Backup name collision for '${PROJECT_NAME}'. Using ${dir}."
  fi
  printf '%s' "$dir"
}

# Copy the irreplaceable store files to the backup when they differ. Regenerable
# artifacts (mitmproxy CA, postfix.env) are not backed up.
broker_backup_sync() {
  broker_active || return 0
  local store backup src dst
  store=$(broker_store_dir)
  src="${store}/secrets.env"
  # If the primary looks lost but a backup exists, do NOT overwrite the backup.
  if [[ ! -s "$src" ]]; then
    backup=$(broker_backup_dir)
    if [[ -s "${backup}/secrets.env" ]]; then
      warn "Secret store for '${PROJECT_NAME}' looks empty or lost. Restore it with: cdev-broker-restore"
    fi
    return 0
  fi
  backup=$(broker_backup_dir)
  dst="${backup}/secrets.env"
  if [[ -f "$dst" ]] && cmp -s "$src" "$dst" \
     && cmp -s "${store}/broker.manifest.json" "${backup}/broker.manifest.json" 2>/dev/null \
     && { [[ ! -f "${store}/broker.decisions.json" ]] \
          || cmp -s "${store}/broker.decisions.json" "${backup}/broker.decisions.json" 2>/dev/null; }; then
    return 0   # already in sync
  fi
  mkdir -p "$backup"; chmod 700 "$backup" 2>/dev/null || true
  cp "$src" "$dst"; chmod 600 "$dst" 2>/dev/null || true
  cp "${store}/broker.manifest.json" "${backup}/broker.manifest.json" 2>/dev/null || true
  if [[ -f "${store}/broker.decisions.json" ]]; then
    cp "${store}/broker.decisions.json" "${backup}/broker.decisions.json" 2>/dev/null || true
  fi
  printf '{\n  "project": "%s",\n  "projectPath": "%s",\n  "storeHash": "%s",\n  "backedUpAt": "%s"\n}\n' \
    "$PROJECT_NAME" "$PROJECT_DIR" "$(broker_hash)" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    > "${backup}/backup.meta.json"
  info "Secret store backed up to ${backup}."
}

# Manual restore: compare the backup with the primary store and, on difference,
# repopulate the primary from the backup (prompting unless --force).
broker_backup_restore() {
  local store backup
  store=$(broker_store_dir)
  backup=$(broker_backup_dir)
  [[ -s "${backup}/secrets.env" ]] \
    || err "No backup found for '${PROJECT_NAME}' at ${backup}."

  if [[ -f "${store}/secrets.env" ]] && cmp -s "${store}/secrets.env" "${backup}/secrets.env"; then
    info "Secret store for '${PROJECT_NAME}' already matches the backup. Nothing to restore."
    return 0
  fi

  if [[ -s "${store}/secrets.env" ]]; then
    warn "The current store and the backup differ:"
    local only_backup only_primary
    _keys() { grep -oE '^[A-Za-z_][A-Za-z0-9_]*=' "$1" | tr -d '=' | sort -u; }
    only_backup=$(comm -23 <(_keys "${backup}/secrets.env") <(_keys "${store}/secrets.env") | paste -sd' ' -)
    only_primary=$(comm -13 <(_keys "${backup}/secrets.env") <(_keys "${store}/secrets.env") | paste -sd' ' -)
    [[ -n "$only_backup" ]]  && warn "  only in backup : ${only_backup}"
    [[ -n "$only_primary" ]] && warn "  only in current: ${only_primary}"
    warn "  (values may also differ for keys present in both)"
    if [[ "$FORCE" != true ]]; then
      read -rp "Overwrite the current store with the backup? [y/N] " CONFIRM
      [[ "${CONFIRM,,}" == "y" ]] || { info "Aborted. Nothing changed."; return 0; }
    fi
  fi

  mkdir -p "$store"
  cp "${backup}/secrets.env" "${store}/secrets.env"; chmod 600 "${store}/secrets.env" 2>/dev/null || true
  [[ -f "${backup}/broker.manifest.json" ]]  && cp "${backup}/broker.manifest.json"  "${store}/broker.manifest.json"
  [[ -f "${backup}/broker.decisions.json" ]] && cp "${backup}/broker.decisions.json" "${store}/broker.decisions.json"
  success "Restored secret store for '${PROJECT_NAME}' from ${backup}."
}

# Runs at most once per day. Spawns three background jobs in parallel
# (devcontainer CLI, Sysbox CE, Claude Code inside the container),
# waits for all, then prints any update notices as a group.
check_updates() {
  if [[ -f "$UPDATE_STAMP" ]]; then
    local last; last=$(cat "$UPDATE_STAMP" 2>/dev/null || echo 0)
    [[ "$last" =~ ^[0-9]+$ ]] || last=0
    (( $(date +%s) - last < UPDATE_INTERVAL )) && return 0
  fi

  info "Checking for software updates..."
  local tmp; tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' RETURN

  # @devcontainers/cli (host npm package)
  {
    local cur lat
    cur=$(devcontainer --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)
    lat=$(timeout 5 npm info @devcontainers/cli version 2>/dev/null || true)
    if [[ -n "$cur" && -n "$lat" && "$cur" != "$lat" ]]; then
      printf '@devcontainers/cli  %s → %s\n' "$cur" "$lat"
      printf '    npm install -g @devcontainers/cli@%s\n' "$lat"
    fi
  } > "${tmp}/devcon" 2>/dev/null &

  # Sysbox CE (host package, GitHub releases)
  {
    local cur lat
    cur=$(dpkg -l sysbox-ce 2>/dev/null | awk '/sysbox-ce/{print $3}' | sed 's/-.*//' | head -1 \
      || rpm -q sysbox-ce --queryformat '%{VERSION}' 2>/dev/null || true)
    if [[ -n "$cur" ]]; then
      lat=$(timeout 5 curl -fsSL https://api.github.com/repos/nestybox/sysbox/releases/latest \
        2>/dev/null | grep '"tag_name"' | sed 's/.*"v\([^"]*\)".*/\1/' || true)
      if [[ -n "$lat" && "$cur" != "$lat" ]]; then
        printf 'sysbox-ce  %s → %s\n' "$cur" "$lat"
        printf '    install: setup.sh --sysbox-version %s\n' "$lat"
      fi
    fi
  } > "${tmp}/sysbox" 2>/dev/null &

  # @anthropic-ai/claude-code (inside the devcontainer image)
  {
    local cur lat
    cur=$(timeout 10 devcontainer exec --workspace-folder "$PROJECT_DIR" "${DC_OVERRIDE[@]}" -- \
      npm list -g --depth=0 @anthropic-ai/claude-code 2>/dev/null \
      | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)
    lat=$(timeout 5 npm info @anthropic-ai/claude-code version 2>/dev/null || true)
    if [[ -n "$cur" && -n "$lat" && "$cur" != "$lat" ]]; then
      printf '@anthropic-ai/claude-code  %s → %s\n' "$cur" "$lat"
      printf '    run with --rebuild to update\n'
    fi
  } > "${tmp}/claude" 2>/dev/null &

  wait || true

  local any=false
  for f in "${tmp}/devcon" "${tmp}/sysbox" "${tmp}/claude"; do
    if [[ -s "$f" ]]; then
      $any || { update "Updates available:"; any=true; }
      while IFS= read -r line; do
        update "  $line"
      done < "$f"
    fi
  done
  $any && echo ""

  mkdir -p "$UPDATE_CACHE_DIR"
  date +%s > "$UPDATE_STAMP"
}

# ── Claude preferences sync (host-side; host ~/.claude is NOT mounted) ─────────
# The container keeps its own login in CLAUDE_HOME_STORE (mounted rw at
# /root/.claude). The host's ~/.claude is never mounted into the container, so
# host credentials and past-session transcripts can't be read or exfiltrated.
# Instead we copy ONLY an allowlist of non-auth preference files into the store:
#   - settings.json (sandbox and claude-sync plugins stripped, auto mode forced, bypass mode disabled), and
#   - CLAUDE.md.
# Never .credentials.json, .claude.json, projects/, history, todos/, etc.
HOST_CLAUDE="${HOME}/.claude"
CLAUDE_HOME_STORE="${XDG_CONFIG_HOME:-$HOME/.config}/claude-devcontainer/claude-home"
sync_claude_prefs() {
  mkdir -p "$CLAUDE_HOME_STORE"
  local settings="${CLAUDE_HOME_STORE}/settings.json"
  # The container rewrites these as (mapped) root, so they return host-root-owned
  # and unwritable in place. Write a temp then rename over the target: rename
  # needs write on the dir (we own it), not on the root-owned file it replaces.
  # No host settings, no node, or malformed JSON (node throws): write an auto-mode-only file.
  if ! { [[ -f "${HOST_CLAUDE}/settings.json" ]] && command -v node >/dev/null 2>&1 \
         && node -e '
      const fs = require("fs");
      const [src, dst] = process.argv.slice(1);
      const m = JSON.parse(fs.readFileSync(src, "utf8"));
      delete m.sandbox;
      // claude-sync (host config sync + Bash guard installer) stays on the host.
      for (const k of Object.keys(m.enabledPlugins || {}))
        if (k.endsWith("@claude-sync")) delete m.enabledPlugins[k];
      if (m.extraKnownMarketplaces) delete m.extraKnownMarketplaces["claude-sync"];
      m.permissions = m.permissions || {};
      m.permissions.defaultMode = "auto";
      m.permissions.disableBypassPermissionsMode = "disable";
      fs.writeFileSync(dst + ".tmp", JSON.stringify(m, null, 2) + "\n");
      fs.renameSync(dst + ".tmp", dst);
    ' "${HOST_CLAUDE}/settings.json" "$settings" 2>/dev/null; }; then
    printf '{"permissions":{"defaultMode":"auto","disableBypassPermissionsMode":"disable"}}\n' > "${settings}.tmp" \
      && mv -f "${settings}.tmp" "$settings"
  fi
  if [[ -f "${HOST_CLAUDE}/CLAUDE.md" ]]; then
    cp "${HOST_CLAUDE}/CLAUDE.md" "${CLAUDE_HOME_STORE}/CLAUDE.md.tmp" 2>/dev/null \
      && mv -f "${CLAUDE_HOME_STORE}/CLAUDE.md.tmp" "${CLAUDE_HOME_STORE}/CLAUDE.md"
  fi
}

# ── 0. Preflight ──────────────────────────────────────────────────────────────

[[ -d "$PROJECT_DIR" ]] \
  || err "Project directory does not exist: $PROJECT_DIR"

[[ "$PROJECT_NAME" =~ ^[a-zA-Z0-9_.-]+$ ]] \
  || err "Project name '${PROJECT_NAME}' contains characters that are unsafe in JSON/shell. Rename the directory."

# ── Broker store restore (no Docker required) ─────────────────────────────────
if [[ "$OPEN_BROKER_RESTORE" == true ]]; then
  broker_backup_restore
  exit 0
fi

# ── Broker wizard (no Docker required) ────────────────────────────────────────
if [[ "$OPEN_BROKER_IMPORT" == true ]]; then
  command -v node >/dev/null 2>&1 || err "node is required for the secret wizard."
  [[ -f "${PROJECT_DIR}/.env" ]] \
    || err "No .env found in ${PROJECT_DIR}."
  STORE=$(broker_store_dir); mkdir -p "$STORE"
  node "${BROKER_DIR}/wizard.mjs" \
    --env "${PROJECT_DIR}/.env" --store-dir "$STORE" \
    --project "$PROJECT_NAME" --recipes "${BROKER_DIR}/recipes.json" \
    || err "Secret wizard failed."
  broker_backup_sync
  broker_active && info "Next 'cdev' in this project will start the broker automatically."
  exit 0
fi

# ── Logout (no Docker required) ───────────────────────────────────────────────
# Every devcontainer shares one credential store, so logging out is a single
# host-side operation that takes effect everywhere. Best-effort server-side
# revoke first (if Docker is up and a container is running), then the local wipe
# is the guarantee. The host's own ~/.claude is never touched.
if [[ "$OPEN_LOGOUT" == true ]]; then
  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    CONTAINER_ID=$(agent_cid)
    if [[ -n "$CONTAINER_ID" ]]; then
      info "Revoking the container's Claude grant..."
      docker exec "$CONTAINER_ID" claude /logout >/dev/null 2>&1 || true
    fi
  fi

  # Guaranteed local logout: drop the credentials and the account record from the
  # shared store so every devcontainer starts logged out on its next session.
  rm -f "${CLAUDE_HOME_STORE}/.credentials.json"
  if [[ -f "${CLAUDE_HOME_STORE}/.claude.json" ]] && command -v node >/dev/null 2>&1; then
    node -e '
      const fs = require("fs");
      const p = process.argv[1];
      try {
        const j = JSON.parse(fs.readFileSync(p, "utf8"));
        delete j.oauthAccount;
        fs.writeFileSync(p, JSON.stringify(j, null, 2) + "\n");
      } catch { /* malformed: leave it; the missing credentials file is enough */ }
    ' "${CLAUDE_HOME_STORE}/.claude.json" 2>/dev/null || true
  fi

  success "Logged out of Claude for all devcontainers."
  info "A container with a live session keeps its token until that session exits."
  exit 0
fi

command -v docker >/dev/null 2>&1 \
  || err "Docker is not installed or not in PATH."

docker info >/dev/null 2>&1 \
  || err "Docker daemon is not running. Start it first: sudo systemctl start docker"

# ── Purge mode ────────────────────────────────────────────────────────────────

PURGE_STORES="${XDG_CONFIG_HOME:-$HOME/.config}/claude-devcontainer"

# What a purge of one project deletes, one "<kind> <id> <size> <name>" per line, in the order it must go.
# The project dir is empty for a project of --all that has no container left.
# ponytail: its image is then not found, because the image's name holds only a hash of the dir; --project-dir finds it.
purge_items() {  # <project>-<hash> <project dir> <volume sizes>
  local key="$1" dir="$2" id size name ids images=""
  if [[ -n "$dir" ]]; then
    ids=$(docker ps -aq --filter "label=devcontainer.local_folder=${dir}")
    for id in $ids; do
      docker ps -a --size --filter "id=${id}" --format '{{.ID}} {{.Size}} {{.Names}}' \
        | sed -E 's/ \(virtual [^)]*\)//; s/^/container /'
      images+="$(docker inspect -f '{{.Image}}' "$id")"$'\n'
    done
    images+=$(docker images -q --no-trunc --filter "reference=vsc-*-$(printf '%s' "$dir" | sha256sum | cut -d' ' -f1)*")
  fi
  for name in "cdev-mitm-${key}" "cdev-smtp-${key}"; do
    if docker container inspect "$name" >/dev/null 2>&1; then echo "container $name - $name"; fi
  done
  for name in "cdev-broker-${key}" "cdev-net-${key}"; do
    if docker network inspect "$name" >/dev/null 2>&1; then echo "network $name - $name"; fi
  done
  name="${key}-docker-data"
  if docker volume inspect "$name" >/dev/null 2>&1; then
    size=$(awk -v name="$name" '$1 == name { print $3 }' <<<"$3")
    echo "volume $name ${size:-?} $name"
  fi
  while read -r id; do
    [[ -n "$id" ]] || continue
    size=$(docker image inspect -f '{{.Size}}' "$id" | numfmt --to=si --suffix=B)
    name=$(docker image inspect -f '{{join .RepoTags ","}}' "$id")
    echo "image $id $size ${name:-(untagged)}"
  done < <(sort -u <<<"$images")
  name="${PURGE_STORES}/${key}/backups"
  if [[ "$PURGE_BACKUPS" == true && -d "$name" ]]; then
    echo "backups $key $(du -sh "$name" | cut -f1) $name"
  fi
}

purge_delete() {  # <kind> <id>
  case "$1" in
    container) docker rm -f "$2" ;;
    network)   docker network rm "$2" ;;
    volume)    docker volume rm "$2" ;;
    image)     docker image rm "$2" ;;
    backups)   rm -rf "${PURGE_STORES:?}/${2:?}/backups" ;;
  esac >/dev/null
}

if [[ "$PURGE" == true ]]; then
  # The project dir by "<project>-<hash>", the name of its store and the suffix of all its Docker names.
  declare -A _dirs=()
  if [[ "$PURGE_ALL" == true ]]; then
    for _cfg in "${PURGE_STORES}"/*/container/devcontainer.json; do
      [[ -f "$_cfg" ]] || continue
      _cfg=${_cfg%/container/devcontainer.json}
      _dirs["${_cfg##*/}"]=""
    done
    # The label is every devcontainer's, also of other tools: only a project with a store is ours.
    while IFS= read -r _dir; do
      _key=$(PROJECT_DIR=$_dir; PROJECT_NAME=${_dir##*/}; basename "$(broker_store_dir)")
      if [[ -v _dirs["$_key"] ]]; then _dirs["$_key"]=$_dir; fi
    done < <(docker ps -a --filter label=devcontainer.local_folder --format '{{.Label "devcontainer.local_folder"}}')
  else
    [[ -f "$(container_cfg)" ]] || err "No container definition for $PROJECT_DIR, so its containers are not from here. Nothing deleted."
    _dirs["$(basename "$(broker_store_dir)")"]=$PROJECT_DIR
  fi

  # The plain table, whose volume rows are "<name> <links> <size>"; with --format Docker 29 gave no sizes.
  _volume_sizes=$(docker system df -v 2>/dev/null || true)
  _items=""
  for _key in "${!_dirs[@]}"; do
    _dir=${_dirs["$_key"]}
    _cid=""
    [[ -z "$_dir" ]] || _cid=$(PROJECT_DIR=$_dir; agent_cid)
    if [[ -n "$_cid" ]] && session_active "$_cid"; then
      warn "${_key}: skipped, a Claude session is open in its container. End it first, or stop the container with cdev-stop."
      continue
    fi
    _found=$(purge_items "$_key" "$_dir" "$_volume_sizes")
    [[ -n "$_found" ]] || continue
    info "${_dir:-$_key}:"
    while read -r _kind _id _size _name; do
      printf '    %-9s %8s  %s\n' "$_kind" "$_size" "$_name"
    done <<<"$_found"
    _items+="$_found"$'\n'
  done
  [[ -n "$_items" ]] || { info "Nothing to purge."; exit 0; }

  info "The projects, their container definitions, secrets and the Claude login stay. Databases in a volume are lost."
  if [[ "$FORCE" != true ]]; then
    [[ -t 0 ]] || { info "Nothing deleted. Add --force to delete the above."; exit 0; }
    read -rp "Delete all of the above? [y/N] " _ans
    [[ "${_ans,,}" == "y" ]] || { info "Aborted. Nothing deleted."; exit 0; }
  fi
  _failed=0
  while read -r _kind _id _size _name; do
    [[ -n "$_kind" ]] || continue
    purge_delete "$_kind" "$_id" || { warn "Could not delete the ${_kind} ${_name}."; _failed=1; }
  done <<<"$_items"
  [[ $_failed -eq 0 ]] || err "Purge incomplete. See the output above."
  success "Purged."
  exit 0
fi

info "Project : ${PROJECT_NAME}  ($PROJECT_DIR)"

# ── 1. Stop mode (does not require devcontainer.json) ─────────────────────────

if [[ "$OPEN_STOP" == true ]]; then
  info "Looking for running devcontainer..."
  CONTAINER_ID=$(agent_cid)
  if [[ -z "$CONTAINER_ID" ]]; then
    info "No running devcontainer found for $PROJECT_DIR."
  else
    docker stop "$CONTAINER_ID"
    success "Container stopped."
  fi
  exit 0
fi

# ── 2. Continue preflight for start/exec modes ────────────────────────────────

CONTAINER_CFG="$(container_cfg)"

# --regen-config rewrites the container definition from the current setup.sh
# templates (e.g. to pick up a new mount) without touching Sysbox/Docker-daemon
# DNS/etc.: --files-only skips all of that host-level work, so this is just a
# file rewrite. Does NOT restore --port/--cpus/--memory: those are one-shot
# setup.sh args, never persisted, so a prior customization needs re-specifying.
if [[ "$OPEN_REGEN_CONFIG" == true ]]; then
  info "Regenerating container definition (--regen-config)..."
  "${SCRIPT_DIR}/setup.sh" --force --files-only --project-dir "$PROJECT_DIR" \
    || err "setup.sh --force --files-only failed. See the output above."
fi

[[ -f "$CONTAINER_CFG" ]] \
  || err "No host-owned container definition found for $PROJECT_DIR
(expected: $CONTAINER_CFG)
Run setup.sh first:  ${SCRIPT_DIR}/setup.sh --project-dir $PROJECT_DIR"

# Always launch from the host-owned definition, never the agent-writable
# workspace copy. --override-config takes precedence over any .devcontainer/ in
# the project, so an injected initializeCommand / runArgs / mounts cannot run.
DC_OVERRIDE=(--override-config "$CONTAINER_CFG")

if command -v systemctl >/dev/null 2>&1 && ! systemctl is-active --quiet sysbox; then
  warn "Sysbox is not running."
  if [[ -t 0 ]]; then
    read -rp "[run] Start it now? (sudo systemctl start sysbox) [Y/n] " _ans
    [[ "${_ans,,}" == "n" ]] || sudo systemctl start sysbox \
      || err "Failed to start Sysbox. Run manually: sudo systemctl start sysbox"
  else
    err "Sysbox is not running. Start it: sudo systemctl start sysbox"
  fi
fi

docker info 2>/dev/null | grep -q "sysbox-runc" \
  || err "Sysbox is not registered with Docker.
Run setup.sh to install it:  ${SCRIPT_DIR}/setup.sh"

# ── 3. Ensure @devcontainers/cli is installed ─────────────────────────────────

if ! command -v devcontainer >/dev/null 2>&1; then
  command -v npm >/dev/null 2>&1 \
    || err "npm is not installed. Install Node.js first: https://nodejs.org"
  info "Installing @devcontainers/cli@${DEVCONTAINER_CLI_VERSION}..."
  npm install -g "@devcontainers/cli@${DEVCONTAINER_CLI_VERSION}"
  success "@devcontainers/cli installed."
fi

# ── 3b. Rebuild mode ──────────────────────────────────────────────────────────

# Bumps the CLAUDE_CODE_VERSION build arg pinned in the container definition to
# npm's latest, so a rebuild actually upgrades Claude Code. The pin stays in the
# file, so plain container recreation remains reproducible between rebuilds.
# If the lookup fails or returns garbage, the existing pin stays.
bump_claude_code_version() {
  local cfg="$1" lat
  lat=$(timeout 10 npm info @anthropic-ai/claude-code version 2>/dev/null || true)
  [[ "$lat" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
    || { warn "Could not look up the latest Claude Code. Keeping the pinned version."; return 0; }
  sed -i -E "s/(\"CLAUDE_CODE_VERSION\": \")[^\"]*\"/\1${lat}\"/" "$cfg"
  info "Claude Code pinned to ${lat}."
}

if [[ "$OPEN_REBUILD" == true ]]; then
  bump_claude_code_version "$CONTAINER_CFG"
  info "Rebuilding devcontainer image (this may take a few minutes)..."
  # ponytail: `build` (unlike up/exec) has no --override-config flag, only --config
  devcontainer build --workspace-folder "$PROJECT_DIR" --config "$CONTAINER_CFG" \
    || err "devcontainer build failed. See the output above."
  success "Image rebuilt."
fi

# ── 3c. Secret wizard for unhandled .env vars ────────────────────────────────
# On every run, if .env has variables not yet decided (brokered or acknowledged
# plain), launch the wizard so new secrets don't silently end up plain-injected.
# Skipped when not a TTY (tests/CI), with --shell, or via --no-broker-prompt.
if [[ "$OPEN_SHELL" == false && "$NO_BROKER_PROMPT" != true \
      && -s "${PROJECT_DIR}/.env" && -t 0 ]] \
   && command -v node >/dev/null 2>&1; then
  STORE=$(broker_store_dir)
  _unhandled=$(node "${BROKER_DIR}/wizard.mjs" \
    --env "${PROJECT_DIR}/.env" --store-dir "$STORE" \
    --project "$PROJECT_NAME" --recipes "${BROKER_DIR}/recipes.json" --detect 2>/dev/null \
    | sed -n 's/^UNHANDLED=//p')
  if [[ "${_unhandled:-0}" -gt 0 ]]; then
    info "${_unhandled} variable(s) in .env have not been handled by the secret broker."
    mkdir -p "$STORE"
    node "${BROKER_DIR}/wizard.mjs" \
      --env "${PROJECT_DIR}/.env" --store-dir "$STORE" \
      --project "$PROJECT_NAME" --recipes "${BROKER_DIR}/recipes.json" \
      || warn "Secret wizard exited non-zero. Continuing."
    broker_backup_sync
  fi
fi

# ── 3b. Headless run: log, container args, backup ─────────────────────────────
# All later output goes to the log in the project. The repos are bundled before
# the container starts; a failed backup starts nothing. The exit trap notifies
# on every end, early failures included.
if [[ -n "$HEADLESS_ARGS" ]]; then
  [[ "$OPEN_SHELL" == false ]] || err "--headless and --shell exclude each other."
  HEADLESS_ARGS=$(realpath "$HEADLESS_ARGS") || err "Args file not found."
  [[ "$HEADLESS_ARGS" == "$PROJECT_DIR"/* ]] || err "The args file must lie inside $PROJECT_DIR."
  _stamp=$(date +%Y%m%d-%H%M%S)
  HEADLESS_LOG="${PROJECT_DIR}/.claude/run/headless-${_stamp}.log"
  mkdir -p "$(dirname "$HEADLESS_LOG")"
  info "Headless run, log: ${HEADLESS_LOG}"
  exec >>"$HEADLESS_LOG" 2>&1 </dev/null
  trap '_rc=$?; headless_notify "$_rc" "$HEADLESS_LOG"' EXIT
  # Without this the exit trap sees status 0 when a timeout ends the run.
  trap 'exit 143' TERM INT HUP
  HEADLESS_PRIOR_CID=$(agent_cid)
  HEADLESS_CARGS="${HEADLESS_ARGS%.json}.container.json"
  headless_rewrite_args "$HEADLESS_ARGS" "$HEADLESS_CARGS" "$PROJECT_DIR" \
      "/workspaces/${PROJECT_NAME}" "$HOST_CLAUDE" \
    || err "Cannot use the args file: $HEADLESS_ARGS"
  headless_backup "$HEADLESS_ARGS" "$(broker_store_dir)/backups" "$_stamp" \
    || err "Backup failed, nothing started."
fi

# ── 4. Start the container (no-op if already running) ────────────────────────

# `up` reuses an existing container by default even after --rebuild, since
# runArgs (e.g. --dns) live outside the image it just rebuilt. Force a fresh
# container on --rebuild so config changes actually take effect.
UP_EXTRA_ARGS=()
[[ "$OPEN_REBUILD" == true ]] && UP_EXTRA_ARGS=(--remove-existing-container)

# Refresh the container's non-auth Claude preferences in the host-only store
# (settings.json/CLAUDE.md). Host credentials/transcripts are never copied or
# mounted. Runs before `devcontainer up` so the prefs exist at first start.
sync_claude_prefs

# Bring up the broker sidecars first (no-op unless a manifest exists), so the
# mitmproxy CA is generated before the agent's postStart tries to trust it.
# Tear them down on exit so secrets only live in broker memory during a session.
broker_up
if [[ -n "$HEADLESS_ARGS" ]]; then
  trap '_rc=$?; broker_teardown; headless_release "$_stamp" "$HEADLESS_PRIOR_CID"; headless_notify "$_rc" "$HEADLESS_LOG"' EXIT
else
  trap 'broker_teardown' EXIT
fi
agent_net_up

# devcontainer up goes silent for long stretches (docker layer pulls, npm
# install), which reads as "stuck". Stream the full output to a host-only log
# file and show a live spinner, elapsed time, and a ~% estimated from the last
# successful start, so the terminal always shows progress. Full detail stays in
# the log; on failure we dump its tail.
LOG_DIR="$(broker_store_dir)/logs"
mkdir -p "$LOG_DIR"
# ponytail: keep the last 5 up-logs, drop older ones
find "$LOG_DIR" -maxdepth 1 -name 'up-*.log' -printf '%T@ %p\n' 2>/dev/null \
  | sort -rn | tail -n +6 | cut -d' ' -f2- | xargs -r rm -f || true
UP_LOG="${LOG_DIR}/up-$(date +%Y%m%d-%H%M%S).log"
info "Starting devcontainer (the first run builds the image, which may take a few minutes)..."
info "Logs: ${UP_LOG}"

# stdbuf line-buffers tr so the log (and the live status below) update per line,
# not in 4 KB blocks. Otherwise the log looks frozen through a whole build /
# npm install and you can't tell running from hung. Fall back to plain tr if
# stdbuf is absent.
_flush=(); command -v stdbuf >/dev/null 2>&1 && _flush=(stdbuf -oL)
( devcontainer up --workspace-folder "$PROJECT_DIR" "${DC_OVERRIDE[@]}" "${UP_EXTRA_ARGS[@]}" 2>&1 \
    | "${_flush[@]}" tr -d '\r' > "$UP_LOG" ) &
up_pid=$!
_start=$(date +%s)

# Rough ETA: elapsed ÷ the last successful up for this project. Covers the whole
# run (build + npm install), not just buildkit steps. ponytail: crude, since a rebuild
# vs a container-reuse swings it, so it's a "~", not a promise; 240s seeds the
# first run before any real measurement exists.
_baseline=$(cat "${LOG_DIR}/last-up-secs" 2>/dev/null || true)
[[ "$_baseline" =~ ^[1-9][0-9]*$ ]] || _baseline=240

if [[ -t 1 ]]; then
  _spin='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'; _i=0
  _quiet_note=90                   # after this many seconds of no new log output,
  _last_size=0; _quiet_since=$_start  # annotate "(quiet Ns)": the log stopped growing
  _probe_every=30; _last_probe=0   # while quiet, actively probe this often to KNOW
  while kill -0 "$up_pid" 2>/dev/null; do
    _i=$(( (_i + 1) % ${#_spin} ))
    _now=$(date +%s); _el=$(( _now - _start ))
    _pct=$(( _el * 100 / _baseline )); (( _pct > 99 )) && _pct=99
    # track when the log last grew: output flowing means it's working; a long
    # pause is just that, a pause (npm install / a big pull go quiet too).
    _size=$(stat -c%s "$UP_LOG" 2>/dev/null || echo 0)
    (( _size > _last_size )) && { _last_size=$_size; _quiet_since=$_now; }
    _quiet=$(( _now - _quiet_since )); _q=""
    if (( _quiet >= _quiet_note )); then
      _q="(quiet ${_quiet}s) "
      # Quiet ≠ broken, so don't guess: probe the one thing that actually hangs
      # here: DNS. If the container exists, resolve inside it; a pass means it's
      # working (just slow), a fail means it's genuinely stuck on the network.
      if (( _now - _last_probe >= _probe_every )); then
        _last_probe=$_now
        _cid=$(agent_cid)
        if [[ -z "$_cid" ]]; then
          _v="\e[0;33mstill building the image (no container yet); 'docker stats' shows if it's doing work\e[0m"
        elif timeout 6 docker exec "$_cid" getent hosts registry.npmjs.org >/dev/null 2>&1; then
          _v="\e[0;32mDNS OK inside the container: working, just slow\e[0m"
        else
          _v="\e[0;31mDNS is FAILING inside the container: stuck on the network, not just slow\e[0m"
        fi
        printf '\r\e[K[run] quiet %ds: %b\n' "$_quiet" "$_v"
      fi
    fi
    # newest human status: devcontainer emits JSON {"text":"…"}; fall back to the
    # raw last line for plain build output. Live proof of what it's actually doing.
    # grep may match nothing early in a build; under pipefail+errexit that would
    # abort run.sh, so tolerate the empty case.
    _msg=$(grep -o '"text":"[^"]*"' "$UP_LOG" 2>/dev/null | tail -1 | sed 's/.*"text":"//;s/"$//') || true
    [[ -z "$_msg" ]] && _msg=$(tail -n1 "$UP_LOG" 2>/dev/null)
    _msg=$(printf '%s' "$_msg" | tr -cd '[:print:]' | cut -c1-48)
    printf '\r\e[0;34m[run]\e[0m %s ~%d%% %02d:%02d  %s%s\e[K' \
      "${_spin:$_i:1}" "$_pct" $((_el / 60)) $((_el % 60)) "$_q" "$_msg"
    sleep 0.2
  done
  printf '\r\e[K'
fi

up_rc=0; wait "$up_pid" || up_rc=$?
if [[ $up_rc -ne 0 ]]; then
  tail -n 40 "$UP_LOG" >&2 2>/dev/null || true
  err "devcontainer up failed. Full log: ${UP_LOG}"
fi
UP_JSON=$(grep '"outcome"' "$UP_LOG" | tail -1) || true

printf '%s\n' "$UP_JSON" | grep -q '"outcome":"success"' \
  || err "Container did not start successfully.
Result: $UP_JSON"

success "Container is up."
# Calibrate the next run's ETA from this successful one.
printf '%s' "$(( $(date +%s) - _start ))" > "${LOG_DIR}/last-up-secs" 2>/dev/null || true

# Verify the container actually launched under Sysbox, not just that Sysbox is
# registered with Docker. Without host isolation, container-root is host-root, so
# this is a hard stop, not a warning.
_cid=$(agent_cid)
[[ -n "$_cid" ]] || err "Could not find the started container to verify its runtime."
_runtime=$(docker inspect -f '{{.HostConfig.Runtime}}' "$_cid" 2>/dev/null || true)
[[ "$_runtime" == "sysbox-runc" ]] \
  || err "Refusing to continue: container runtime is '${_runtime:-unknown}', not sysbox-runc.
Host isolation is NOT in effect. Re-run ${SCRIPT_DIR}/setup.sh and rebuild."

# Show the auto-assigned host ports. Docker picks a free ephemeral port per
# container port (see setup.sh appPort), so multiple projects run without
# clashing, but that means the host port differs each session, so print it.
# A container can't query its own published host ports, so also hand the map
# into the session as $CDEV_PORTS: both you (echo $CDEV_PORTS) and Claude can
# read it any time to know where a dev server landed on the host.
_ports=$(docker port "$_cid" 2>/dev/null \
  | sed -n 's#^\([0-9]*\)/tcp -> 127\.0\.0\.1:\([0-9]*\)$#\1 \2#p' | sort -n)
CDEV_PORTS=""
if [[ -n "$_ports" ]]; then
  info "Forwarded ports (container → host, this session):"
  while read -r _c _h; do
    [[ -n "$_c" ]] || continue
    info "$(printf '    %-5s → localhost:%s' "$_c" "$_h")"
    CDEV_PORTS+="${_c}=localhost:${_h} "
  done <<<"$_ports"
  CDEV_PORTS="${CDEV_PORTS% }"
  info "  (inside the session: echo \$CDEV_PORTS, or just ask Claude)"
fi
# Passed to the session below via --remote-env (shell and claude alike).
CDEV_PORT_ARGS=()
[[ -n "$CDEV_PORTS" ]] && CDEV_PORT_ARGS=(--remote-env "CDEV_PORTS=${CDEV_PORTS}")

# devcontainer exec starts a fresh process env, not the host shell's. Without
# forwarding these the container falls back to the base image's profile
# defaults (e.g. TERM=xterm, no COLORTERM), so Claude Code's TUI can't detect
# truecolor support and renders things like the text-selection highlight in a
# color indistinguishable from the background.
TERM_ARGS=()
[[ -n "${TERM:-}" ]] && TERM_ARGS+=(--remote-env "TERM=${TERM}")
[[ -n "${COLORTERM:-}" ]] && TERM_ARGS+=(--remote-env "COLORTERM=${COLORTERM}")

# Attach the agent to the broker network and collect proxy/CA env for the session.
broker_connect

# Keep the second host-only copy of the secret store current (picks up manual
# edits and rotations to secrets.env). No-op unless the broker is active.
broker_backup_sync

# ── 5. Software update notifications (once per day) ───────────────────────────
check_updates

# ── 5b. Trust-model reminder ──────────────────────────────────────────────────
# Sysbox is the boundary. The in-container .git masks are guardrails a determined
# container-root agent can lift, and outbound is unrestricted by design, so the
# host must still review the workspace before acting on it.
warn "Containment reminder:"
warn "  • Sysbox isolates the container; in-container .git masks are guardrails,"
warn "    not a hard wall. Review .git/hooks, .git/config and any build scripts"
warn "    on the HOST before running git/builds there."
warn "  • The agent has unrestricted outbound network access by design."

# ── 6. Open Claude Code (or a shell) inside the container ────────────────────

# Parse .env from the project directory into `export KEY=VALUE` lines
# (printf %q so any value survives bash re-parsing). The lines are piped into
# the container over stdin (unlike --remote-env they never appear in the
# host's process list) and staged in a root-only file that the session
# sources and deletes before claude starts. Re-parsed on every run, so editing
# .env and re-running this script refreshes the variables in an already-running
# container without a restart.
ENV_EXPORTS=""
ENV_COUNT=0
if [[ -f "${PROJECT_DIR}/.env" ]]; then
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ "$line" =~ ^[[:space:]]*$ ]] && continue
    line="${line#export }"
    [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
    _key="${BASH_REMATCH[1]}"
    _val="${BASH_REMATCH[2]}"
    [[ "$_val" =~ ^\"(.*)\"$ || "$_val" =~ ^\'(.*)\'$ ]] && _val="${BASH_REMATCH[1]}"
    ENV_EXPORTS+="export ${_key}=$(printf '%q' "$_val")"$'\n'
    ENV_COUNT=$((ENV_COUNT + 1))
  done < "${PROJECT_DIR}/.env"
fi

if [[ "$OPEN_SHELL" == true ]]; then
  info "Opening bash session inside container..."
  devcontainer exec --workspace-folder "$PROJECT_DIR" "${DC_OVERRIDE[@]}" \
    "${BROKER_ENV_ARGS[@]}" "${CDEV_PORT_ARGS[@]}" "${TERM_ARGS[@]}" -- bash -l
else
  # Stage parsed .env variables in the container (root-only file, via stdin).
  # Always written, even when empty, so a staging file left behind by a killed
  # session is overwritten and its stale secrets can't leak into this one.
  printf '%s' "$ENV_EXPORTS" | devcontainer exec --workspace-folder "$PROJECT_DIR" "${DC_OVERRIDE[@]}" -- \
    bash -c 'umask 077 && cat > /root/.cdev-env' \
    || err "Failed to stage .env variables in the container."
  (( ENV_COUNT > 0 )) && info "Loaded ${ENV_COUNT} variable(s) from .env for this session."

  # Mask .env with an empty bind mount inside the container (host file untouched).
  # Sysbox grants CAP_SYS_ADMIN inside the container so the mount call works.
  # Guard is on file existence, not on whether any vars were parsed, so a
  # comments-only .env is still masked.
  if [[ -f "${PROJECT_DIR}/.env" ]]; then
    _env_path="/workspaces/${PROJECT_NAME}/.env"
    devcontainer exec --workspace-folder "$PROJECT_DIR" "${DC_OVERRIDE[@]}" -- \
      bash -c "tmp=\$(mktemp) && mount --bind \"\$tmp\" '${_env_path}' && rm -f \"\$tmp\"" \
      2>/dev/null || true
  fi

  # The wrapper sources and deletes the staged env file before claude starts, so
  # secrets then live only in the session's process environment. No /logout on
  # exit: the container holds its OWN persistent Claude login (a separate OAuth
  # grant in the shared store), so it survives across sessions and never touches
  # the host's grant. Use `cdev-logout` to revoke the container's login.
  if [[ -n "$HEADLESS_ARGS" ]]; then
    info "Starting the plan run inside the container..."
    _rc=0
    devcontainer exec --workspace-folder "$PROJECT_DIR" "${DC_OVERRIDE[@]}" \
      --remote-env "CDEV_RUN=${_stamp}" \
      --remote-env "CDEV_ORDER=$(headless_order "/workspaces/${PROJECT_NAME}${HEADLESS_CARGS#"$PROJECT_DIR"}")" \
      "${BROKER_ENV_ARGS[@]}" "${CDEV_PORT_ARGS[@]}" \
      -- bash -lc "$(session_cmd)" || _rc=$?
    info "Plan run ended with exit code ${_rc}."
    exit "$_rc"
  fi
  info "Opening Claude Code session inside container..."
  devcontainer exec --workspace-folder "$PROJECT_DIR" "${DC_OVERRIDE[@]}" \
    "${BROKER_ENV_ARGS[@]}" "${CDEV_PORT_ARGS[@]}" "${TERM_ARGS[@]}" \
    -- bash -ic "$(session_cmd)"
  info "Session closed. Container login preserved (host untouched)."
fi
