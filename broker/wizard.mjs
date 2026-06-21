#!/usr/bin/env node
// wizard.mjs — interactive front-end for the secret broker.
//
// Walks EVERY variable in a project's .env and lets you decide, per variable:
//   broker (known recipe) · create a recipe (unknown secret) · keep plain
//   (acknowledged exposed) · skip (decide later).
// Decisions are remembered in <store>/broker.decisions.json so handled vars are
// not re-asked; skipped vars resurface on the next run, and newly added vars are
// picked up automatically (see `cdev` --detect wiring in run.sh).
//
// Empty answers / EOF take the shown default, so piping answers (tests) and
// running non-interactively both work; --detect prints `UNHANDLED=<n>` and exits.
//
// Usage:
//   wizard.mjs --env <path> --store-dir <dir> [--recipes <path>] [--project <name>]
//             [--smtp-alias cdev-smtp] [--smtp-port 587] [--detect]

import { createInterface } from "node:readline";
import { resolve } from "node:path";
import { readFileSync } from "node:fs";
import {
  log, opt, hasFlag, parseEnv, varsFromLines, looksSecret, makeIsBrokered, matchHttpRecipe,
  loadRecipes, readStoreFile, readJson, readDecisions, writeDecisions,
  seedRealVars, newState, brokerHttp, brokerSmtp, detectSmtp,
  writeStoreAndManifest, rewriteEnv, unhandledVars, saveCustomHttpRecipe,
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
const SMTP_PORT = opt(args, "--smtp-port", "587");

const isBrokered = makeIsBrokered(SMTP_ALIAS);

// ── load .env + state ────────────────────────────────────────────────────────
let envText;
try { envText = readFileSync(ENV_PATH, "utf8"); }
catch { log.die(`Cannot read ${ENV_PATH}. Run from a project with a .env, or pass --env.`); }

const recipes = loadRecipes(RECIPES_PATH, CUSTOM_RECIPES);
const lines = parseEnv(envText);
const vars = varsFromLines(lines);
const prevSecrets = readStoreFile(resolve(STORE_DIR, "secrets.env"));
const prevManifest = readJson(resolve(STORE_DIR, "broker.manifest.json"), null);
const prevSmtp = prevManifest && Array.isArray(prevManifest.smtp) ? prevManifest.smtp[0] : null;
const prevHttpByRef = new Map((prevManifest && prevManifest.http || []).map((e) => [e.secretRef, e]));
const prevDecisions = readDecisions(STORE_DIR);
const realVars = seedRealVars(vars, prevSecrets, isBrokered);

// --detect: how many vars still need a decision? (used by run.sh on every cdev)
if (hasFlag(args, "--detect")) {
  console.log(`UNHANDLED=${unhandledVars(vars, prevDecisions, isBrokered).length}`);
  process.exit(0);
}

// ── interactive prompt plumbing (EOF / empty answer → default) ────────────────
// Event-driven so it works the same whether stdin is a TTY, a pipe of answers
// (tests), or empty (/dev/null → every prompt takes its default).
const rl = createInterface({ input: process.stdin });
const queue = [];     // buffered answer lines not yet consumed
const waiters = [];    // pending ask() resolvers
let closed = false;
rl.on("line", (line) => { const w = waiters.shift(); if (w) w(line); else queue.push(line); });
rl.on("close", () => { closed = true; while (waiters.length) waiters.shift()(undefined); });
const norm = (a, def) => (a == null || a.trim() === "" ? def : a.trim());
function ask(q, def = "") {
  process.stdout.write(q);
  if (queue.length) return Promise.resolve(norm(queue.shift(), def));
  if (closed) return Promise.resolve(def);
  return new Promise((res) => waiters.push((a) => res(norm(a, def))));
}

// ── classify each var for the summary table ──────────────────────────────────
const smtp = detectSmtp(recipes.smtp, vars, realVars, prevSmtp, SMTP_ALIAS, SMTP_PORT);
const smtpKeys = new Set(smtp ? [smtp.passVar, smtp.userVar, smtp.hostVar, smtp.portVar].filter(Boolean) : []);

function statusOf(key) {
  const real = realVars.get(key);
  if (smtpKeys.has(key)) return "SMTP relay group";
  if (prevDecisions[key] === "plain") return "plain (kept, acknowledged)";
  if (real === "") return "empty";
  const r = matchHttpRecipe(recipes, key, real);
  if (r) return `recipe: ${r.id}`;
  if (looksSecret(key, real)) return "secret — no recipe";
  return "plain config";
}

const state = newState(PROJECT);
state.decisions = { ...prevDecisions };

console.log("");
log.info(`Secret wizard for "${PROJECT}" — ${vars.size} variable(s) in ${ENV_PATH}`);
console.log("");
for (const [key] of vars) console.log(`    ${key.padEnd(28)} ${statusOf(key)}`);
console.log("");

// ── 1. SMTP group ────────────────────────────────────────────────────────────
if (smtp) {
  const priorSmtp = smtpKeys.size > 0 && [...smtpKeys].some((k) => prevDecisions[k] === "smtp");
  let choice = "b";
  if (!priorSmtp) {
    console.log(`SMTP group: ${[...smtpKeys].join(", ")} → relay ${SMTP_ALIAS}:${SMTP_PORT} (creds held by broker, never in the container).`);
    choice = (await ask("  [B]roker via relay / [p]lain (keep creds in .env) / [s]kip? [B] ", "b")).toLowerCase()[0];
  }
  if (choice === "b") {
    brokerSmtp(state, smtp);
    log.ok(`SMTP relay armed: app → ${SMTP_ALIAS}:${SMTP_PORT} → ${smtp.upstreamHost}:${smtp.upstreamPort}`);
  } else if (choice === "p") {
    for (const k of smtpKeys) state.decisions[k] = "plain";
  } // skip: leave undecided
}

// ── 2. per-var walk ──────────────────────────────────────────────────────────
for (const [key, value] of vars) {
  if (smtpKeys.has(key)) continue;
  const real = realVars.get(key);

  // Re-apply a prior decision without re-asking.
  if (prevDecisions[key] === "broker" && real) {
    const e = prevHttpByRef.get(key);
    const r = e ? { id: e.name, hosts: e.hosts, header: e.header, template: e.template }
                : matchHttpRecipe(recipes, key, real);
    if (r) { brokerHttp(state, key, real, r); continue; }
    // recipe vanished — fall through and re-ask
  } else if (prevDecisions[key] === "plain") {
    continue; // already acknowledged
  }
  if (real === "" || isBrokered(value) && prevDecisions[key]) continue; // empty / already handled

  const r = matchHttpRecipe(recipes, key, real);
  if (r) {
    const ans = (await ask(`${key}: matches recipe "${r.id}" → inject for ${r.hosts.join(", ")}.\n  [B]roker / [p]lain / [s]kip? [B] `, "b")).toLowerCase()[0];
    if (ans === "b") { brokerHttp(state, key, real, r); log.ok(`${key} → brokered via ${r.id}`); }
    else if (ans === "p") { state.decisions[key] = "plain"; }
    continue;
  }

  if (looksSecret(key, real)) {
    const ans = (await ask(`${key}: looks like a secret but has no recipe.\n  [c]reate a recipe / [p]lain (leave exposed) / [S]kip? [S] `, "s")).toLowerCase()[0];
    if (ans === "c") {
      const recipe = await createRecipe(key);
      if (recipe) { brokerHttp(state, key, real, recipe); log.ok(`${key} → brokered via new recipe "${recipe.id}"`); }
      else { state.manifest.unrouted.push(key); }
    } else if (ans === "p") { state.decisions[key] = "plain"; }
    else { state.manifest.unrouted.push(key); } // skip → still unrouted, resurfaces
    continue;
  }

  // plain config
  const ans = (await ask(`${key}: plain config value.\n  [P]lain (keep) / [c]reate a recipe / [s]kip? [P] `, "p")).toLowerCase()[0];
  if (ans === "c") {
    const recipe = await createRecipe(key);
    if (recipe) { brokerHttp(state, key, real, recipe); log.ok(`${key} → brokered via new recipe "${recipe.id}"`); }
    else { state.decisions[key] = "plain"; }
  } else if (ans === "p") { state.decisions[key] = "plain"; }
  // skip: leave undecided
}

rl.close();

// ── 3. write everything ──────────────────────────────────────────────────────
writeDecisions(STORE_DIR, state.decisions);
if (state.store.length > 0) {
  writeStoreAndManifest(STORE_DIR, state);
  rewriteEnv(ENV_PATH, lines, state);
}

const brokered = Object.values(state.decisions).filter((d) => d === "broker" || d === "smtp").length;
const plain = Object.values(state.decisions).filter((d) => d === "plain").length;
const skipped = unhandledVars(vars, state.decisions, isBrokered).length;
console.log("");
log.ok(`Done: ${brokered} brokered, ${plain} kept plain, ${skipped} skipped (will resurface next run).`);
if (state.store.length > 0) log.info(`Real values live in ${resolve(STORE_DIR, "secrets.env")} (0600, host-only).`);
process.exit(0);

// ── recipe creation ──────────────────────────────────────────────────────────
async function createRecipe(key) {
  const hostsRaw = await ask(`  Destination host(s) the secret may be sent to (comma-separated, e.g. api.example.com): `, "");
  const hosts = hostsRaw.split(",").map((h) => h.trim().toLowerCase()).filter(Boolean);
  if (hosts.length === 0) { log.warn("  No host given — leaving this one unrouted."); return null; }
  const header = await ask(`  HTTP header to inject [Authorization]: `, "Authorization");
  console.log("  Injection scheme:");
  console.log("    1) Bearer <secret>           (Authorization: Bearer …)");
  console.log("    2) <secret> (raw header value)");
  console.log("    3) Basic base64(user:<secret>)");
  console.log("    4) Basic base64(<secret>:)");
  const scheme = (await ask("  Choose [1]: ", "1"))[0];
  let template;
  if (scheme === "2") template = "${VALUE}";
  else if (scheme === "3") {
    const user = await ask("  Username for the Basic pair: ", "api");
    template = `Basic \${BASIC:${user}:VALUE}`;
  } else if (scheme === "4") template = "Basic ${BASIC:VALUE:}";
  else template = "Bearer ${VALUE}";

  const defId = key.toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-+|-+$/g, "");
  const id = (await ask(`  Recipe name (reusable across projects) [${defId}]: `, defId)) || defId;
  const recipe = { id, varName: `^${key}$`, valuePattern: null, hosts, header, template };
  saveCustomHttpRecipe(CUSTOM_RECIPES, recipe); // persist for reuse across projects
  log.ok(`  Saved recipe "${id}" → ${CUSTOM_RECIPES}`);
  return recipe;
}
