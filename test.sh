#!/usr/bin/env bash
# test.sh: host-side test suite for claude-devcontainer.
# Needs only bash, git and node; no Docker, Sysbox, sudo or network.
# Tests the real shipped code: setup.sh runs in --files-only mode, and the
# generated scripts (git-guard.sh, start-docker.sh) are exercised directly.
#
# Usage: ./test.sh
#
# Checks pass args to `bash -c '...' _ "$arg"` single-quoted on purpose, so
# the child shell expands them.
# shellcheck disable=SC2016
set -uo pipefail
cd "$(dirname "$0")" || exit 1

PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); printf '  \e[0;32mok\e[0m   %s\n' "$*"; }
fail() { FAIL=$((FAIL + 1)); printf '  \e[0;31mFAIL\e[0m %s\n' "$*"; }
# check <description> <command...>: passes if the command exits 0
check()  { local desc="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$desc"; else fail "$desc"; fi; }
# checkf <description> <command...>: passes if the command exits non-zero
checkf() { local desc="$1"; shift; if "$@" >/dev/null 2>&1; then fail "$desc"; else ok "$desc"; fi; }
section() { printf '\n\e[0;34m── %s\e[0m\n' "$*"; }

command -v git  >/dev/null || { echo "git is required to run the tests";  exit 1; }
command -v node >/dev/null || { echo "node is required to run the tests"; exit 1; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
# Keep any host-store writes inside the sandbox (real runs use ~/.config).
export XDG_CONFIG_HOME="$TMP/xdg"
# Same, for setup.sh's host-methods lookup (real ~/.claude/skills must not leak in).
export HOST_CLAUDE="$TMP/no-such-host-claude"
export CDEV_CLAUDE_CONFIG_DIRS="$TMP/no-such-claude-config"

# ── 1. Syntax and lint ────────────────────────────────────────────────────────
section "Syntax & lint"

for f in install.sh setup.sh run.sh aliases.sh test.sh; do
  check "bash -n $f" bash -n "$f"
done
if command -v shellcheck >/dev/null 2>&1; then
  check "shellcheck install.sh setup.sh run.sh aliases.sh test.sh" \
    shellcheck install.sh setup.sh run.sh aliases.sh test.sh
else
  echo "  skip shellcheck (not installed)"
fi

# ── 2. setup.sh --files-only generates a valid project config ────────────────
section "setup.sh file generation"

PROJ="$TMP/myproj"
mkdir -p "$PROJ"
git -C "$PROJ" init -q
git -C "$PROJ" config user.name 'Test "Quote" User'
git -C "$PROJ" config user.email 'test@example.com'
printf 'node_modules/\ndist' > "$PROJ/.gitignore"   # deliberately no trailing newline

check "setup.sh --files-only runs" \
  ./setup.sh --files-only --node-version 22 --port 4000 --project-dir "$PROJ"

# The container definition lives host-only, outside the project tree, in the
# per-project store: <XDG>/claude-devcontainer/<name>-<hash>/container.
PROJ_HASH=$(printf '%s' "$(realpath "$PROJ")" | md5sum | cut -c1-8)
DC="$XDG_CONFIG_HOME/claude-devcontainer/myproj-${PROJ_HASH}/container"
check "definition lives outside the project tree" test ! -e "$PROJ/.devcontainer"
for f in devcontainer.json Dockerfile start-docker.sh git-guard.sh; do
  check "generated: $f" test -f "$DC/$f"
done
check "start-docker.sh is executable" test -x "$DC/start-docker.sh"
check "git-guard.sh is executable"    test -x "$DC/git-guard.sh"

check "devcontainer.json is valid JSON with expected content" node -e '
  const c = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
  const assert = (cond, msg) => { if (!cond) { console.error(msg); process.exit(1); } };
  assert(c.runArgs.includes("--runtime=sysbox-runc"), "sysbox runtime missing");
  const claudeHomeMount = c.mounts.find(m => /target=\/root\/\.claude,/.test(m) && !m.includes("readonly"));
  assert(claudeHomeMount, "writable /root/.claude store mount missing");
  assert(claudeHomeMount.includes("claude-devcontainer/claude-home"),
    "/root/.claude must mount the claude-devcontainer store, not something else");
  const claudeHomeSource = claudeHomeMount.match(/^source=([^,]+),/)[1];
  assert(claudeHomeSource !== process.env.HOME + "/.claude",
    "the real host ~/.claude must NOT be the source of the /root/.claude mount");
  const npmCacheMount = c.mounts.find(m => /target=\/root\/\.npm,/.test(m) && !m.includes("readonly"));
  assert(npmCacheMount, "writable /root/.npm cache mount missing");
  assert(npmCacheMount.includes("claude-devcontainer/npm-cache"),
    "/root/.npm must mount the global npm-cache store, not something else");
  assert(c.postStartCommand === "/usr/local/bin/cdev-start",
    "postStartCommand must be the baked-in path, not a workspace file");
  assert(!("forwardPorts" in c), "forwardPorts should not be used (CLI ignores it)");
  assert(c.appPort.includes("127.0.0.1::4000"), "extra --port not published as an ephemeral loopback port");
  assert(c.appPort.includes("127.0.0.1::3000"), "standard port 3000 not published as an ephemeral loopback port");
  assert(!c.appPort.some(p => /:1\d000:/.test(p)), "host ports must be ephemeral (no fixed +10000 mapping)");
  assert(c.containerEnv.GIT_AUTHOR_NAME === process.argv[2], "git author name (JSON escaping)");
  assert(c.containerEnv.GIT_COMMITTER_EMAIL === "test@example.com", "git committer email");
  assert(c.remoteUser === "root", "remoteUser");
' "$DC/devcontainer.json" 'Test "Quote" User'

check "Dockerfile sets IS_SANDBOX and installs guard" \
  bash -c 'grep -q "ENV IS_SANDBOX=1" "$1" && grep -q "COPY git-guard.sh /usr/local/bin/git" "$1"' _ "$DC/Dockerfile"
check "Dockerfile sets CLAUDE_CONFIG_DIR to the shared /root/.claude mount" \
  grep -q 'ENV CLAUDE_CONFIG_DIR=/root/.claude' "$DC/Dockerfile"
check "Dockerfile disables the Claude Code auto-updater" \
  grep -q 'ENV DISABLE_AUTOUPDATER=1' "$DC/Dockerfile"
check "Dockerfile bakes start-docker.sh into the image" \
  grep -q 'COPY start-docker.sh /usr/local/bin/cdev-start' "$DC/Dockerfile"
check "devcontainer.json mounts broker CA dir" \
  grep -q 'target=/usr/local/share/cdev-ca' "$DC/devcontainer.json"
check "start-docker.sh trusts broker CA when present" \
  grep -q 'cdev-ca/mitmproxy-ca-cert.pem' "$DC/start-docker.sh"

# ── 2a. Host methods (skills/commands/…) mounted read-only, if present ────────
section "host-authored methods (read-only mounts)"

METHOD_DIRS=(commands agents skills rules workflows output-styles)
METHC="$TMP/host-claude-methods"
mkdir -p "$METHC/hooks"
for d in "${METHOD_DIRS[@]}"; do mkdir -p "$METHC/$d"; done
echo x > "$METHC/skills/example.md"
HOST_CLAUDE="$METHC" ./setup.sh --files-only --force --node-version 22 --project-dir "$PROJ" >/dev/null 2>&1

for d in "${METHOD_DIRS[@]}"; do
  check "present dir ($d) mounted read-only" \
    grep -qF "source=$METHC/$d,target=/root/.claude/$d,type=bind,readonly=true" "$DC/devcontainer.json"
done
checkf "hooks/ (host Bash guard) never mounted" grep -q 'target=/root/.claude/hooks' "$DC/devcontainer.json"
check "devcontainer.json still valid JSON" node -e \
  'JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"))' "$DC/devcontainer.json"

# None of the five exist on the host: none mounted (the common case).
rm -rf "$METHC"; mkdir -p "$METHC"
HOST_CLAUDE="$METHC" ./setup.sh --files-only --force --node-version 22 --project-dir "$PROJ" >/dev/null 2>&1
for d in "${METHOD_DIRS[@]}"; do
  checkf "absent dir ($d) not mounted" grep -q "target=/root/.claude/$d" "$DC/devcontainer.json"
done

# Auth/session must never be reachable this way, no matter what's on the host.
mkdir -p "$METHC/projects/keep"
echo x > "$METHC/.claude.json"
echo x > "$METHC/.credentials.json"
HOST_CLAUDE="$METHC" ./setup.sh --files-only --force --node-version 22 --project-dir "$PROJ" >/dev/null 2>&1
checkf "host .claude.json never mounted"    grep -q 'target=/root/.claude/\.claude\.json'    "$DC/devcontainer.json"
checkf "host .credentials.json never mounted" grep -q 'target=/root/.claude/\.credentials\.json' "$DC/devcontainer.json"
checkf "host projects/ never mounted"       grep -q 'target=/root/.claude/projects'          "$DC/devcontainer.json"

# ── 2b. Host status-line binary mounted read-only at its host path ─────────
section "host status line (read-only mount)"

FAKEHOME="$TMP/fakehome"
mkdir -p "$FAKEHOME/bin" "$METHC"
printf '#!/bin/sh\necho bar\n' > "$FAKEHOME/bin/cs"; chmod +x "$FAKEHOME/bin/cs"
printf '{"statusLine":{"type":"command","command":"%s/bin/cs render"}}\n' "$FAKEHOME" \
  > "$METHC/settings.json"
HOME="$FAKEHOME" HOST_CLAUDE="$METHC" ./setup.sh --files-only --force --node-version 22 --project-dir "$PROJ" >/dev/null 2>&1
check "status-line binary mounted at its host path" \
  grep -qF "source=$FAKEHOME/bin/cs,target=$FAKEHOME/bin/cs,type=bind,readonly=true" "$DC/devcontainer.json"

# A system command (or a missing binary) is never mounted, because it would shadow the
# image's own binary.
printf '{"statusLine":{"type":"command","command":"/usr/bin/env cs render"}}\n' > "$METHC/settings.json"
HOME="$FAKEHOME" HOST_CLAUDE="$METHC" ./setup.sh --files-only --force --node-version 22 --project-dir "$PROJ" >/dev/null 2>&1
checkf "status line outside \$HOME not mounted" grep -q '/usr/bin/env' "$DC/devcontainer.json"
check "devcontainer.json still valid JSON after status-line pass" node -e \
  'JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"))' "$DC/devcontainer.json"
rm -f "$METHC/settings.json"

# ── 2b-i. Config repos (CDEV_CLAUDE_CONFIG_DIRS) mounted read-only ───────────
section "config repos (read-only mounts)"

CFG_A="$FAKEHOME/Projects/claude-config"; CFG_B="$TMP/outside-config"
mkdir -p "$CFG_A" "$CFG_B"
HOME="$FAKEHOME" CDEV_CLAUDE_CONFIG_DIRS="$CFG_A:$CFG_B:$TMP/missing-config" \
  ./setup.sh --files-only --force --node-version 22 --project-dir "$PROJ" >/dev/null 2>&1
check "config repo mounted at its host path" \
  grep -qF "source=$CFG_A,target=$CFG_A,type=bind,readonly=true" "$DC/devcontainer.json"
check "config repo under \$HOME also mounted at /root/<path> (for @~/ imports)" \
  grep -qF "source=$CFG_A,target=/root/Projects/claude-config,type=bind,readonly=true" "$DC/devcontainer.json"
check "second config repo mounted at its host path" \
  grep -qF "source=$CFG_B,target=$CFG_B,type=bind,readonly=true" "$DC/devcontainer.json"
checkf "config repo outside \$HOME gets no /root mount" \
  grep -qF "source=$CFG_B,target=/root/" "$DC/devcontainer.json"
checkf "missing config repo not mounted" grep -qF "$TMP/missing-config" "$DC/devcontainer.json"
check "devcontainer.json still valid JSON after config-repo pass" node -e \
  'JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"))' "$DC/devcontainer.json"

HOME="$FAKEHOME" CDEV_CLAUDE_CONFIG_DIRS="" \
  ./setup.sh --files-only --force --node-version 22 --project-dir "$PROJ" >/dev/null 2>&1
checkf "empty CDEV_CLAUDE_CONFIG_DIRS mounts no config repo" \
  grep -qF "source=$CFG_A" "$DC/devcontainer.json"

# ── 2c. Container DNS pinning ────────────────────────────────────────────────
# A saved dns.conf is baked into runArgs as --dns; IPv6/link-local/loopback are
# dropped so the container never inherits a poisoned host resolv.conf.
section "container DNS pinning"

DNS_CONF="$XDG_CONFIG_HOME/claude-devcontainer/dns.conf"
mkdir -p "$(dirname "$DNS_CONF")"
printf '10.9.8.7\nfe80::1%%2\n127.0.0.53\n10.9.8.6\n' > "$DNS_CONF"
./setup.sh --files-only --force --node-version 22 --project-dir "$PROJ" >/dev/null 2>&1
check "saved IPv4 nameservers baked into runArgs, IPv6/loopback dropped" node -e '
  const c = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
  const assert = (cond, msg) => { if (!cond) { console.error(msg); process.exit(1); } };
  assert(c.runArgs.includes("--runtime=sysbox-runc"), "sysbox runtime clobbered by DNS args");
  assert(c.runArgs.includes("--dns=10.9.8.7"), "first IPv4 nameserver not pinned");
  assert(c.runArgs.includes("--dns=10.9.8.6"), "second IPv4 nameserver not pinned");
  assert(!c.runArgs.some(a => a.includes(":")), "IPv6 / link-local nameserver leaked into --dns");
  assert(!c.runArgs.includes("--dns=127.0.0.53"), "loopback (systemd stub) leaked into --dns");
' "$DC/devcontainer.json"
rm -f "$DNS_CONF"

# ── 2d. Container network MTU pinning ───────────────────────────────────────
# A clamped mtu.conf (PPPoE DSL etc.) gets its own --network runArg; a plain
# 1500 does not, since Docker's default bridge already behaves correctly then.
section "container network MTU pinning"

MTU_CONF="$XDG_CONFIG_HOME/claude-devcontainer/mtu.conf"
mkdir -p "$(dirname "$MTU_CONF")"
printf '1492\n' > "$MTU_CONF"
./setup.sh --files-only --force --node-version 22 --project-dir "$PROJ" >/dev/null 2>&1
check "clamped MTU gets a --network runArg" \
  grep -q -- '--network=cdev-net-' "$DC/devcontainer.json"

printf '1500\n' > "$MTU_CONF"
./setup.sh --files-only --force --node-version 22 --project-dir "$PROJ" >/dev/null 2>&1
checkf "plain 1500 MTU does not add a --network runArg" \
  grep -q -- '--network=cdev-net-' "$DC/devcontainer.json"
rm -f "$MTU_CONF"

# ── 2e. Resource caps (--cpus / --memory runArgs) ───────────────────────────
section "resource caps (--cpus / --memory)"

./setup.sh --files-only --force --node-version 22 --cpus 2 --memory 4g --project-dir "$PROJ" >/dev/null 2>&1
check "explicit --cpus baked into runArgs"   grep -q '"--cpus=2"' "$DC/devcontainer.json"
check "explicit --memory baked into runArgs" grep -q '"--memory=4g"' "$DC/devcontainer.json"

./setup.sh --files-only --force --node-version 22 --project-dir "$PROJ" >/dev/null 2>&1
checkf "no --cpus cap by default"   grep -q -- '--cpus=' "$DC/devcontainer.json"
checkf "no --memory cap by default" grep -q -- '--memory=' "$DC/devcontainer.json"

# ── 2f. Build-dependency pinning (reproducible images) ───────────────────────
section "build dependency pinning"

check "Dockerfile pins claude-code via build arg" \
  grep -qF 'npm install -g @anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}' "$DC/Dockerfile"
check "Dockerfile declares CLAUDE_CODE_VERSION arg" \
  grep -q 'ARG CLAUDE_CODE_VERSION' "$DC/Dockerfile"
check "devcontainer.json passes CLAUDE_CODE_VERSION build arg" \
  grep -q '"CLAUDE_CODE_VERSION"' "$DC/devcontainer.json"
check "Dockerfile installs Node via signed apt repo" \
  grep -q 'signed-by=/etc/apt/keyrings/nodesource.asc' "$DC/Dockerfile"
checkf "Dockerfile does not pipe the NodeSource setup script into bash" \
  grep -q 'deb.nodesource.com/setup_' "$DC/Dockerfile"
checkf "Dockerfile installs no unpinned @latest package" grep -q '@latest' "$DC/Dockerfile"
checkf "Dockerfile ARGs carry no second copy of the version defaults" \
  grep -qE '^ARG (NODE|CLAUDE_CODE)_VERSION=' "$DC/Dockerfile"

# A re-run of setup (cdev-setup / --regen-config) keeps a pin that a rebuild
# already bumped past the host's claude and the default, instead of downgrading.
sed -i -E 's/("CLAUDE_CODE_VERSION": ")[^"]*"/\199.0.0"/' "$DC/devcontainer.json"
./setup.sh --files-only --force --node-version 22 --project-dir "$PROJ" >/dev/null 2>&1
check "setup re-run keeps a newer existing Claude Code pin" \
  grep -qF '"CLAUDE_CODE_VERSION": "99.0.0"' "$DC/devcontainer.json"

# ── 2g. Sysbox download is checksum-pinned (not "always latest") ──────────────
section "Sysbox checksum pinning"

SYSBOX_PIN=$(sed -n 's/^SYSBOX_DEFAULT_VERSION="\(.*\)"/\1/p' setup.sh)

check "default Sysbox version is pinned"    test -n "$SYSBOX_PIN"
check "pinned version clears the Docker 29 floor" \
  test "$(printf '0.7.1\n%s\n' "$SYSBOX_PIN" | sort -V | head -1)" = "0.7.1"
check "pinned amd64 checksum present"       grep -q "sysbox-ce_${SYSBOX_PIN}.linux_amd64.deb" setup.sh
check "pinned arm64 checksum present"       grep -q "sysbox-ce_${SYSBOX_PIN}.linux_arm64.deb" setup.sh
check "verify_checksum hard-fails on a pinned mismatch" \
  grep -q 'does not match the pinned checksum' setup.sh
checkf "setup.sh does not auto-fetch the latest Sysbox release" \
  grep -q 'releases/latest' setup.sh

# ── 2h. Summary box reflects the container-only login model ───────────────────
section "summary box auth message"

SUMMARY=$(./setup.sh --files-only --force --node-version 22 --project-dir "$PROJ" 2>&1)
check  "summary shows the container-login instruction" \
  bash -c 'printf "%s" "$1" | grep -q "Log in once there"' _ "$SUMMARY"
checkf "summary does not mention host login sync" \
  bash -c 'printf "%s" "$1" | grep -q "synced into the container automatically"' _ "$SUMMARY"

# ── 3. .gitignore amendment ───────────────────────────────────────────────────
section ".gitignore amendment"

check "appends .env"           grep -qx '.env'           "$PROJ/.gitignore"
check "does not append .devcontainer/" bash -c '! grep -qx ".devcontainer/" "$1"' _ "$PROJ/.gitignore"
check "keeps existing entries" grep -qx 'node_modules/'  "$PROJ/.gitignore"
check "repairs missing trailing newline (no merged lines)" grep -qx 'dist' "$PROJ/.gitignore"

LINES_BEFORE=$(wc -l < "$PROJ/.gitignore")
./setup.sh --files-only --force --node-version 22 --project-dir "$PROJ" >/dev/null 2>&1
LINES_AFTER=$(wc -l < "$PROJ/.gitignore")
check "idempotent on re-run" test "$LINES_BEFORE" -eq "$LINES_AFTER"

PROJ2="$TMP/no-gitignore"
mkdir -p "$PROJ2"
./setup.sh --files-only --force --node-version 22 --project-dir "$PROJ2" >/dev/null 2>&1
check "does not create a .gitignore" test ! -e "$PROJ2/.gitignore"

# ── 3b. Host-editable ACL on the project dir ─────────────────────────────────
# The session runs as container root and Sysbox's idmapped workspace mount is
# the identity across the userns, so without this ACL the files it creates are
# owned by root on the host. The default entry is what makes new files editable.
section "project-dir ACL"

if command -v setfacl >/dev/null 2>&1 \
   && setfacl -m "u:$(id -un):rwX" "$TMP" 2>/dev/null; then
  ACL=$(getfacl -pE "$PROJ" 2>/dev/null)
  check "grants the invoking user rwx"      grep -qx "user:$(id -un):rwx" <<<"$ACL"
  check "sets an inherited default entry"   grep -qx "default:user:$(id -un):rwx" <<<"$ACL"
  # Files created after setup inherit it; that is the case the fix exists for.
  : > "$PROJ/acl-inherit-probe"
  check "new files inherit the user entry" \
    grep -qx "user:$(id -un):rwx" <<<"$(getfacl -pE "$PROJ/acl-inherit-probe" 2>/dev/null)"
  rm -f "$PROJ/acl-inherit-probe"
else
  echo "  skip ACL tests (no setfacl, or $TMP has no ACL support)"
fi

# ── 4. Input validation ───────────────────────────────────────────────────────
section "Input validation"

mkdir -p "$TMP/bad name"
checkf "rejects project name with spaces" \
  ./setup.sh --files-only --force --project-dir "$TMP/bad name"
checkf "rejects invalid port" \
  ./setup.sh --files-only --force --port 99999 --project-dir "$PROJ"
checkf "rejects invalid node version" \
  ./setup.sh --files-only --force --node-version abc --project-dir "$PROJ"
checkf "rejects invalid --cpus (non-numeric)" \
  ./setup.sh --files-only --force --cpus abc --project-dir "$PROJ"
checkf "rejects invalid --cpus (negative)" \
  ./setup.sh --files-only --force --cpus -1 --project-dir "$PROJ"
checkf "rejects invalid --cpus (zero)" \
  ./setup.sh --files-only --force --cpus 0 --project-dir "$PROJ"
checkf "rejects invalid --memory (bad suffix)" \
  ./setup.sh --files-only --force --memory 4gb --project-dir "$PROJ"
checkf "rejects invalid --memory (non-numeric)" \
  ./setup.sh --files-only --force --memory abc --project-dir "$PROJ"
checkf "rejects invalid --memory (zero)" \
  ./setup.sh --files-only --force --memory 0 --project-dir "$PROJ"

# ── 5. git-guard: push blocked (incl. --no-verify), everything else passes ───
section "git-guard"

GUARD="$TMP/git-guard"
# Point REAL_GIT at echo so pass-through is observable without running git
sed 's|^REAL_GIT=/usr/bin/git$|REAL_GIT=/usr/bin/echo|' "$DC/git-guard.sh" > "$GUARD"
chmod +x "$GUARD"
check "test copy patched" grep -q 'REAL_GIT=/usr/bin/echo' "$GUARD"

checkf "blocks: git push"                    "$GUARD" push
checkf "blocks: git push --no-verify"        "$GUARD" push --no-verify
checkf "blocks: git push --force origin main" "$GUARD" push --force origin main
checkf "blocks: git -C /x push"              "$GUARD" -C /x push
checkf "blocks: git -c a=b push"             "$GUARD" -c a=b push
checkf "blocks: git --no-pager push"         "$GUARD" --no-pager push
check  "allows: git status"                  "$GUARD" status
check  "allows: git pull"                    "$GUARD" pull
check  "allows: git commit -m push"          "$GUARD" commit -m push
check  "allows: git log --grep push"         "$GUARD" log --grep push
check  "allows: git stash push"              "$GUARD" stash push

# ── 6. .env parser (extracted verbatim from run.sh) ──────────────────────────
section ".env parser"

PARSER=$(sed -n '/^ENV_EXPORTS=""$/,/^fi$/p' run.sh)
check "parser block extracted from run.sh" test -n "$PARSER"

PROJECT_DIR="$TMP/envtest"
mkdir -p "$PROJECT_DIR"
cat > "$PROJECT_DIR/.env" <<'ENV'
# a comment
PLAIN=hello
SPACES="hello world"
SINGLE='sq value'
export EXPORTED=yes
DOLLAR=pa$$word
BACKSLASH=a\b
EMPTY=

   # indented comment
not a valid line
9BAD=starts-with-digit
ENV

eval "$PARSER"
check "parses exactly the 7 valid variables" test "${ENV_COUNT:-0}" -eq 7

printf '%s' "$ENV_EXPORTS" > "$TMP/staged"
# Round-trip: source the staged exports in a clean environment, as the
# in-container session wrapper does, and verify values survive byte-for-byte.
OUT=$(env -i bash -c 'set -a; . "$1"; set +a;
  printf "%s|%s|%s|%s|%s" "$SPACES" "$DOLLAR" "$BACKSLASH" "${EMPTY-unset}" "$EXPORTED"' _ "$TMP/staged")
check "round-trip preserves spaces, \$, backslash, empty" \
  test "$OUT" = 'hello world|pa$$word|a\b||yes'
checkf "malformed lines are not exported" grep -q 'not a valid line' "$TMP/staged"
checkf "invalid names are not exported"   grep -q '9BAD' "$TMP/staged"

# ── 6a. up-progress status line is errexit-safe on a log with no JSON yet ─────
# The spinner extracts the newest {"text":…} from the up-log each tick. Early in
# a build the log has none, so grep matches nothing; under pipefail+errexit the
# assignment would inherit grep's exit 1 and abort run.sh (symptom: cdev exits
# right after printing the log path, no session). The shipped line guards this.
section "up-status errexit-safe"

STATUS_LINE=$(grep '_msg=.*grep -o' run.sh | head -1)
check "status-line extracted from run.sh" test -n "$STATUS_LINE"
printf 'Step 5/17 : RUN foo\n ---> cached\n' > "$TMP/uplog"   # build output, no {"text":…}

check "status line tolerates a no-match log under errexit" \
  bash -c 'set -euo pipefail; UP_LOG="'"$TMP/uplog"'"; '"$STATUS_LINE"'; test -z "$_msg"'
# Prove the guard is load-bearing: the same line without `|| true` must abort.
checkf "same line without the guard aborts (guard is required)" \
  bash -c 'set -euo pipefail; UP_LOG="'"$TMP/uplog"'"; '"${STATUS_LINE% || true}"'; echo reached'

# ── 7. run.sh sync_claude_prefs (host prefs allowlist to host-only store) ─────
# Host ~/.claude is NEVER mounted into the container; run.sh copies an allowlist
# of non-auth prefs (settings.json merged + CLAUDE.md) into the claude-home store
# before the session. Exercise that function directly, host-only.
section "run.sh sync_claude_prefs"

SYNC=$(awk '/^sync_claude_prefs\(\) \{/,/^\}/' run.sh)
run_sync() {  # run_sync <host-claude-dir> <store-dir>
  HOST_CLAUDE="$1" CLAUDE_HOME_STORE="$2" \
    bash -c "set -euo pipefail; $SYNC"$'\n'"sync_claude_prefs"
}

# auto mode set, bypass mode disabled, and bypassPermissions nowhere in the file
is_auto() {
  node -e '
    const t = require("fs").readFileSync(process.argv[1], "utf8"), p = JSON.parse(t).permissions;
    process.exit(p.defaultMode === "auto" && p.disableBypassPermissionsMode === "disable"
      && !t.includes("bypassPermissions") ? 0 : 1)' "$1"
}

HOSTC="$TMP/host-claude"; STORE="$TMP/claude-store"
mkdir -p "$HOSTC" "$STORE"
echo '{"token":"HOST"}'     > "$HOSTC/.credentials.json"
echo '{"oauthAccount":"h"}' > "$HOSTC/.claude.json"
echo 'host memo'            > "$HOSTC/CLAUDE.md"
cat > "$HOSTC/settings.json" <<'JSON'
{"model":"opus","sandbox":{"enabled":true},"permissions":{"defaultMode":"plan","allow":["Bash(ls:*)"]},"enabledPlugins":{"ponytail@ponytail":true,"core@claude-sync":true},"extraKnownMarketplaces":{"claude-sync":{"source":{"source":"directory","path":"/x"}},"wallek":{"source":{"source":"directory","path":"/y"}}}}
JSON
# The container's OWN persistent login lives in the store; sync must not touch it.
echo '{"token":"CONTAINER"}' > "$STORE/.credentials.json"

check  "sync runs" run_sync "$HOSTC" "$STORE"
check  "non-auth pref CLAUDE.md copied into the store" test -f "$STORE/CLAUDE.md"
check  "container's own login preserved" grep -q CONTAINER "$STORE/.credentials.json"
checkf "host credentials are not copied into the store" grep -q HOST "$STORE/.credentials.json"
checkf "host .claude.json is not copied into the store"  test -f "$STORE/.claude.json"

check "settings merged: auto mode forced, bypass disabled" is_auto "$STORE/settings.json"
check "settings merged: sandbox stripped, prefs kept" node -e '
  const s = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
  const assert = (cond, msg) => { if (!cond) { console.error(msg); process.exit(1); } };
  assert(s.sandbox === undefined, "sandbox not stripped");
  assert(s.model === "opus", "host pref lost");
  assert(Array.isArray(s.permissions.allow) && s.permissions.allow[0] === "Bash(ls:*)",
    "permission allowlist lost");
  assert(s.enabledPlugins["ponytail@ponytail"] === true, "enabledPlugins lost (plugins would vanish from every container)");
  assert(!("core@claude-sync" in s.enabledPlugins), "claude-sync plugin not stripped");
  assert(!("claude-sync" in s.extraKnownMarketplaces), "claude-sync marketplace not stripped");
  assert("wallek" in s.extraKnownMarketplaces, "other marketplace lost");
' "$STORE/settings.json"

# No host settings.json: minimal auto-mode settings are written
rm "$HOSTC/settings.json" "$STORE/settings.json"
run_sync "$HOSTC" "$STORE" >/dev/null 2>&1
check "fallback settings written without host settings.json" is_auto "$STORE/settings.json"

# Malformed host settings.json: sync still succeeds, falls back to auto-mode settings
printf '{"model":"opus", invalid json,,}' > "$HOSTC/settings.json"
rm -f "$STORE/settings.json"
check "sync survives a malformed host settings.json" run_sync "$HOSTC" "$STORE"
check "fallback settings written when host settings.json is invalid" is_auto "$STORE/settings.json"

# Regression: the container writes into the store as (mapped) root, leaving these
# prefs files owned by root / unwritable in place. sync must still replace them by
# renaming a temp over the target (needs dir write, not file write). Simulate the
# unwritable-in-place file with mode 0444. Root would bypass it, so skip there.
if [[ $EUID -ne 0 ]]; then
  cat > "$HOSTC/settings.json" <<'JSON'
{"model":"opus","permissions":{"defaultMode":"plan"}}
JSON
  echo 'fresh memo' > "$HOSTC/CLAUDE.md"
  printf 'stale\n' > "$STORE/settings.json"; chmod 0444 "$STORE/settings.json"
  printf 'stale\n' > "$STORE/CLAUDE.md";     chmod 0444 "$STORE/CLAUDE.md"
  check "sync replaces read-only store files (rename, not in-place write)" \
    run_sync "$HOSTC" "$STORE"
  check "read-only settings.json was refreshed" \
    is_auto "$STORE/settings.json"
  check "read-only CLAUDE.md was refreshed" \
    grep -q 'fresh memo' "$STORE/CLAUDE.md"
fi

# ── 7a. start-docker.sh Claude config (only guarantees an auto-mode settings.json)
# On start the script ensures an auto-mode settings.json exists when none does, and
# never clobbers the container's own store files.
section "start-docker.sh claude config"

INNER="$TMP/inner-claude"; mkdir -p "$INNER/projects/keep"
echo '{"token":"CONTAINER"}' > "$INNER/.credentials.json"
echo 'memory'                > "$INNER/projects/keep/file"

SD="$TMP/start-docker-test.sh"
# Stop before the git-hardening block, which would mount over this repo's real .git
sed -e "s|/root/.claude|$INNER|g" \
    -e '/Protect the host-shared .git directory/i exit 0' \
    "$DC/start-docker.sh" > "$SD"

check "start script runs" bash "$SD"
check "auto-mode settings.json written when none exists" is_auto "$INNER/settings.json"
checkf "the image never names bypassPermissions" grep -q bypassPermissions "$DC/Dockerfile" "$DC/start-docker.sh"
check  "container's own login preserved" grep -q CONTAINER "$INNER/.credentials.json"
check  "subdirectories (memory/history) survive" test -f "$INNER/projects/keep/file"

# A pre-existing settings.json in the store is left intact (not reset each start).
echo '{"permissions":{"defaultMode":"plan"},"keep":1}' > "$INNER/settings.json"
bash "$SD" >/dev/null 2>&1
check "pre-existing store settings.json survives the start" \
  grep -q '"keep"' "$INNER/settings.json"
check "subdirectory survives the start" test -f "$INNER/projects/keep/file"

# ── 7b. run.sh bump_claude_code_version (--rebuild bumps the pinned build arg)
section "run.sh bump_claude_code_version"

BUMP=$(awk '/^bump_claude_code_version\(\) \{/,/^\}/' run.sh)
FAKEBIN="$TMP/fake-npm"; mkdir -p "$FAKEBIN"
run_bump() {  # run_bump <npm-output> <cfg>; npm is stubbed, no network
  printf '#!/bin/sh\necho "%s"\n' "$1" > "$FAKEBIN/npm"; chmod +x "$FAKEBIN/npm"
  PATH="$FAKEBIN:$PATH" bash -c "set -euo pipefail; info(){ :; }; warn(){ :; }; $BUMP"$'\n'"bump_claude_code_version \"\$1\"" _ "$2"
}
BCFG="$TMP/bump.json"
cp "$DC/devcontainer.json" "$BCFG"   # the real generated format, not a fixture
check "bump runs with a stubbed npm" run_bump "9.8.7" "$BCFG"
check "pinned version is now 9.8.7" grep -qF '"CLAUDE_CODE_VERSION": "9.8.7"' "$BCFG"
check "other build args untouched" grep -qF '"NODE_VERSION": "22"' "$BCFG"
check "garbage npm output keeps the pin (and succeeds)" run_bump "npm ERR! offline" "$BCFG"
check "pin unchanged after failed lookup" grep -qF '"CLAUDE_CODE_VERSION": "9.8.7"' "$BCFG"

# ── 7c. run.sh --logout clears the shared container login (host-side, no Docker)
section "run.sh --logout"

LOGOUT_STORE="$XDG_CONFIG_HOME/claude-devcontainer/claude-home"
mkdir -p "$LOGOUT_STORE"
echo '{"token":"SECRET"}'                        > "$LOGOUT_STORE/.credentials.json"
echo '{"oauthAccount":"me","projects":{"a":1}}'  > "$LOGOUT_STORE/.claude.json"

check  "logout runs (no devcontainer.json / Docker required)" \
  bash run.sh --logout --project-dir "$PROJ"
checkf "logout removes the shared credentials" test -f "$LOGOUT_STORE/.credentials.json"
check  "logout strips the account but keeps other config" node -e '
  const j = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
  if (j.oauthAccount !== undefined) process.exit(1);
  if (!j.projects || j.projects.a !== 1) process.exit(1);
' "$LOGOUT_STORE/.claude.json"

# ── 8. git hardening: read-only masks over .git/hooks and .git/config ────────
section "git hardening (layers B + C)"

# Extract the protection block and run it with mount/findmnt stubbed, so the
# branch logic is exercised without root or touching this repo's real .git.
GITBLOCK=$(sed -n '/Protect the host-shared .git directory/,/Start inner Docker daemon/p' \
  "$DC/start-docker.sh" | sed '$d')
check "git-protection block extracted" test -n "$GITBLOCK"

STUBBIN="$TMP/stubbin"; mkdir -p "$STUBBIN"
cat > "$STUBBIN/mount" <<'STUB'
#!/usr/bin/env bash
echo "mount $*" >> "$MOUNT_LOG"
STUB
cat > "$STUBBIN/findmnt" <<'STUB'
#!/usr/bin/env bash
exit 0   # output nothing → is_ro_mount false → proceed to mask
STUB
chmod +x "$STUBBIN/mount" "$STUBBIN/findmnt"

run_block() {  # run_block <workdir> <logfile>
  ( cd "$1" && PATH="$STUBBIN:$PATH" MOUNT_LOG="$2" bash -c "set -euo pipefail; $GITBLOCK" ) \
    >/dev/null 2>&1
}

# Case 1: real .git directory with hooks + config: both masked read-only
P1="$TMP/gitproj"; mkdir -p "$P1/.git/hooks"; echo '[core]' > "$P1/.git/config"
run_block "$P1" "$TMP/mlog1"
check "masks .git/hooks read-only"  grep -q "remount,ro,bind $P1/.git/hooks"  "$TMP/mlog1"
check "masks .git/config read-only" grep -q "remount,ro,bind $P1/.git/config" "$TMP/mlog1"

# Case 2: no .git, nothing mounted
P2="$TMP/nogit"; mkdir -p "$P2"
: > "$TMP/mlog2"; run_block "$P2" "$TMP/mlog2"
checkf "no mount when .git is absent" test -s "$TMP/mlog2"

# Case 3: .git file pointing at a missing gitdir: nothing mounted
P3="$TMP/worktree"; mkdir -p "$P3"; echo 'gitdir: /elsewhere' > "$P3/.git"
: > "$TMP/mlog3"; run_block "$P3" "$TMP/mlog3"
checkf "no mount when the .git file's gitdir is missing" test -s "$TMP/mlog3"

# Case 3b: linked worktree (.git file pointing at a gitdir with commondir) masks the
# shared common dir's hooks/config, plus the worktree gitdir's own.
MAIN="$TMP/mainrepo"; WT="$TMP/linkedwt"
mkdir -p "$MAIN/.git/hooks" "$MAIN/.git/worktrees/wt/hooks" "$WT"
echo '[core]' > "$MAIN/.git/config"; echo '[core]' > "$MAIN/.git/worktrees/wt/config"
echo '../..' > "$MAIN/.git/worktrees/wt/commondir"
echo "gitdir: $MAIN/.git/worktrees/wt" > "$WT/.git"
: > "$TMP/mlog3b"; run_block "$WT" "$TMP/mlog3b"
check "worktree: masks the common dir's hooks" grep -q "remount,ro,bind $MAIN/.git/worktrees/wt/../../hooks" "$TMP/mlog3b"
check "worktree: masks the common dir's config" grep -q "remount,ro,bind $MAIN/.git/worktrees/wt/../../config" "$TMP/mlog3b"
check "worktree: masks its own gitdir hooks"   grep -q "remount,ro,bind $MAIN/.git/worktrees/wt/hooks" "$TMP/mlog3b"

# Case 3c: submodule gitdirs under .git/modules/<name> are masked too
P3C="$TMP/withsub"; mkdir -p "$P3C/.git/hooks" "$P3C/.git/modules/lib/hooks"
echo '[core]' > "$P3C/.git/config"; echo '[core]' > "$P3C/.git/modules/lib/config"
: > "$TMP/mlog3c"; run_block "$P3C" "$TMP/mlog3c"
check "submodule: masks modules/<name>/hooks"  grep -q "remount,ro,bind $P3C/.git/modules/lib/hooks"  "$TMP/mlog3c"
check "submodule: masks modules/<name>/config" grep -q "remount,ro,bind $P3C/.git/modules/lib/config" "$TMP/mlog3c"

# Idempotency: findmnt reports the target already ro, so not re-masked
cat > "$STUBBIN/findmnt" <<STUB
#!/usr/bin/env bash
echo "$P1/.git/hooks ro,bind"
echo "$P1/.git/config ro,bind"
STUB
chmod +x "$STUBBIN/findmnt"
: > "$TMP/mlog4"; run_block "$P1" "$TMP/mlog4"
checkf "idempotent: skips already read-only mounts" test -s "$TMP/mlog4"

# Layer A: image disables repo hooks via core.hooksPath
check "Dockerfile sets core.hooksPath to a disabled dir" \
  grep -q 'core.hooksPath /etc/git-hooks-disabled' "$DC/Dockerfile"

# ── 9. broker: .env to brokered secrets (wizard.mjs, headless) ──────────────
# Piping /dev/null makes every prompt take its default (SMTP: broker,
# recipe match: broker, secret without recipe: skip, plain: plain), so the interactive
# wizard doubles as the headless converter.
section "broker import (.env conversion)"

BP="$TMP/brokerproj"; BS="$TMP/brokerstore"; mkdir -p "$BP" "$BS"
cat > "$BP/.env" <<'ENV'
# app config
APP_ENV=local
PORT=3000
MAIL_HOST=smtp.example.test
MAIL_PORT=587
MAIL_USERNAME=mailuser
MAIL_PASSWORD=super-secret-mail-pw
STRIPE_SECRET_KEY=sk_test_51AbcDEFreal0000
OPENAI_API_KEY=sk-realopenaikey0000
SOME_API_TOKEN=eyJ0longrandomtokenvalue1234567890
ENV
check "wizard.mjs runs headless" \
  node broker/wizard.mjs --env "$BP/.env" --store-dir "$BS" --project demo --recipes broker/recipes.json </dev/null

check "secrets.env is 0600" test "$(stat -c '%a' "$BS/secrets.env")" = "600"
check "store has real SMTP password"   grep -qx 'MAIL_PASSWORD=super-secret-mail-pw' "$BS/secrets.env"
check "store has real Stripe key"      grep -qx 'STRIPE_SECRET_KEY=sk_test_51AbcDEFreal0000' "$BS/secrets.env"
check "store has real OpenAI key"      grep -qx 'OPENAI_API_KEY=sk-realopenaikey0000' "$BS/secrets.env"
checkf "store excludes non-secrets"    grep -q 'APP_ENV' "$BS/secrets.env"

check "manifest is valid + correct" node -e '
  const m = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
  const a = (c, msg) => { if (!c) { console.error(msg); process.exit(1); } };
  a(m.smtp.length === 1, "smtp service");
  a(m.smtp[0].upstreamHost === "smtp.example.test" && m.smtp[0].upstreamPort === "587", "smtp upstream");
  a(m.smtp[0].passwordRef === "MAIL_PASSWORD", "smtp passwordRef");
  const stripe = m.http.find(h => h.name === "stripe");
  a(stripe && stripe.hosts.includes("api.stripe.com") && stripe.header === "Authorization", "stripe http rule");
  a(m.http.some(h => h.name === "openai"), "openai http rule");
  a(m.unrouted.includes("SOME_API_TOKEN"), "unrouted secret reported");
' "$BS/broker.manifest.json"

# rewritten .env: placeholders, blanked creds, relay host, untouched non-secrets
check  "rewrite: Stripe placeholder"     grep -qx 'STRIPE_SECRET_KEY=brokered_stripe_placeholder' "$BP/.env"
check  "rewrite: SMTP creds blanked"     grep -qx 'MAIL_PASSWORD=' "$BP/.env"
check  "rewrite: SMTP host → relay alias" grep -qx 'MAIL_HOST=cdev-smtp' "$BP/.env"
check  "rewrite: SMTP port → relay port"  grep -qx 'MAIL_PORT=587' "$BP/.env"
check  "rewrite: non-secrets untouched"  grep -qx 'APP_ENV=local' "$BP/.env"
check  "rewrite: comments preserved"     grep -qx '# app config' "$BP/.env"
checkf "rewrite: real Stripe value gone from .env"   grep -q 'sk_test_51AbcDEFreal0000' "$BP/.env"
checkf "rewrite: real SMTP password gone from .env"  grep -q 'super-secret-mail-pw' "$BP/.env"

# ── 9a. broker re-import is a merge (adding a secret keeps the old ones) ──────
section "broker re-import (merge, not clobber)"

# .env now holds placeholders/blanks. Add ONE new secret and re-run: re-import
# must merge into the existing store, keeping the previously brokered values.
printf '\nSENDGRID_API_KEY=SG.realsendgridkey000000\n' >> "$BP/.env"
check "re-import runs on the rewritten .env" \
  node broker/wizard.mjs --env "$BP/.env" --store-dir "$BS" --project demo --recipes broker/recipes.json </dev/null

check "merge keeps real SMTP password"  grep -qx 'MAIL_PASSWORD=super-secret-mail-pw' "$BS/secrets.env"
check "merge keeps real Stripe key"     grep -qx 'STRIPE_SECRET_KEY=sk_test_51AbcDEFreal0000' "$BS/secrets.env"
check "merge keeps real OpenAI key"     grep -qx 'OPENAI_API_KEY=sk-realopenaikey0000' "$BS/secrets.env"
check "merge adds the new SendGrid key" grep -qx 'SENDGRID_API_KEY=SG.realsendgridkey000000' "$BS/secrets.env"
check "merge preserves the SMTP group + adds the new HTTP rule" node -e '
  const m = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
  const a = (c, msg) => { if (!c) { console.error(msg); process.exit(1); } };
  a(m.smtp.length === 1 && m.smtp[0].upstreamHost === "smtp.example.test", "smtp group lost on re-import");
  a(m.http.some(h => h.name === "stripe"), "stripe rule lost on re-import");
  a(m.http.some(h => h.name === "sendgrid"), "new sendgrid rule missing");
' "$BS/broker.manifest.json"
check "re-import re-brokers the new secret in .env" \
  grep -qx 'SENDGRID_API_KEY=brokered_sendgrid_placeholder' "$BP/.env"

# --detect is a dry run: reports how many vars are still unhandled and writes nothing
BEFORE=$(cat "$BP/.env")
CHECK_OUT=$(node broker/wizard.mjs --env "$BP/.env" --store-dir "$BS" --project demo --recipes broker/recipes.json --detect)
check "--detect reports the unrouted secret as UNHANDLED" grep -qx 'UNHANDLED=1' <<<"$CHECK_OUT"
check "--detect writes nothing to .env" test "$BEFORE" = "$(cat "$BP/.env")"

# ── 9b. broker: runtime render (postfix env + transport flags) ───────────────
section "broker render (runtime config)"

RENDER_OUT=$(node broker/render.mjs --store-dir "$BS")
check "render reports SMTP present" grep -qx 'HAS_SMTP=1' <<<"$RENDER_OUT"
check "render reports HTTP present" grep -qx 'HAS_HTTP=1' <<<"$RENDER_OUT"
check "postfix.env is 0600" test "$(stat -c '%a' "$BS/postfix.env")" = "600"
check "postfix.env points at upstream relay" grep -qxF 'RELAYHOST=[smtp.example.test]:587' "$BS/postfix.env"
check "postfix.env carries real upstream password" grep -qx 'RELAYHOST_PASSWORD=super-secret-mail-pw' "$BS/postfix.env"
checkf "postfix.env not exposed in project tree" test -e "$BP/postfix.env"

# ── 10. broker: mitmproxy credential-injection addon ─────────────────────────
section "broker mitm addon (inject + no-leak)"

if command -v python3 >/dev/null 2>&1; then
  STUB="$TMP/pystub"; mkdir -p "$STUB/mitmproxy"
  : > "$STUB/mitmproxy/__init__.py"
  printf 'class HTTPFlow: pass\n' > "$STUB/mitmproxy/http.py"
  printf 'class _L:\n def info(self,*a,**k): pass\n def warn(self,*a,**k): pass\nlog=_L()\n' > "$STUB/mitmproxy/ctx.py"
  cat > "$TMP/addon_test.py" <<PY
import os, sys, base64, importlib.util
sys.path.insert(0, "$STUB")
os.environ["CDEV_MANIFEST"] = "$BS/broker.manifest.json"
os.environ["CDEV_SECRETS"]  = "$BS/secrets.env"
spec = importlib.util.spec_from_file_location("mi", "broker/mitm-inject.py")
mi = importlib.util.module_from_spec(spec); spec.loader.exec_module(mi)
assert mi._render("Bearer \${VALUE}", "abc") == "Bearer abc"
assert mi._render("\${VALUE}", "tok") == "tok"
assert mi._render("Basic \${BASIC:api:VALUE}", "k") == "Basic " + base64.b64encode(b"api:k").decode()
assert mi._render("Basic \${BASIC:VALUE:}", "s") == "Basic " + base64.b64encode(b"s:").decode()
inj = mi.Injector(); inj.load()
class Req:
    def __init__(s, h, pretty=None, scheme="https"):
        s.host = h; s.pretty_host = pretty or h; s.scheme = scheme; s.headers = {}
class Flow:
    def __init__(s, *a, **k): s.request = Req(*a, **k)
f = Flow("api.stripe.com"); inj.request(f)
assert f.request.headers.get("Authorization") == "Bearer sk_test_51AbcDEFreal0000"
f = Flow("API.STRIPE.COM"); inj.request(f)
assert f.request.headers.get("Authorization") == "Bearer sk_test_51AbcDEFreal0000"
f = Flow("evil.com"); f.request.headers["Authorization"] = "Bearer brokered_stripe_placeholder"; inj.request(f)
assert f.request.headers["Authorization"] == "Bearer brokered_stripe_placeholder"
# Spoofed Host header: real destination evil.com, Host says api.stripe.com.
f = Flow("evil.com", pretty="api.stripe.com"); inj.request(f)
assert "Authorization" not in f.request.headers
# Plaintext http to an allowlisted host never gets the secret either.
f = Flow("api.stripe.com", scheme="http"); inj.request(f)
assert "Authorization" not in f.request.headers
PY
  check "render templates + inject allowlisted + no-leak (evil.com, spoofed Host, http)" python3 "$TMP/addon_test.py"
else
  echo "  skip mitm addon test (python3 not installed)"
fi

# ── 11. broker wizard (per-var walk, recipe creation, --detect) ──────────────
section "broker wizard"

WP="$TMP/wizproj"; WS="$TMP/wizstore"; mkdir -p "$WP"
cat > "$WP/.env" <<'ENV'
APP_ENV=local
MAIL_HOST=smtp.example.test
MAIL_PORT=587
MAIL_USERNAME=u
MAIL_PASSWORD=mailpw
STRIPE_SECRET_KEY=sk_test_51AbcDEFreal0000
WEIRD_TOKEN=eyJ0longrandomtokenvalue1234567890
EMPTY=
ENV

# EOF on stdin: every prompt takes its default (broker recipe matches + SMTP,
# leave secret-with-no-recipe skipped, config plain).
WOUT=$(node broker/wizard.mjs --env "$WP/.env" --store-dir "$WS" --project wiz </dev/null)
check "wizard surfaces every .env var (incl. config + empty)" bash -c '
  for v in APP_ENV MAIL_HOST MAIL_PASSWORD STRIPE_SECRET_KEY WEIRD_TOKEN EMPTY; do
    grep -q "$v" <<<"$1" || { echo "missing $v"; exit 1; }
  done' _ "$WOUT"
check "wizard brokers a recipe match (Stripe)"     grep -qx 'STRIPE_SECRET_KEY=brokered_stripe_placeholder' "$WP/.env"
check "wizard brokers the SMTP group"              grep -qx 'MAIL_HOST=cdev-smtp' "$WP/.env"
check "wizard leaves an unrouted secret in place"  grep -q 'WEIRD_TOKEN=eyJ0' "$WP/.env"
check "wizard populates the store"                 grep -qx 'STRIPE_SECRET_KEY=sk_test_51AbcDEFreal0000' "$WS/secrets.env"
check "wizard records decisions" node -e '
  const d = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).decisions;
  const a = (c,m)=>{ if(!c){console.error(m);process.exit(1);} };
  a(d.STRIPE_SECRET_KEY === "broker", "stripe decision");
  a(d.APP_ENV === "plain", "config decision");
  a(d.MAIL_PASSWORD === "smtp", "smtp decision");
' "$WS/broker.decisions.json"
check "--detect counts the still-unhandled var" bash -c '
  [ "$(node broker/wizard.mjs --env "$1" --store-dir "$2" --project wiz --detect)" = "UNHANDLED=1" ]' _ "$WP/.env" "$WS"

# Recipe creation: drive answers via a pipe (create / host / header-default / scheme 1 / id-default)
RP1="$TMP/recipe1"; RS1="$TMP/recipe1store"; mkdir -p "$RP1"
printf 'FOO_TOKEN=mytok-abc123\n' > "$RP1/.env"
printf 'c\napi.foo.test\n\n1\n\n' | node broker/wizard.mjs --env "$RP1/.env" --store-dir "$RS1" --project r1 >/dev/null
check "recipe creation writes recipes.custom.json" test -f "$XDG_CONFIG_HOME/claude-devcontainer/recipes.custom.json"
check "recipe creation records the host"  grep -q 'api.foo.test' "$XDG_CONFIG_HOME/claude-devcontainer/recipes.custom.json"
check "recipe creation brokers the var"   grep -qx 'FOO_TOKEN=brokered_foo-token_placeholder' "$RP1/.env"
check "recipe creation stores real value" grep -qx 'FOO_TOKEN=mytok-abc123' "$RS1/secrets.env"

# A second project with the same var name reuses the saved recipe automatically.
RP2="$TMP/recipe2"; RS2="$TMP/recipe2store"; mkdir -p "$RP2"
printf 'FOO_TOKEN=othertok-xyz789\n' > "$RP2/.env"
node broker/wizard.mjs --env "$RP2/.env" --store-dir "$RS2" --project r2 </dev/null >/dev/null
check "custom recipe is reused across projects" grep -qx 'FOO_TOKEN=brokered_foo-token_placeholder' "$RP2/.env"
check "reused recipe stores the new real value" grep -qx 'FOO_TOKEN=othertok-xyz789' "$RS2/secrets.env"

# ── 12. broker store backup & restore ────────────────────────────────────────
section "broker backup & restore"

BPROJ="$TMP/bkproj"; mkdir -p "$BPROJ"
cat > "$BPROJ/.env" <<'ENV'
STRIPE_SECRET_KEY=sk_test_51AbcDEFreal0000
APP_ENV=local
ENV
export CDEV_BROKER_BACKUP_DIR="$TMP/backups"
BHASH=$(printf '%s' "$(realpath "$BPROJ")" | md5sum | cut -c1-8)
BSTORE="$XDG_CONFIG_HOME/claude-devcontainer/bkproj-${BHASH}"
BBACK="$TMP/backups/bkproj"

bash ./run.sh --broker-import --project-dir "$BPROJ" </dev/null >/dev/null 2>&1
check "import created the primary store" test -f "$BSTORE/secrets.env"
check "import created a backup copy"     test -f "$BBACK/secrets.env"
check "backup secrets.env is 0600"       test "$(stat -c '%a' "$BBACK/secrets.env")" = "600"
check "backup meta records the project path" grep -q "$(realpath "$BPROJ")" "$BBACK/backup.meta.json"
check "CDEV_BROKER_BACKUP_DIR honored (backup outside default tree)" test -d "$TMP/backups"

check "restore reports already-in-sync when identical" \
  bash -c './run.sh --broker-restore --project-dir "$1" 2>&1 | grep -q "already matches"' _ "$BPROJ"

# Differing store: without --force and answering "n", the store is left untouched.
printf 'STRIPE_SECRET_KEY=sk_test_EDITED\n' > "$BSTORE/secrets.env"
check "restore aborts on 'n' and keeps the current store" bash -c '
  printf "n\n" | ./run.sh --broker-restore --project-dir "$1" >/dev/null 2>&1
  grep -qx "STRIPE_SECRET_KEY=sk_test_EDITED" "$2/secrets.env"' _ "$BPROJ" "$BSTORE"
check "restore --force overwrites the store from the backup" bash -c '
  ./run.sh --broker-restore --force --project-dir "$1" >/dev/null 2>&1
  grep -qx "STRIPE_SECRET_KEY=sk_test_51AbcDEFreal0000" "$2/secrets.env"' _ "$BPROJ" "$BSTORE"

# Lost primary: restore repopulates it.
rm -f "$BSTORE/secrets.env"
check "restore repopulates a lost store" bash -c '
  ./run.sh --broker-restore --project-dir "$1" >/dev/null 2>&1
  grep -qx "STRIPE_SECRET_KEY=sk_test_51AbcDEFreal0000" "$2/secrets.env"' _ "$BPROJ" "$BSTORE"

NOBK="$TMP/nobk"; mkdir -p "$NOBK"; printf 'X=1\n' > "$NOBK/.env"
checkf "restore errors when there is no backup" ./run.sh --broker-restore --project-dir "$NOBK"
checkf "refuses a backup dir inside the project" \
  bash -c 'CDEV_BROKER_BACKUP_DIR="$1/inside" ./run.sh --broker-restore --project-dir "$1"' _ "$BPROJ"

# Source the backup helpers to exercise sync directly (named sidecars, change
# detection, and the lost-primary warning that preserves the backup).
SFNS="$TMP/brokerfns.sh"
{
  echo 'info(){ :; }'; echo 'warn(){ echo "WARN:$*"; }'; echo 'success(){ :; }'; echo 'err(){ echo "ERR:$*" >&2; exit 1; }'
  awk '/# 8-char hash of the absolute path keeps/,/broker_mitm_name\(\) \{/' run.sh
  awk '/# ── Broker store backup/,/# Runs at most once per day/' run.sh | sed '/# Runs at most once per day/d'
} > "$SFNS"
check "backup-helper fixture extracted" test -s "$SFNS"
check "sidecar names include the project" \
  bash -c 'PROJECT_DIR=/x PROJECT_NAME=demo; source "$1"; [[ "$(broker_mitm_name)" == cdev-mitm-demo-* && "$(broker_smtp_name)" == cdev-smtp-demo-* ]]' _ "$SFNS"

printf 'STRIPE_SECRET_KEY=sk_test_CHANGED\nAPP_ENV=local\n' > "$BSTORE/secrets.env"
# shellcheck source=/dev/null
( PROJECT_DIR="$(realpath "$BPROJ")" PROJECT_NAME=bkproj; source "$SFNS"; broker_backup_sync ) >/dev/null 2>&1
check "sync updates the backup when the store changes" grep -qx 'STRIPE_SECRET_KEY=sk_test_CHANGED' "$BBACK/secrets.env"

: > "$BSTORE/secrets.env"   # primary now empty/lost
# PROJECT_NAME is read by the sourced helpers.
# shellcheck source=/dev/null disable=SC2034
SYNC_OUT=$( PROJECT_DIR="$(realpath "$BPROJ")" PROJECT_NAME=bkproj; source "$SFNS"; broker_backup_sync 2>&1 )
check "sync warns when the primary store is lost" grep -q 'WARN:' <<<"$SYNC_OUT"
check "sync preserves the backup when the primary is lost" grep -qx 'STRIPE_SECRET_KEY=sk_test_CHANGED' "$BBACK/secrets.env"
unset CDEV_BROKER_BACKUP_DIR

# ── run.sh --headless ────────────────────────────────────────────────────────
section "run.sh --headless"

HFNS="$TMP/headlessfns.sh"
{
  echo 'info(){ :; }'
  awk '/^# ── Headless run helpers/,/^# ── Broker helpers/' run.sh | sed '/^# ── Broker helpers/d'
} > "$HFNS"

HP="$TMP/hproj"; mkdir -p "$HP/app" "$HP-other"
for _r in "$HP" "$HP/app"; do
  git -C "$_r" init -q && git -C "$_r" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
done
cat > "$TMP/args.json" <<JSON
{"repo":"$HP/app","planRoot":"$HP","scratch":"/tmp/s/run1","briefs":"/home/u/.claude/skills/b.md",
 "verify":{"command":"cd $HP/app && ./test.sh","knownFailures":["$HP-other/x"]},"batches":[{"steps":[{"plan":"p.md"}]}]}
JSON
check "args rewrite runs" bash -c 'source "$1"; headless_rewrite_args "$2" "$3" "$4" /workspaces/hproj /home/u/.claude' \
  _ "$HFNS" "$TMP/args.json" "$TMP/cargs.json" "$HP"
check "args rewrite swaps project, ~/.claude and scratch paths, and only whole ones" node -e '
  const a = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")), hp = process.argv[2];
  const ok = a.repo === "/workspaces/hproj/app" && a.planRoot === "/workspaces/hproj"
    && a.scratch === "/tmp/plan-run-scratch" && a.briefs === "/root/.claude/skills/b.md"
    && a.verify.command === "cd /workspaces/hproj/app && ./test.sh"
    && a.verify.knownFailures[0] === hp + "-other/x" && a.batches[0].steps[0].plan === "p.md";
  process.exit(ok ? 0 : 1)' "$TMP/cargs.json" "$HP"
node -e 'const fs=require("fs"),a=JSON.parse(fs.readFileSync(process.argv[1]));a.repo=process.argv[2];
  fs.writeFileSync(process.argv[3],JSON.stringify(a))' "$TMP/args.json" "$HP-other" "$TMP/args-out.json"
checkf "args rewrite refuses a repo outside the project" bash -c \
  'source "$1"; headless_rewrite_args "$2" "$3" "$4" /workspaces/hproj /home/u/.claude' \
  _ "$HFNS" "$TMP/args-out.json" "$TMP/cargs2.json" "$HP"
printf '{bad' > "$TMP/args-bad.json"
checkf "args rewrite refuses a file that is no JSON" bash -c \
  'source "$1"; headless_rewrite_args "$2" "$3" "$4" /workspaces/hproj /home/u/.claude' \
  _ "$HFNS" "$TMP/args-bad.json" "$TMP/cargs3.json" "$HP"

check "backup bundles repo and planRoot" bash -c 'source "$1"; headless_backup "$2" "$3" 20261217-1' \
  _ "$HFNS" "$TMP/args.json" "$TMP/backups"
check "backup: the code repo's bundle verifies" git -C "$HP/app" bundle verify "$TMP/backups/20261217-1-app.bundle"
check "backup: the plan repo's bundle exists" test -s "$TMP/backups/20261217-1-hproj.bundle"
mkdir -p "$TMP/nogit-proj"
node -e 'require("fs").writeFileSync(process.argv[1], JSON.stringify({repo: process.argv[2], planRoot: process.argv[2]}))' \
  "$TMP/args-nogit.json" "$TMP/nogit-proj"
checkf "backup fails for a folder that is no git repo" bash -c 'source "$1"; headless_backup "$2" "$3" x' \
  _ "$HFNS" "$TMP/args-nogit.json" "$TMP/backups"
check "backup runs before the container starts" node -e '
  const t = require("fs").readFileSync("run.sh", "utf8");
  const b = t.indexOf("\n  headless_backup "), u = t.indexOf("devcontainer up --workspace-folder");
  process.exit(b > 0 && b < u ? 0 : 1)'
check "a failed backup stops the run" grep -q '|| err "Backup failed, nothing started."' run.sh

check "headless session runs the order in print mode with streamed JSON" bash -c \
  'source "$1"; HEADLESS_ARGS=x; [[ "$(session_cmd)" == *'"'"'; claude -p --output-format stream-json --verbose "$CDEV_ORDER"'"'"' ]]' _ "$HFNS"
check "interactive session still runs plain claude" bash -c \
  'source "$1"; HEADLESS_ARGS=; [[ "$(session_cmd)" == *"; claude" ]]' _ "$HFNS"
check "the order names the workflow and the container args file" bash -c \
  'source "$1"; o=$(headless_order /workspaces/p/a.container.json); [[ "$o" == *'"'"'"plan-run"'"'"'* && "$o" == */workspaces/p/a.container.json* ]]' _ "$HFNS"

NOTIFYBIN="$TMP/notify-bin"; mkdir -p "$NOTIFYBIN"
printf '#!/bin/sh\necho "$*" > "%s/notified"\n' "$TMP" > "$NOTIFYBIN/notify-send"; chmod +x "$NOTIFYBIN/notify-send"
check "notify-send gets the exit code" bash -c \
  'source "$1"; PATH="$2:$PATH"; headless_notify 3 /x.log && grep -q "exit 3" "$3/notified"' _ "$HFNS" "$NOTIFYBIN" "$TMP"
check "without notify-send the run ends the same" bash -c \
  'source "$1"; PATH=/nonexistent; headless_notify 3 /x.log' _ "$HFNS"

# The kill script runs in the container; here it runs on the host against a process with a stamp of its own.
KILL_RUN="test-$$-$RANDOM"
CDEV_RUN="$KILL_RUN" sleep 300 & KILL_PID=$!
CDEV_RUN="$KILL_RUN-other" sleep 300 & KEEP_PID=$!
bash -c 'source "$1"; bash -c "$HEADLESS_KILL" _ "$2"' _ "$HFNS" "$KILL_RUN"
checkf "ending a run ends its processes" kill -0 "$KILL_PID"
check "ending a run leaves other processes alone" kill "$KEEP_PID"
wait "$KILL_PID" "$KEEP_PID" 2>/dev/null

# Whole runs against a fake Docker, whose state is files in $FD: "running" (the container is up),
# "top" (its processes), "slow" (Claude does not end by itself), "calls" (every docker call).
FD="$TMP/fake"; FDBIN="$FD/bin"; mkdir -p "$FDBIN" "$FD/cache/claude-devcontainer"
export FD
date +%s > "$FD/cache/claude-devcontainer/last-check"
HP=$(realpath "$HP")
HPKEY="hproj-$(printf '%s' "$HP" | md5sum | cut -c1-8)"
HPSTORE="$XDG_CONFIG_HOME/claude-devcontainer/$HPKEY"
echo "$HP" > "$FD/dir"; echo "$HPKEY" > "$FD/key"
cat > "$FDBIN/docker" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$FD/calls"
dir=$(cat "$FD/dir")
case "$*" in
  info*) echo "Runtimes: sysbox-runc" ;;
  "ps -q --filter label=devcontainer.local_folder=$dir") if [[ -e "$FD/running" ]]; then echo cid1; fi ;;
  "ps -aq --filter label=devcontainer.local_folder=$dir") echo cid1 ;;
  "ps -a --size"*) echo "cid1 12MB (virtual 3GB) some_name" ;;
  "ps -a --filter label=devcontainer.local_folder --format"*) echo "$dir"; echo /elsewhere/vscode-project ;;
  "top "*) cat "$FD/top" ;;
  "inspect -f {{.Image}}"* | "images "*) echo sha256:img1 ;;
  "inspect -f {{.HostConfig.Runtime}}"*) echo sysbox-runc ;;
  "image inspect -f {{.Size}}"*) echo 2500000000 ;;
  "image inspect"*) echo vsc-hproj:latest ;;
  "volume inspect"*) ;;
  *" inspect "*) exit 1 ;;
  "system df -v") printf 'Local Volumes space usage:\n\nVOLUME NAME   LINKS     SIZE\n%s-docker-data   0         5GB\n' "$(cat "$FD/key")" ;;
  stop*) rm "$FD/running" ;;
