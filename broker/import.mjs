#!/usr/bin/env node
// import.mjs — headless conversion of a project's .env into locally-brokered
// secrets. The interactive front-end is wizard.mjs; this is the non-interactive
// core (used by tests and as a scriptable entry point).
//
// Reads ./.env, classifies each variable, and:
//   - moves real secret VALUES to a host-only store (outside any container mount),
//   - writes a broker manifest describing how each secret is used (SMTP relay or
//     HTTP header injection + allowed destination hosts),
//   - rewrites ./.env in place so the container only ever sees placeholders and
//     the broker's address — never a real secret.
//
// The real values live only in the store; the rewritten .env is safe to be
// bind-mounted into the (untrusted) container. There is no .env.bak in the
// project tree on purpose — a backup there would be readable by the agent.
//
// Re-runnable: it merges into the existing store/manifest instead of rebuilding,
// so adding, rotating, or removing a secret later is a safe incremental op. A
// value that is already a placeholder (HTTP) or blank (SMTP cred) is recognised
// as already-brokered and never overwrites the real value in the store.
//
// Usage:
//   import.mjs --env <path> --store-dir <dir> [--recipes <path>] [--project <name>]
//             [--smtp-alias cdev-smtp] [--smtp-port 587] [--check]
//   --check : dry-run; report secrets in .env not yet brokered, write nothing,
//             print a final `PENDING=<n>` line. Used by tests and scriptable
//             callers (run.sh does not invoke this; it nudges via wizard.mjs
//             --detect).

import { resolve } from "node:path";
import { readFileSync } from "node:fs";
import {
  log, opt, hasFlag, parseEnv, varsFromLines, looksSecret, makeIsBrokered, matchHttpRecipe,
  loadRecipes, readStoreFile, readJson, seedRealVars, newState,
  brokerHttp, brokerSmtp, detectSmtp, writeStoreAndManifest, rewriteEnv,
} from "./lib.mjs";

// ── args ──────────────────────────────────────────────────────────────────────
const args = process.argv.slice(2);

const ENV_PATH = resolve(opt(args, "--env", ".env"));
const STORE_DIR = resolve(opt(args, "--store-dir", "."));
const RECIPES_PATH = resolve(opt(args, "--recipes", new URL("./recipes.json", import.meta.url).pathname));
const CUSTOM_RECIPES = resolve(
  process.env.XDG_CONFIG_HOME || `${process.env.HOME}/.config`,
  "claude-devcontainer", "recipes.custom.json");
const PROJECT = opt(args, "--project", "project");
const SMTP_ALIAS = opt(args, "--smtp-alias", "cdev-smtp");
const SMTP_PORT = opt(args, "--smtp-port", "587"); // boky/postfix submission port

const isBrokered = makeIsBrokered(SMTP_ALIAS);

// ── load .env + previously brokered state (merge, never clobber) ───────────────
let envText;
try { envText = readFileSync(ENV_PATH, "utf8"); }
catch { log.die(`Cannot read ${ENV_PATH}. Run from a project with a .env, or pass --env.`); }

const recipes = loadRecipes(RECIPES_PATH, CUSTOM_RECIPES);
const lines = parseEnv(envText);
const vars = varsFromLines(lines);

const prevSecrets = readStoreFile(resolve(STORE_DIR, "secrets.env"));
const prevManifest = readJson(resolve(STORE_DIR, "broker.manifest.json"), null);
const prevSmtp = prevManifest && Array.isArray(prevManifest.smtp) ? prevManifest.smtp[0] : null;
const realVars = seedRealVars(vars, prevSecrets, isBrokered);

const state = newState(PROJECT);

// 1. SMTP group (password held by the relay; host/port rewritten to the alias).
const smtp = detectSmtp(recipes.smtp, vars, realVars, prevSmtp, SMTP_ALIAS, SMTP_PORT);
if (smtp) {
  brokerSmtp(state, smtp);
  log.ok(`SMTP relay: app → ${SMTP_ALIAS}:${SMTP_PORT} → ${smtp.upstreamHost}:${smtp.upstreamPort} (creds held by broker)`);
}

// 2. HTTP recipes: single-variable secrets with a known destination.
for (const [key, value] of realVars) {
  if (state.classified.has(key) || !value) continue;
  const r = matchHttpRecipe(recipes, key, value);
  if (!r) continue;
  brokerHttp(state, key, value, r);
  log.ok(`HTTP inject: ${key} → ${r.header} for ${r.hosts.join(", ")}`);
}

// 3. Unrouted secrets: look secret, but we don't know where they're sent.
for (const [key, value] of realVars) {
  if (state.classified.has(key) || !value) continue;
  if (looksSecret(key, value)) {
    state.manifest.unrouted.push(key);
    log.warn(`${key} looks like a secret but has no recipe — left EXPOSED in .env. Use 'cdev-broker' to route it, or add a destination and re-run.`);
  }
}

// --check: dry run for tests / scriptable callers. Report how many secrets are
// still exposed in .env (a real value not yet replaced by a placeholder/blank,
// plus any unrouted) and exit.
if (hasFlag(args, "--check")) {
  let pending = state.manifest.unrouted.length;
  for (const { key } of state.store) {
    if (!isBrokered(vars.get(key) ?? "")) pending++;
  }
  console.log(`PENDING=${pending}`);
  process.exit(0);
}

if (state.store.length === 0) {
  log.warn("No brokerable secrets found. Nothing changed.");
  process.exit(0);
}

// ── write store, manifest, rewritten .env ─────────────────────────────────────
writeStoreAndManifest(STORE_DIR, state);
rewriteEnv(ENV_PATH, lines, state);

log.info(`Real values moved to ${resolve(STORE_DIR, "secrets.env")} (0600, host-only).`);
log.info(`Manifest written to ${resolve(STORE_DIR, "broker.manifest.json")}.`);
log.ok(`Rewrote ${ENV_PATH} — ${state.store.length} secret(s) brokered, none left in the project tree (except any "unrouted" warnings above).`);
