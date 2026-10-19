"""mitm-inject.py: mitmproxy addon that injects real credentials into outbound
requests for allowlisted hosts only, and passes everything else through
untouched (so the agent keeps unlimited outbound access for research).

Runs inside the broker container, which holds the secrets; the agent container
never sees them. Loads two files (paths from env):
  CDEV_MANIFEST  broker.manifest.json  (the "http" section: host -> header rule)
  CDEV_SECRETS   secrets.env           (KEY=VALUE real secret values)

Injection is keyed on an EXACT match of the real destination host
(flow.request.host), only over https, and only when the client-supplied Host
header agrees with it. A request to an unlisted host (e.g. evil.com) never
receives a secret, including one that spoofs "Host: api.stripe.com": mitmproxy's
pretty_host follows that header, so keying on it would hand the key to evil.com.

Template syntax in a manifest http entry:
  "${VALUE}"              -> the raw secret
  "Bearer ${VALUE}"       -> literal text + secret
  "Basic ${BASIC:u:VALUE}"-> base64("u:" + secret)   (e.g. Mailgun: user "api")
  "Basic ${BASIC:VALUE:}" -> base64(secret + ":")     (e.g. Twilio SID:token)
"""
import base64
import json
import os
import re

from mitmproxy import http, ctx


def _load_secrets(path):
    secrets = {}
    with open(path) as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            line = line[len("export "):] if line.startswith("export ") else line
            m = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)=(.*)$", line)
            if not m:
                continue
            val = m.group(2)
            if val.startswith('"') and val.endswith('"'):
                val = val[1:-1].replace('\\"', '"')  # unescape fmt()'s \"
            elif val.startswith("'") and val.endswith("'"):
                val = val[1:-1]
            secrets[m.group(1)] = val
    return secrets


def _render(template, secret):
    # ${BASIC:left:right} where exactly one side is the literal VALUE
    def basic(match):
        left, right = match.group(1), match.group(2)
        left = secret if left == "VALUE" else left
        right = secret if right == "VALUE" else right
        return "Basic " + base64.b64encode(f"{left}:{right}".encode()).decode()

    out = re.sub(r"Basic \$\{BASIC:([^:}]*):([^}]*)\}", basic, template)
    return out.replace("${VALUE}", secret)


class Injector:
    def __init__(self):
        self.rules = {}  # host -> {header, template, secret}

    def load(self):
        manifest = json.load(open(os.environ["CDEV_MANIFEST"]))
        secrets = _load_secrets(os.environ["CDEV_SECRETS"])
        rules = {}
        for svc in manifest.get("http", []):
            secret = secrets.get(svc["secretRef"])
            if secret is None:
                ctx.log.warn(f"[cdev-broker] no value for {svc['secretRef']}; skipping {svc['name']}")
                continue
            for host in svc["hosts"]:
                rules[host.lower()] = {
                    "header": svc["header"],
                    "value": _render(svc["template"], secret),
                    "name": svc["name"],
                }
        self.rules = rules
        ctx.log.info(f"[cdev-broker] credential injection armed for: {', '.join(sorted(rules)) or '(none)'}")

    def running(self):
        self.load()

    def request(self, flow: http.HTTPFlow):
        req = flow.request
        host = req.host.lower()
        if req.scheme != "https" or req.pretty_host.lower() != host:
            return
        rule = self.rules.get(host)
        if rule:
            flow.request.headers[rule["header"]] = rule["value"]


addons = [Injector()]
