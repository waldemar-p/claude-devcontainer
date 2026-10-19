# TODO

- Verify the broker end to end on a live Docker host: the `boky/postfix` env-var names
  (`RELAYHOST`, `RELAYHOST_USERNAME`, `RELAYHOST_PASSWORD`, `ALLOWED_SENDER_DOMAINS`,
  `MASQUERADE_DOMAINS` in `broker/render.mjs`) and the `mitmdump` invocation in `run.sh`
  `broker_up` against the pinned image digests. `test.sh` covers only the host-side logic.
- Verify the `setup.sh --sysbox-version` upgrade path on a real Debian/RPM host: it removes all
  containers, installs the new package over the old one, and restarts Docker. `test.sh` cannot
  exercise it (`--files-only` skips the host install).
