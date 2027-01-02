# CONTEXT.md — Boucle project context

> **Maintenance** — This document captures the context, identity, tech stack
> and constraints of boucle. Any change to scope, stack, or constraints must
> update it. See [AGENTS.md](AGENTS.md) for contribution conventions.

## 1. Identity

Boucle is an AI **product factory** for **Product Builders** — **loop
engineering** is the name for how it works. It turns a forge issue (GitLab or
GitHub) into a deployed product, without continuous human intervention — the
human stays in the loop at decision points (spec validation, MR/PR approval).
Where most agents stop at a merge request, boucle merges (serially), deploys
and verifies production.

Boucle **lowers the barrier to entry** for building websites and applications,
while integrating with **developer CI/CD practices**. Unlike SaaS platforms
that lock the user into a closed UI, boucle lives in the forge — no new
frontend, no server to maintain, no computer to keep running.

Boucle **frees the user from interactive chats** that demand a permanent
presence in front of the screen — a dynamic that is often toxic. Work
happens asynchronously, driven by labels and comments.

Boucle was extracted from a real benchmark: the maintenance of a static
Astro website (GitLab-hosted, deployed to Cloudflare Pages). The failure
modes observed there — and in the *looper* POC that preceded boucle —
shaped the design.

> **Dogfood status (2026-08, updated 2026-10):** The engine repo no longer
> dogfoods on a consumer (the origin Astro site was split out to its own repo
> to separate engine from consumer). Dogfooding is **suspended voluntarily** —
> the existing mix of engine and consumer code in one repo was untenable. A
> dedicated test consumer will be re-introduced once the engine/consumer
> separation is stable. Until then, new classes of bugs are discovered on
> real consumers; the lessons in `LESSONS.yml` catalog the forward-looking operating principles.
> **The upstream flywheel (#54 item 8) is now real instead of pending:** the
> doctor-triggered retro role analyses a consumer's own loops and proposes
> anonymized findings upstream; on the engine repo itself, T2 resolves to true
> (`BOUCLE_RETRO_CONTRIBUTE=auto` on the upstream), so its proposals arrive as
> human-reviewed contribution PRs — see [LOOP.md](LOOP.md)
> §"Auto-improvement — the retro".

## 2. Features

- **Self-maintaining documentation** — boucle keeps its charter docs
  (`AGENTS.md`, `CONTEXT.md`, `LOOP.md`) in
  sync with the code as part of each work cycle. The triage identifies
  impacted docs, the worker updates them in the same MR, the reviewer
  verifies doc conformance and completeness, and the e2e verifies docs
  match production reality. A doc that drifts from the system it describes
  is treated as a bug.
- **Do-Not-Disturb mode** — an **opt-in** quiet window (disabled by default; `BOUCLE_DND_ENABLED=true`, default 22:00–07:00) during which the spec-validation gate is auto-validated, letting the loop run autonomously up to the MR without contacting the human. Preserves the human's quality of life; MR approval stays human-gated (in mono-user mode via a 👍 emoji on the reviewer's PASS comment on the PR — native self-approval is unreliable when the author is the bot). Autonomy must be explicit: opt-in globally, or per issue via the `boucle:autonomous` label. See [LOOP.md](LOOP.md) §Do-Not-Disturb (`BOUCLE_DND_*` variables).
- **Self-improvement flywheel (retro)** — a doctor-triggered bounded role
  analyses past loops (failures, successes, limits, need-vs-delivered gap) and
  proposes anonymized findings **upstream only** (`ankaboot-source/boucle`):
  enrich a similar `boucle:report` issue, or create one with a proposed
  implementation plan. On the upstream repo itself (T2,
  `BOUCLE_RETRO_CONTRIBUTE=auto`), a bounded `retro-impl` run MAY open a
  human-reviewed contribution PR. Anonymization is enforced by code
  (`retro_scrub`); consumers never implement locally — their only local trace
  is the per-run report issue (label `boucle:retro`). See [LOOP.md](LOOP.md)
  §Auto-improvement (`BOUCLE_RETRO_*` variables).
