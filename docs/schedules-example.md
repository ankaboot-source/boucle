# Scheduled maintenance templates (`.boucle-schedules/*.md`)

Opt-in: set `BOUCLE_SCHEDULES_ENABLED=true`. Each file is an issue body with
YAML frontmatter. When the cron is due, boucle creates the issue with
`boucle:triage` and the normal loop takes over — nothing about it is
special-cased downstream.

Granularity is **hourly**: the doctor sweeps every few minutes, so the
minute field is parsed and ignored. Times are UTC.

## `dependency-refresh.md`

```markdown
---
cron: "0 6 * * 1"
title: "chore: refresh dependencies"
labels: "chore"
enabled: false
---

Update the project's dependencies to their latest compatible versions.

Acceptance criteria:
- the default build command (`boucle-build`, i.e. `npm ci` + `npm run build`
  with the install reused while the lockfile matches) succeeds.
- No major-version bump without a note in the MR explaining the migration.
- The deployed preview renders the home page unchanged.
```

## `accessibility-audit.md`

```markdown
---
cron: "0 7 1 * *"
title: "audit: accessibility sweep"
labels: "a11y"
enabled: false
---

Audit the live site against WCAG AA and fix what can be fixed safely.

Acceptance criteria:
- Every image has a meaningful `alt`.
- Colour contrast meets AA on body text and interactive elements.
- The page is fully navigable by keyboard.
```

## `fleet-patch-status.md`

```markdown
---
cron: "0 6 * * 1"
title: "audit: fleet patch status"
labels: "ops"
enabled: false
---

Audit the fleet's patch status without changing a host. This is a scheduled
issue, not a rollout: the agent-free `ops-apply` job remains the only path
that applies a playbook (see LOOP.md §Apply on release: `ops-apply`).

Acceptance criteria:
- Every host in `ops/inventory.yml` is reachable with the observe identity.
- The pending security updates are listed per host, with the package names.
- The report names any host whose host key no longer matches
  `ops/known_hosts`; do NOT re-pin it from this issue.
- No host is modified. A patching rollout needs a release tag, not this audit.
```

All templates ship disabled (`enabled: false`): they are examples, not
defaults. A scheduled issue is created only when
`BOUCLE_SCHEDULES_ENABLED=true`; that opt-in is unrelated to the ops jobs and
NEVER gates `ops-apply`.

**Exception — the ops preset.** `bin/setup --profile ops` installs
`fleet-patch-status.md` and `snapshot-drill.md` into `.boucle-schedules/`
with `enabled: true` and writes `BOUCLE_SCHEDULES_ENABLED=true` **only when
the variable is absent** — an operator's explicit `false` survives the
re-run, and an existing template file is never clobbered. The examples below
stay disabled: they are the hand-written defaults for non-ops repos.

## `snapshot-drill.md`

```markdown
---
cron: "0 6 1 * *"
title: "audit: snapshot drill"
labels: "ops"
enabled: false
---

Restore-test one snapshot without touching production. Take the snapshot
reference of one host from the latest rollout report (marker
`<!-- boucle:ops-rollout v=1 -->`), restore it to a scratch instance, and
compare the result with the running service. A snapshot nobody ever restored
is a hope, not a rollback path (see LOOP.md §The rollout's safety net). This
is a scheduled issue, never a rollout: the agent-free `ops-apply` job remains
the only path that applies the playbook.
```
