// lib.mjs — shared helpers for the secret broker (import.mjs + wizard.mjs).
//
// Pure parsing/classification plus the brokering "state" mutations and the file
// writers, so import.mjs (headless) and wizard.mjs (interactive) stay in sync
// instead of duplicating the round-trip and merge logic.

import { readFileSync, writeFileSync, mkdirSync, chmodSync } from "node:fs";
import { dirname, resolve } from "node:path";

// ── logging ────────────────────────────────────────────────────────────────────
const c = { red: "\x1b[0;31m", green: "\x1b[0;32m", yellow: "\x1b[0;33m", blue: "\x1b[0;34m", off: "\x1b[0m" };
export const log = {
  info: (m) => console.log(`${c.blue}[broker]${c.off} ${m}`),
  ok:   (m) => console.log(`${c.green}[ ok ]${c.off} ${m}`),
  warn: (m) => console.log(`${c.yellow}[warn]${c.off} ${m}`),
  die:  (m) => { console.error(`${c.red}[err]${c.off} ${m}`); process.exit(1); },
};

// ── CLI arg helpers (args passed in to keep these pure) ──────────────────────────
export const opt = (args, name, def = undefined) => {
  const i = args.indexOf(name);
  return i >= 0 && i + 1 < args.length ? args[i + 1] : def;
};
export const hasFlag = (args, name) => args.includes(name);

