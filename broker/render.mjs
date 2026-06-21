#!/usr/bin/env node
// render.mjs — turn a broker manifest + secret store into runtime inputs for the
// sibling containers, called by run.sh at session start.
//
//   - writes <store>/postfix.env (0600) with the real upstream SMTP credentials,
//     consumed by the boky/postfix container via `docker run --env-file`
//     (keeps secrets out of argv / the host process list),
//   - prints non-secret facts to stdout for bash to `eval`:
//       HAS_SMTP=0|1   HAS_HTTP=0|1
//
// Usage: render.mjs --store-dir <dir>
import { readFileSync, writeFileSync, chmodSync } from "node:fs";
import { resolve } from "node:path";
import { opt, readStoreFile } from "./lib.mjs";

const args = process.argv.slice(2);
const STORE = resolve(opt(args, "--store-dir", "."));

let manifest;
try { manifest = JSON.parse(readFileSync(resolve(STORE, "broker.manifest.json"), "utf8")); }
catch { console.log("HAS_SMTP=0\nHAS_HTTP=0"); process.exit(0); }

const secrets = readStoreFile(resolve(STORE, "secrets.env"));

const hasSmtp = (manifest.smtp || []).length > 0;
const hasHttp = (manifest.http || []).length > 0;

if (hasSmtp) {
  const s = manifest.smtp[0];
  const user = s.usernameRef ? secrets[s.usernameRef] || "" : "";
  const pass = secrets[s.passwordRef] || "";
  // boky/postfix env-file. With no published ports the relay is reachable only
  // by containers on the private per-project network, which is the trust edge.
  const env = [
    `RELAYHOST=[${s.upstreamHost}]:${s.upstreamPort}`,
    `RELAYHOST_USERNAME=${user}`,
    `RELAYHOST_PASSWORD=${pass}`,
    `ALLOWED_SENDER_DOMAINS=`,            // accept any sender from the private net
    `MASQUERADE_DOMAINS=`,
    ``,
  ].join("\n");
  const p = resolve(STORE, "postfix.env");
  writeFileSync(p, env, { mode: 0o600 });
  chmodSync(p, 0o600);
}

console.log(`HAS_SMTP=${hasSmtp ? 1 : 0}`);
console.log(`HAS_HTTP=${hasHttp ? 1 : 0}`);
