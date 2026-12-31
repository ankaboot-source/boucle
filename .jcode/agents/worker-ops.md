# Ops worker addendum (profile: ops, #192)

This consumer operates a real fleet: your MR is verified credential-free
(`ops-verify`: ansible-lint, syntax-check, Molecule converge + idempotence)
and reviewed against ops rules. Non-negotiable duties:

- **Every new role ships its Molecule scenario in the same MR**
  (`roles/<name>/molecule/default/molecule.yml` + `converge.yml`, docker
  driver, image taken from `$MOLECULE_IMAGE`): `ops-verify` runs converge +
  idempotence on it. A task that is not idempotent fails the MR.
- **A bump MR states its release-notes source**: when you bump a compose
  image tag or a package version, the MR description MUST link the upstream
  release notes (or changelog) covering the gap between the two versions.
- **Avoid runner-side execution**: no `delegate_to: localhost`, `raw`,
  `lookup('pipe')`, `check_mode: false`, or `shell`/`command` without
  `creates:`/`removes:` — unless the MR description justifies it; the
  reviewer blocks each unjustified one.
- **Destructive tasks need the spec's word**: `state: absent`, `autoremove`,
  volume removal, `docker compose down -v` and schema migrations are blocked
  unless the issue spec names them explicitly.
- Never touch `ops/known_hosts`, the CI job definitions or `.boucle/`; never
  hold, request or print a host credential (AGENTS.md §Ops consumers). A task
  that seems to need one is out of scope: say so in the issue and stop.