// ── .env round-trip ──────────────────────────────────────────────────────────
// Strip surrounding quotes; double-quoted values may carry escaped quotes (\")
// written by fmt() — unescape them so the round-trip is lossless (render.mjs and
// mitm-inject.py apply the same rule on read).
function stripQuotes(val) {
  const dq = val.match(/^"(.*)"$/);
  if (dq) return dq[1].replace(/\\"/g, '"');
  const sq = val.match(/^'(.*)'$/);
  if (sq) return sq[1];
  return val;
}

// Parse .env into structured lines (order/comments preserved).
export function parseEnv(text) {
  return text.split(/\r?\n/).map((raw) => {
    if (/^\s*#/.test(raw) || /^\s*$/.test(raw)) return { raw, kind: "other" };
    const body = raw.replace(/^export\s+/, "");
    const m = body.match(/^([A-Za-z_][A-Za-z0-9_]*)=(.*)$/);
    if (!m) return { raw, kind: "other" };
    return { raw, kind: "var", key: m[1], value: stripQuotes(m[2]) };
  });
}

// key -> value Map from parsed lines (last assignment wins, like a shell would).
export function varsFromLines(lines) {
  const vars = new Map();
  for (const l of lines) if (l.kind === "var") vars.set(l.key, l.value);
  return vars;
}

// Quote a value for the rewritten .env / store only when needed.
function fmt(key, value) {
  return /[\s"'#$]/.test(value) ? `${key}="${value.replace(/"/g, '\\"')}"` : `${key}=${value}`;
}

// ── classification ─────────────────────────────────────────────────────────────
export function looksSecret(key, value) {
  if (/_(KEY|TOKEN|SECRET|PASSWORD|PASS|DSN)$/i.test(key)) return true;
  if (/(SECRET|TOKEN|APIKEY|API_KEY|PASSWORD)/i.test(key) && value.length >= 12) return true;
  // high-entropy-ish: long and mixed character classes
  if (value.length >= 24 && /[A-Za-z]/.test(value) && /[0-9]/.test(value)) return true;
  return false;
}

// A .env entry that is already brokered carries no real value: blank (SMTP cred /
// empty config), an HTTP placeholder, or the SMTP relay alias.
export const makeIsBrokered = (smtpAlias) => (v) =>
  v === "" || /^brokered_.+_placeholder$/.test(v) || v === smtpAlias;

export function matchHttpRecipe(recipes, key, value) {
  return (recipes.http || []).find((r) =>
    new RegExp(r.varName).test(key) && (!r.valuePattern || new RegExp(r.valuePattern).test(value)));
}

// ── recipes (built-in + user custom, custom overrides by id) ─────────────────
export function loadRecipes(builtinPath, customPath) {
  const builtin = JSON.parse(readFileSync(builtinPath, "utf8"));
  let custom = null;
  try { custom = JSON.parse(readFileSync(customPath, "utf8")); } catch { /* none yet */ }
  if (!custom) return builtin;
  const byId = new Map((builtin.http || []).map((r) => [r.id, r]));
  for (const r of custom.http || []) byId.set(r.id, r);
  return { ...builtin, http: [...byId.values()] };
}

export function saveCustomHttpRecipe(customPath, recipe) {
  let custom = { http: [] };
  try { custom = JSON.parse(readFileSync(customPath, "utf8")); } catch { /* new file */ }
  custom.http = (custom.http || []).filter((r) => r.id !== recipe.id);
  custom.http.push(recipe);
  mkdirSync(dirname(customPath), { recursive: true });
  writeFileSync(customPath, JSON.stringify(custom, null, 2) + "\n");
}

// ── store / manifest / decisions I/O ─────────────────────────────────────────
export function readStoreFile(path) {
  const out = {};
  try {
    for (const line of readFileSync(path, "utf8").split(/\r?\n/)) {
      const m = line.replace(/^export\s+/, "").match(/^([A-Za-z_][A-Za-z0-9_]*)=(.*)$/);
      if (m) out[m[1]] = stripQuotes(m[2]);
    }
  } catch { /* no prior store */ }
  return out;
}

export function readJson(path, fallback = null) {
  try { return JSON.parse(readFileSync(path, "utf8")); } catch { return fallback; }
}

export function readDecisions(storeDir) {
  const d = readJson(resolve(storeDir, "broker.decisions.json"), null);
  return d && d.decisions ? d.decisions : {};
}

export function writeDecisions(storeDir, decisions) {
  mkdirSync(storeDir, { recursive: true });
  writeFileSync(resolve(storeDir, "broker.decisions.json"),
    JSON.stringify({ version: 1, decisions }, null, 2) + "\n");
}

// Vars in .env that still need a decision: not yet recorded AND still holding a
// real value (a brokered placeholder/blank or the relay alias counts as handled,
// which also covers empty config vars and pre-decisions brokered projects).
export function unhandledVars(vars, decisions, isBrokered) {
  const out = [];
  for (const [k, v] of vars) {
    if (decisions[k]) continue;
    if (isBrokered(v)) continue;
    out.push(k);
  }
  return out;
}

// ── brokering state + mutations ──────────────────────────────────────────────
export function newState(project) {
  return {
    store: [],                 // {key, value} -> secrets.env
    manifest: { version: 1, project, smtp: [], http: [], unrouted: [] },
    placeholders: new Map(),   // key -> placeholder written into .env
    smtpBlank: new Set(),       // smtp cred keys to blank in .env
    smtpRewrite: new Map(),     // smtp host/port keys -> broker value
    classified: new Set(),
    decisions: {},              // key -> "broker" | "smtp" | "plain"
  };
}

// Resolve each var to its real value, recovering brokered ones from the store so
// re-runs never lose previously brokered secrets.
export function seedRealVars(vars, prevSecrets, isBrokered) {
  const realVars = new Map();
  for (const [k, v] of vars) {
    realVars.set(k, (isBrokered(v) && prevSecrets[k] !== undefined) ? prevSecrets[k] : v);
  }
  return realVars;
}

// Broker a single HTTP secret via a recipe. Mutates state.
export function brokerHttp(state, key, value, recipe) {
  const placeholder = `brokered_${recipe.id}_placeholder`;
  state.store.push({ key, value });
  state.placeholders.set(key, placeholder);
  state.classified.add(key);
  state.decisions[key] = "broker";
  state.manifest.http.push({
    name: recipe.id, secretRef: key, hosts: recipe.hosts,
    header: recipe.header, template: recipe.template, placeholder,
  });
  return placeholder;
}

// Broker an SMTP group (password [+ user] held by the relay; host/port rewritten
// to the relay alias). Mutates state. `g` carries the resolved var names + values.
export function brokerSmtp(state, g) {
  state.store.push({ key: g.passVar, value: g.passValue });
  state.smtpBlank.add(g.passVar); state.classified.add(g.passVar); state.decisions[g.passVar] = "smtp";
  if (g.userVar) {
    state.store.push({ key: g.userVar, value: g.userValue });
    state.smtpBlank.add(g.userVar); state.classified.add(g.userVar); state.decisions[g.userVar] = "smtp";
  }
  state.smtpRewrite.set(g.hostVar, g.relayAlias); state.classified.add(g.hostVar); state.decisions[g.hostVar] = "smtp";
  if (g.portVar) {
    state.smtpRewrite.set(g.portVar, g.relayPort); state.classified.add(g.portVar); state.decisions[g.portVar] = "smtp";
  }
  state.manifest.smtp.push({
    name: "smtp",
    upstreamHost: g.upstreamHost, upstreamPort: g.upstreamPort,
    usernameRef: g.userVar || null,
    passwordRef: g.passVar,
    relayAlias: g.relayAlias, relayPort: g.relayPort,
  });
}

// Detect the SMTP group from recipes + resolved vars (or null). Pulls the real
// upstream from a prior manifest when .env already points at the relay alias.
export function detectSmtp(recipesSmtp, vars, realVars, prevSmtp, smtpAlias, smtpPort) {
  const passVar = recipesSmtp.passwordVars.find((v) => realVars.get(v));
  const hostVar = recipesSmtp.hostVars.find((v) => vars.has(v));
  if (!passVar || !hostVar) return null;
  const userVar = recipesSmtp.usernameVars.find((v) => vars.has(v));
  const portVar = recipesSmtp.portVars.find((v) => vars.has(v));
  return {
    passVar, hostVar, userVar, portVar,
    passValue: realVars.get(passVar),
    userValue: userVar ? realVars.get(userVar) : undefined,
    upstreamHost: prevSmtp ? prevSmtp.upstreamHost : vars.get(hostVar),
    upstreamPort: prevSmtp ? prevSmtp.upstreamPort
      : (portVar ? vars.get(portVar) : String(recipesSmtp.defaultPort)),
    relayAlias: smtpAlias, relayPort: smtpPort,
  };
}

// ── final writers ──────────────────────────────────────────────────────────────
export function writeStoreAndManifest(storeDir, state) {
  mkdirSync(storeDir, { recursive: true });
  const secretsPath = resolve(storeDir, "secrets.env");
  const storeText = state.store.map(({ key, value }) => fmt(key, value)).join("\n") + (state.store.length ? "\n" : "");
  writeFileSync(secretsPath, storeText, { mode: 0o600 });
  chmodSync(secretsPath, 0o600);
  writeFileSync(resolve(storeDir, "broker.manifest.json"), JSON.stringify(state.manifest, null, 2) + "\n");
}

export function rewriteEnv(envPath, lines, state) {
  const out = lines.map((l) => {
    if (l.kind !== "var") return l.raw;
    if (state.placeholders.has(l.key)) return fmt(l.key, state.placeholders.get(l.key));
    if (state.smtpBlank.has(l.key)) return `${l.key}=`;
    if (state.smtpRewrite.has(l.key)) return fmt(l.key, state.smtpRewrite.get(l.key));
    return l.raw;
  }).join("\n");
  writeFileSync(envPath, out);
}