- **Cost accounting where the operator reads it** — cost is measured per run
  (`cost.json`, `health.jsonl`) and published per issue on `boucle/metrics`;
  the two surfaces an operator actually reads now carry it. `bin/boucle done
  <iid>` states the issue's tokens, dollars and agent-run count in its evidence
  note, read from the issue's row on the `boucle/metrics` branch (the worker's
  `cost.json` is absent in the human's checkout). The status board shows one
  monthly line rendered from the doctor-computed `BOUCLE_COST_SUMMARY`. Both
  are fail-open and never print `$0.00` for "not measured"; the monthly total
  uses the health-row formula (prompt tokens only) and is therefore a lower
  bound by construction. See [LOOP.md](LOOP.md) §Cost accounting.
- **New-member onboarding** — opt-in (`BOUCLE_ONBOARD_ENABLED=true`; default off): the doctor pass lists the project members, and each human member added at Developer level or above receives one unlabelled welcome issue assigned to them — the forge then sends its own assignment email. The issue carries the engine tutorial (or the consumer's root `ONBOARDING.md`) plus a link to and an excerpt of the project documentation. The tutorial is available in English and French (`BOUCLE_ONBOARD_LANG`). See [LOOP.md](LOOP.md) §"New-member onboarding" (`BOUCLE_ONBOARD_*` variables).
- **Charter bootstrap** — opt-in (`BOUCLE_CHARTER_BOOTSTRAP=true`; default off): the doctor pass offers to generate each **missing** consumer charter doc (`CONTEXT.md`, `DESIGN.md`) as one dispatched issue, labelled `boucle:triage`, assigned to the bot and chained, so the loop writes the file and the human reviews the MR. Dedup is the forge marker `<!-- boucle:charter v=1 doc=<name> -->` in any issue state (open or closed), fail-closed on a failed lookup. A *present but incomplete* `DESIGN.md` (`bin/check-design-charter` exit 1) is the consumer's own work and is never generated over — only a missing one (exit 2) qualifies. See [LOOP.md](LOOP.md) §Charter bootstrap.
- **Deterministic gate** — opt-in (`BOUCLE_GATE_COMMAND`): a consumer-supplied command run at the MR head before the reviewer agent, whose exit code is the verdict. A block consumes an iteration and returns the issue to the worker with the output; at `BOUCLE_MAX_ITERATIONS` it escalates with a `gate-failure` / `gate-timeout` diagnostic. Empty = reviewer behaviour unchanged. Behind a passed gate the reviewer grades only what the gate cannot check (spec conformance as amended by human comments, must-haves, non-goals, doc conformance, readability) and never re-verifies what the gate covered; when a diff-size limit is configured, the measured size rides the same prompt as a second fact. It is also where a consumer's **security stage** lives — boucle ships no scanner and names none; a scanner is a gate command (recipes and the advisory trap: [LOOP.md](LOOP.md) §Recipes: what to put in the gate). See [LOOP.md](LOOP.md) §Deterministic gate (`BOUCLE_GATE_COMMAND`).
- **Mechanical diff-size limit** — opt-in (`BOUCLE_MAX_DIFF_LINES`, default
  `0` = disabled): the worker stage counts changed lines (additions +
  deletions, merge-base view, lockfiles/generated excluded via
  `BOUCLE_MAX_DIFF_EXCLUDE`) with `bin/diff-size`. Over the limit the reviewer
  is not invoked: a machine note is posted on the issue and the issue is
  routed back to triage, which splits the spec into Size S/M sub-issues; the
  branch and its commits are preserved. A human reply whose first line is
  `limit: <n>` or `limit: off` overrides the limit for that issue. See
  [LOOP.md](LOOP.md) §Diff-size limit.
- **Bot-PR auto-merge** — opt-in (`BOUCLE_AUTOMERGE_ENABLED=true`; default off): the doctor sweep merges dependency-bot PRs (dependabot, renovate) once their checks are green — patch/minor bumps, github-actions major bumps (encapsulated CLI tooling), security bumps at any version, and `chore(boucle):` engine-sync MRs. Fail-closed policy; code-lib majors and worker MRs stay human-gated (LESSONS #85). See [LOOP.md](LOOP.md) §Bot-PR auto-merge.
- **Specs that remember** — before triage, `bin/related-issues` selects past issues without a model (the cited ones, then the closest closed ones) and injects a short digest of each: the validated spec's summary and the human exchange. The new spec cites and respects those decisions; the agent can look up another issue on demand. On by default (`BOUCLE_RELATED_ENABLED`), fail-open. See [LOOP.md](LOOP.md) §Related past issues.
- **Lesson admission path and cap** — a new class of mistake goes to a code fix, then to a deterministic check recorded as an `enforced_by` entry, and only then to a prompt lesson; a file holds at most 121 injectable lessons (`bin/check-lessons`), and above that cap the gate grades the delta against the base — an increase fails, a standing debt is a warning — so accumulated debt never blocks an unrelated change. See [LOOP.md](LOOP.md) § "Lessons — two files, one name".

## 3. Target audience

- **Product Builders**: those who build products (websites, applications) but
  are not necessarily full-time developers.
- Refinement (triage) and end-to-end testing make boucle accessible to those
  who do not master the entire CI/CD chain.
- The human stays in the loop: spec validation (readable TL;DR), MR approval.
- A solo builder should not have to run a second forge account just to use
  boucle. Mono-user mode (the default when no `--bot-id` is given) supports
  that: one account carries the issues, the MRs and the loop's own actions.
  It costs degraded notifications (the forge stops signalling "your turn"
  once there is no assignee change, and does not notify you about your own
  activity by default), so a dedicated bot identity stays the recommended
  install — automated on GitLab via project service accounts, manual on GitHub
  (create an account at https://github.com/signup, a PAT at
  https://github.com/settings/tokens/new, then pass `--bot-token <pat> --bot-id <id>`).

## 4. Tech stack

| Layer | Technology |
| --- | --- |
| Forge | GitLab, GitHub |
| CI/CD | GitLab CI (8 stages) / GitHub Actions (8 stages) — shared shell library `lib/boucle-ci/` |
| AI agents | jcode (6 roles: triage, worker, reviewer, e2e, retro, retro-impl) |
| Models | glm-5.4 (triage, e2e, retro), deepseek-v4.1-flash (worker, reviewer, retro-impl) — open-weight preference |
| Knowledge graph | codebase-memory-mcp |
| Browser | [Moli](https://github.com/lexmount/moli) — one Apache-2.0 Rust binary (V8 + Servo/Stylo + Taffy + Parley) for both preview rendering (`moli fetch`, one process per viewport) and the functional navigation specs (`moli serve`, one server per run holding one session across the suite). No Chromium, no Node on the browser path. |
| Navigation test runner | [ferridriver](https://github.com/ferri-land/ferridriver) — one static musl Rust binary (Apache-2.0 OR MIT), pinned by version and SHA-256 in `bin/lib/ferridriver.sh`. It runs Playwright-shaped TypeScript specs against the CDP endpoint `moli serve` exposes; `bin/nav-run` starts the browser, injects `$BASE` as `baseURL` through a throwaway config overlay and runs the specs of `BOUCLE_NAV_SPEC_DIR`. The spec dialect is Playwright's; the runtime is not — no Node. |
| Diagram syntax gate | [merman-cli](https://github.com/Latias94/merman) — one static Rust binary (MIT OR Apache-2.0), pinned and baked into the agents image. `bin/check-mermaid` runs one `parse` per ```mermaid fence; no Mermaid or jsdom npm tree, no Node on the gate path. |
| Deployment | Pluggable: Cloudflare Pages (default), GitHub Pages, GitLab Pages, external (consumer's own CI) |
| Tests | bats (shell), `bin/check-shell` (bash -n + shellcheck at info severity + trap-handler ordering + case exhaustiveness), shfmt |
| Hooks | pre-commit |
| Vendored skills | `.jcode/skills/` — content borrowed from the maintainer's skill library, synced from upstream. Only one component ships executable code: `ui-ux-pro-max` (Python stdlib-only, engine of the worker's design skill). No boucle-authored Python. |
| Design charter | `.jcode/DESIGN-template.md` — per-site design system file (product context → tokens → motion → components → content/iconography/visual foundations), derivative of superdesign-skill DESIGN.md (MIT) and named after that concept. Consumer sites keep their own `DESIGN.md`; the worker reads it before any UI work and it overrides generic design recommendations. `bin/check-design-charter` validates the charter structure (sections, tokens, no placeholders) before UI work. |

Boucle is designed to be **forge-agnostic and deploy-agnostic**. The forge
abstraction layer (`bin/forge/${BOUCLE_FORGE}.sh`) and the shared CI shell
library (`lib/boucle-ci/`) let the same loop run on GitLab CI or GitHub
Actions. Deployment is Cloudflare Pages for the MVP, with other targets
planned.

## 5. Philosophy

### Open-source and open-weight

Boucle favors **open-source** in the spirit of libre — not merely technicist
open-source. This includes a **preference for open-weight models**: boucle's
agents use accessible models, in the spirit of technological sovereignty and
accessibility.

### Technological ethics

Technology must not serve:

- **autonomous weapons** (weapon systems without human supervision),
- **mass surveillance** (population-wide cyber-surveillance),
- **human rights violations** and war crimes,
- **colonialism** and recolonization,
- **environmental destruction** (ecocide),
- **genocide**.

This ethic is not a technical constraint but a **guiding principle**.
Contributions to boucle must align with this line.

## 6. Governance

- **ankaboot team**: decides on evolution (new features, architectural
  changes, breaking changes).
- **External contributors**: can propose via issues and MRs. The ankaboot
  team validates.
- **Contribution policy**: open to all. Anyone can contribute via MRs.
  Review is required, no restriction on who can propose.

## 7. Technical constraints

- **Fail-open**: auto-update must NEVER block the pipeline. Any error →
  warning + exit 0. A stale version is always better than a broken pipeline.
  The deterministic gate is the deliberate exception: when the consumer sets
  `BOUCLE_GATE_COMMAND`, a non-zero exit, timeout, or unreachable MR head
  blocks before the reviewer runs — never a pass.
- **Upstream-first**: fix in boucle FIRST, then update consumer, then
  remediate data. You must NEVER patch a consumer to work around a boucle
  defect.
- **Label-driven**: the state machine is driven by forge labels. No
  external database, no separate state API. Labels are the source of truth.
- **No agent process receives a host credential**: on an ops consumer the
  two jobs that hold an SSH identity (`ops-observe`, `ops-apply`) are
  agent-free, run on a dedicated runner, and never invoke `bin/jc`; every
  agent job launches under the environment allowlist (#191, #202).
- **Network confinement is the runner's job, not boucle's**: boucle controls
  the agent's environment, its transcript and its credentials, and does NOT
  confine its egress — shipping a sandbox would mean shipping a runtime to
  maintain, which contradicts "no server, no computer to keep running". A
  consumer who needs a confined agent runs a confined runner. See
  [LOOP.md](LOOP.md) §Agent job network posture.
- **Post-early**: agents must post FIRST, refine AFTER. Step waste is bug
  #1. An incomplete draft posted is ALWAYS better than a refinement never
  posted.
- **Idempotence**: all `bin/*` scripts (`setup`, `doctor`, `update`, `jc`)
  must be idempotent. Re-running a script must produce no additional side
  effects.
- **Serial merge**: `resource_group: boucle-merge` serializes all merges.
  You must NEVER parallelize merges — a concurrent rebase against a stale
  `master` produces conflicts and race conditions.
- **Anti-feedback-loop**: auto-update must skip push-source pipelines
  (`CI_PIPELINE_SOURCE == "push"`), otherwise the system enters an
  `update → commit → update → commit…` loop. **The guard lives in
  `bin/update` itself** (`BOUCLE_PIPELINE_SOURCE = push` → skip self-update),
  backed by the job rules: every loop job requires
  `CI_PIPELINE_SOURCE == "trigger"`, so a push can never start one. It is
  **not** provided by `[skip ci]` in commit messages — that marker was
  redundant for the loop while silently disabling the `check` job, which let
  37 of 40 consecutive commits reach the default branch unlinted and
  untested (issue #51). Do not reintroduce it "to be safe": the safety is
  elsewhere, and the marker only removes the quality gate.
  `bin/check-commit-msg` now rejects the marker in a commit message — in the
  `commit-msg` hook (the only point where the commit can still be refused) and
  over the push or pull-request range in `make check` (a partial backstop: a
  marked head commit produces no run to fail).
- **The loop's own commits meet the same bar**: boucle writes almost all of
  its own code, so a worker commit must pass `check` (shellcheck, shfmt,
  bats) exactly like a human's. A rule that exempts the agent from the gate
  the project is built on is not a shortcut, it is the gate not existing.
- **SHA-anchored verdict**: `reviewer` and `e2e` verdicts must include the
  SHA in raw hex, with no quotes, no whitespace, no angle brackets. Exact
  format: `<!-- boucle:verdict v=1 role=reviewer sha=abc123def456 -->`. The
  CI parser FAILS if the format is not respected to the letter.
- **Forge-native**: boucle lives in the forge. You must NEVER introduce a
  new frontend, a server, or a computer to keep running.

## 8. Known limitations (MVP)

- **GitLab + GitHub**: both forges are supported. GitLab remains the
  reference implementation; GitHub (GitHub Actions, `BOUCLE_FORGE=github`)
  is functional but less battle-tested.
- **Cloudflare Pages only**: other deployment targets are planned. However, `BOUCLE_REVIEW_MODE=screenshot` enables token-less visual review: the worker builds locally, serves via `python3 -m http.server`, captures screenshots of impacted pages, and the reviewer grades them via vision-model descriptions guided by acceptance criteria. No deploy command, no token — ideal for GitLab CE (no per-branch Pages).
- **codebase-memory-mcp hang in CI**: the MCP handshake can exceed the
  30-second runner window. `bin/jc` disables MCP servers in CI via
  `JCODE_RUN_MCP=0`; agents fall back to native `glob`/`grep`/`read` tools.
- **Steps exhausted before commit**: the worker can run out of steps before
  committing. CI applies an automatic safety-net commit before rebase to
  avoid losing work. Agents must avoid unstaged changes (binaries, local
  configs).
- **Verdict without SHA**: if the reviewer agent posts a verdict that does
  not match the SHA-anchored format, CI attempts a SHA-unanchored parsing
  fallback. This fallback is best-effort and must not be considered a
  guarantee.
- **No-op label writes**: the forge records a *Resource Label Event* on
  every PUT, even if the label is unchanged. All label-manipulation code
  must check the current state before writing, otherwise the event history
  explodes and can distort state machine transitions.
- **Posture advisories are advisory**: the baseline posture facts and the
  patch-status gate (#475) consume the Fleet snapshot and report to a human
  (one report issue, `bin/doctor --audit`, the setup checklist). They never
  block `ops-apply`, and an unreadable fact stays silent — advisory only on
  explicit bad evidence, never a guess.
- **Empty MR**: if the worker produces zero changes, CI detects
  `base_sha == head_sha` and re-triggers or escalates. The worker MUST
  produce at least one commit (even trivial) to pass this guard.
- **Full-page capture ceiling**: Moli caps decoded images at 128 MiB and
  the cap is NOT configurable. A full-page capture costs
  `width x height x 4 x dpr²` bytes, so at full resolution the ceiling is
  23 301 px of page height at 1440 and 86 037 px at 390. Over it,
  `bin/render-preview` retries at a reduced device scale factor (0.5 lifts
  the ceiling to 93 206 px at 1440) and records the factor in a
  `<png>.dpr` sidecar so the caption says the image is not pixel-exact.
  Tiling is NOT used: `moli fetch` has no `clip`, so each tile would cost
  a full page load.
- **`<video>` is not painted**: Moli does not pursue media playback, so a
  hero video reads as a flat background in the mockup a human approves.
  This is an ACCEPTED limit, not a defect: the renderer MUST NOT
  substitute the `poster` frame. `test/preview-check.bats` pins the
  accepted OUTCOME — a page covered by a `<video>` still captures — and
  states the prohibition where whoever next touches the renderer will
  read it. It deliberately does NOT assert that the video area is blank:
  that would pin Moli's painting rather than boucle's decision, and it
  would go red the day Moli legitimately starts painting a poster frame.
- **Webhook without work**: a webhook that does not produce a
  `.boucle-issue` file must NEVER consume a runner silently. The
  `dispatch` EXIT trap fails the job if no work is produced.

- **No automatic rollback (ops profile)**: `ops-apply` stops at the first
  failure but never rolls a host back on its own. A rollback runs only after
  a human reacts 👍 on the rollback offer, and only with the command the
  consumer declared (`ops_rollback_cmd`); a host that declares none is
  restored from its snapshot by a human. A snapshot is only ever *taken* and
  recorded — a restore verifies it only when the consumer runs the snapshot
  drill (`docs/schedules-example.md`).

## 9. See also

- [AGENTS.md](AGENTS.md) — Agent guide, mandatory principles. Lessons in LESSONS.yml
- [README.md](README.md) — Overview, getting started, usage
- [LOOP.md](LOOP.md) — Per-consumer configuration
- [.jcode/UPSTREAM-FIX-WORKFLOW.md](.jcode/UPSTREAM-FIX-WORKFLOW.md) — Upstream fix workflow