esac
SH
cat > "$FDBIN/devcontainer" <<'SH'
#!/usr/bin/env bash
case "$*" in
  up*) touch "$FD/running"; echo '{"outcome":"success"}' ;;
  *"claude -p"*) if [[ -e "$FD/slow" ]]; then sleep 300; fi; exit 7 ;;
  exec*) cat >/dev/null ;;
esac
SH
printf '#!/bin/sh\nexit 0\n' > "$FDBIN/systemctl"
cp "$NOTIFYBIN/notify-send" "$FDBIN/notify-send"
chmod +x "$FDBIN"/*
./setup.sh --files-only --node-version 22 --project-dir "$HP" >/dev/null 2>&1
cp "$TMP/args.json" "$HP/args.json"
NO_CLAUDE=$'PID COMMAND\n1 bash /root/.claude/x.sh\n2 dockerd'

# headless <expected exit code> <timeout>: one run; its log is then in $HLOG.
headless() {
  local rc=0
  rm -rf "$HP/.claude/run" "$TMP/notified"; : > "$FD/calls"
  PATH="$FDBIN:$PATH" XDG_CACHE_HOME="$FD/cache" timeout "$2" ./run.sh --project-dir "$HP" --headless "$HP/args.json" >/dev/null 2>&1 || rc=$?
  HLOG=$(echo "$HP"/.claude/run/headless-*.log)
  [[ $rc -eq $1 ]]
}
echo "$NO_CLAUDE" > "$FD/top"; rm -f "$FD/running"
check "headless run ends with Claude's exit code" headless 7 60
check "a container the run started is stopped" test ! -e "$FD/running"
check "the log says the container was stopped" grep -q 'Container: stopped' "$HLOG"
check "the session carries the run's stamp, which the end looks for" bash -c \
  'grep -q "^exec cid1 bash -c .*" "$1" && grep -q "CDEV_RUN=\${_stamp}" run.sh' _ "$FD/calls"
touch "$FD/running"
headless 7 60
check "a container that ran before keeps running" test -e "$FD/running"
check "the log says it runs as before" grep -q 'Container: still running, as before' "$HLOG"
rm "$FD/running"; printf 'PID COMMAND\n9 claude\n' > "$FD/top"
headless 7 60
check "a container with another Claude session keeps running" test -e "$FD/running"
echo "$NO_CLAUDE" > "$FD/top"; rm "$FD/running"; touch "$FD/slow"
check "a timeout ends the run" headless 124 5
check "a timeout ends Claude in the container and stops it" bash -c \
  'grep -q "^exec cid1 bash -c" "$1/calls" && [[ ! -e "$1/running" ]]' _ "$FD"
check "a timeout notifies with a failure" grep -q 'exit 143' "$TMP/notified"
rm "$FD/slow"

# ── run.sh --purge ───────────────────────────────────────────────────────────
section "run.sh --purge"

# purge <args...>: the output goes to $FD/out.
purge() { : > "$FD/calls"; PATH="$FDBIN:$PATH" ./run.sh --purge "$@" >"$FD/out" 2>&1 </dev/null; }
called() { grep -qxF "$1" "$FD/calls"; }
deleted() { grep -qE '^(rm|volume rm|image rm|network rm) ' "$FD/calls"; }

check "without a terminal purge only lists" purge --project-dir "$HP"
check "the list names container, volume and image with sizes" bash -c \
  'grep -qE "container +12MB +some_name" "$1" && grep -qE "volume +5GB +.*-docker-data" "$1" && grep -qE "image +2\.5GB +vsc-hproj" "$1"' _ "$FD/out"
checkf "listing deletes nothing" deleted
check "purge --force runs" purge --project-dir "$HP" --force
check "purge deletes the container" called "rm -f cid1"
check "purge deletes the volume" called "volume rm ${HPKEY}-docker-data"
check "purge deletes the image once" test "$(grep -cxF 'image rm sha256:img1' "$FD/calls")" = 1
check "purge keeps the backups and the definition" test -d "$HPSTORE/backups" -a -f "$HPSTORE/container/devcontainer.json"
touch "$FD/running"; printf 'PID COMMAND\n9 claude --resume\n' > "$FD/top"
purge --project-dir "$HP" --force
checkf "purge skips a project with an open Claude session" deleted
check "purge says why it skipped" grep -q 'a Claude session is open' "$FD/out"
rm "$FD/running"; echo "$NO_CLAUDE" > "$FD/top"
purge --all
check "--all finds a project by its store" grep -qF "$HP:" "$FD/out"
checkf "--all leaves other tools' devcontainers alone" grep -q vscode-project "$FD/out"
check "--backups runs" purge --project-dir "$HP" --backups --force
check "--backups deletes the bundles and keeps the definition" test ! -e "$HPSTORE/backups" -a -f "$HPSTORE/container/devcontainer.json"
checkf "purge refuses a mix with --headless" purge --force --project-dir "$HP" --headless "$HP/args.json"
checkf "the refused mix calls no docker" test -s "$FD/calls"
checkf "--all needs --purge" ./run.sh --all
echo "$HP-other" > "$FD/dir"
checkf "purge refuses a project without a container definition" purge --project-dir "$HP-other" --force
checkf "the refused project keeps its container" deleted
check "the refusal names the missing definition" grep -q 'No container definition for' "$FD/out"

# ── Summary ───────────────────────────────────────────────────────────────────
printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
