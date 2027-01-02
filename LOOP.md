# LOOP — Boucle product reference

Configuration reference for the boucle autonomous dev loop: CI/CD
variables, deploy modes, review modes, gates, caps, doctor, notifications,
retry strategy, provider probe, prompt budget. This is the **product
documentation** — the same for every consumer, synced from the engine repo
via `bin/update` (SYNC_PATHS). A consumer configures its instance by setting
`BOUCLE_*` variables in the forge CI/CD UI; this file is the reference that
tells the operator what each variable does.

Read this file before touching the loop — it documents every option the
engine acts on.

## Purpose

Autonomous dev loop: turn a forge issue into a deployed product, with the
human in the loop at decision points (spec validation, MR approval).

## Cadence

- **Trigger:** webhook (primary); jobs chain to the next role via the trigger
  token. A webhook pipeline on GitLab is intake only: it holds the `dispatch`
  job and nothing else. When `dispatch` routes an issue to triage, it
  requests a `triage` role pipeline (`forge_triage_handoff`, #371), so an
  event that produces no work costs one job. On GitHub the workflow runs
  `triage` in the same run as `dispatch` and skips it when `dispatch` found
  nothing to triage.

## Human gates

- **Spec validation** — decided by the triage agent, which emits
  `Validation: author-required | autonomous` in its comment.
  `BOUCLE_SPEC_PROFILE` (default `strict`) is handed to the agent as its
  default policy; it is no longer applied to the agent's size judgment after
  the fact. Approval is the **issue author's**, by one of three signals (any
  one approves; all are restricted to the author):
  1. **Emoji reaction** (👍 ❤️ 🎉 🚀) on the triage spec comment — primary
     on GitLab, where `emoji` webhooks fire reliably. On GitHub, reactions
     on issue comments produce no webhook, so this signal is only detected
     by the doctor's periodic poll.
  2. **`boucle:approved` label** added to the issue — primary on GitHub,
     where `issues: labeled` fires a webhook that dispatch routes to the
     worker. Requires the author to have label-write access (mono-user and
     allow-listed users do; external contributors may not).
  3. **Magic word `approved`** as the first line of a reply on the issue
     (case-insensitive, standalone) — GitHub fallback, uses the
     `issue_comment: created` webhook. Any other reply is an amendment that
     re-triggers triage, never an approval.
  A 👍 from anyone else does not advance the loop, and they are told so.
  The doctor's orphan-recovery path applies the same restriction, or the
  gate would be bypassable by waiting for the next sweep. Both fail open on
  an unresolvable author: an API hiccup must not stall the loop. The label
  is consumed (stripped) by the next state transition (`set_boucle_label`
  strips all `boucle:*` labels).
- **MR approval** — always human-gated.
- **Amend-in-flight** — a human comment on an issue at `boucle:working`
  is a mid-implementation course correction. The dispatch re-triggers the
  worker (a secondary worker CI job) with the full issue note thread —
  including the new comment — injected via `BOUCLE_ISSUE_NOTES`, plus the
  prior `state.md` / `iterations.md`. The in-flight worker's commits are
  preserved on the branch; the amend-worker rebases onto them. The
  in-flight worker detects the queued amend (the label flipped from
  `boucle:working` to `boucle:todo`) and skips its terminal transition to
  `boucle:review` so it does not clobber the queued amend-worker. This
  reuses the existing secondary-worker pattern (the same one MR comments
  use at `boucle:review`); it adds no new security surface (same
  issue-author / maintainer amendment mechanism as `boucle:spec-review`
  and `boucle:human`). Concurrency is serialized by
  `resource_group: boucle-issue-$BOUCLE_ISSUE`. MR notes re-trigger the
  worker only on a **loop-owned** issue — one carrying a `boucle:` label:
  the `boucle/<iid>` branch prefix is a naming convention, not ownership,
  and the consumer charter mandates it for interactive harness MRs too,
  so a note on an unlabelled issue's MR is a no-op. See issue #2.
- **Comment on an escalated issue** — a human comment on an issue at
  `boucle:human` re-queues the worker ONLY when a worker run left a durable
  trace: an MR on `boucle/<iid>[-slug]` in any state, that remote branch, or
  a note carrying `<!-- boucle:state v=1 -->`. Without such a trace —
  triage's own pre-implementation escalation, or an author parking an
  unapproved spec at `boucle:human` — the comment re-triggers **triage**,
  so an unapproved spec is never implemented from a comment alone. There is
  no durable "spec approved" marker, so the absence of evidence routes to
  triage, never to the worker. Re-assigning the bot remains the
  unconditional re-queue. See issue #289.
- **Feedback at review / approval** — a human comment on the ISSUE at
  `boucle:review` or `boucle:approval` (the MR is under review, or waiting
  for the human's approval) is feedback or a change request. Dispatch
  relabels to `boucle:todo` and re-triggers the worker on the existing
  branch/MR, same as a comment at `boucle:human`. Re-assigning the bot at
  `boucle:approval` is the same take-it-back and also re-triggers the
  worker, not triage. Emoji awards and label churn never trigger work.
  Consumer #432: both signals were silently ignored before this branch.

## Do-Not-Disturb (DND)

DND is **opt-in** and OFF by default — an autonomous run must be
explicit, never time-based by default. When `BOUCLE_DND_ENABLED=true`,
the spec gate is auto-validated during the quiet window (default
22:00–07:00, configurable via
`BOUCLE_DND_START`/`BOUCLE_DND_END`/`BOUCLE_DND_TZ`). The loop runs
autonomously up to the MR without contacting the human. The skip is
transparent: triage posts an explanatory comment (active window + how
to disable) and applies the `boucle:dnd` flag label so the board shows
WHY the gate was skipped. MR approval stays human-gated.

For **per-issue** autonomy without DND, add the `boucle:autonomous`
label to the issue — the spec gate is skipped for that issue only.

## Caps

- **Iteration cap:** 3 worker runs per issue.
- **Diff-size cap (opt-in):** `BOUCLE_MAX_DIFF_LINES` changed lines per
  worker branch (`0` = disabled). An oversized branch is never reviewed: the
  issue returns to triage to be split. See §Diff-size limit.
- **Budget cap:** not set at MVP — token-cost logging deferred to post-MVP.

## Escalation

Escalate to a human when:

- iteration cap hit,
- acceptance criteria unclear,
- size:L,
- destructive change proposed.

## Out of bounds

- `.boucle/` state files must not be deleted by agents.

## Deploy targets & review modes

Boucle supports two deploy modes and two review modes, orthogonal and composable.

### Deploy modes (`BOUCLE_DEPLOY_MODE`)

| Mode | Behavior |
|------|----------|
| `self` (default) | Boucle runs `BOUCLE_DEPLOY_CMD` to deploy a preview (worker) and production (post-merge). URL is derived from deploy output via `BOUCLE_DEPLOY_URL_REGEX`, then falls back to `https://${BOUCLE_DEPLOY_PROJECT}.pages.dev`. |
| `external` | Boucle does NOT deploy. Post-merge waits for the consumer's own CI/CD on the merged commit (via `forge_commit_check_suites`), then hands `BOUCLE_LIVE_URL` to e2e. `BOUCLE_LIVE_URL` is required for **URL-mode** e2e; a consumer that publishes no site (an Ansible playbook, a backend service) sets `BOUCLE_E2E_COMMAND` instead and omits it — see [Non-static-site consumers](#non-static-site-consumers). |

### Deploy retry (transient provider failures)

`BOUCLE_DEPLOY_CMD` uploads the build to a remote API. One 5xx or one dropped
connection mid-batch used to redden the `deploy` job and strand production on
the previous build, while the provider's own message said *"Please try again"*
and the identical manual retry succeeded minutes later. `boucle_do_deploy`
therefore re-runs the command, bounded by BOTH an attempt count and a wall
clock:

| Variable | Default | Contract |
|----------|---------|----------|
| `BOUCLE_DEPLOY_ATTEMPTS` | `3` | Total attempts, not retries. Clamped to `1..4`; a non-numeric value falls back to the default with a `WARN`. `1` reproduces the historical single-shot behaviour. |
| `BOUCLE_DEPLOY_RETRY_DELAYS` | `20 60` | Seconds waited before each retry, consumed left to right; the last value repeats once the list is exhausted. Every entry MUST be an integer in `0..300`, else the whole list falls back to the default with a `WARN`. Set `0 0` in tests so the suite never really sleeps. |
| `BOUCLE_DEPLOY_RETRY_BUDGET` | `480` | Wall-clock ceiling in seconds for the retry ladder, measured from the first attempt. A retry starts only while `elapsed + wait < budget`; past it the job fails exactly like a single-shot deploy. Clamped to `3600`. |
| `BOUCLE_DEPLOY_ATTEMPT_TIMEOUT` | `0` (off) | Seconds a single deploy attempt may run before its watchdog kills it (rc `124`, retryable like any other no-URL failure). Clamped to `3600`. Off by default: a badly set ceiling would kill a slow-but-legitimate deploy. See [Deploy retry](#deploy-retry-transient-provider-failures). |
| `BOUCLE_POST_MERGE_MAX_RETRIES` | `3` | The doctor's post-merge re-chain cap. When the doctor would re-chain an issue at `boucle:merging` back to `post-merge` this many times (counted per issue in a marker note, updated in place), it escalates to `boucle:human` with a `deploy-failure` diagnostic instead of re-chaining forever. `0` disables the cap: the doctor re-chains indefinitely, the pre-#474 behaviour. |

```mermaid
flowchart TD
    A["attempt N: eval BOUCLE_DEPLOY_CMD"] --> B{"rc == 0 OR a URL was printed?"}
    B -- yes --> C["classify: OK, or WARN partial deploy"]
    B -- no --> D{"N < BOUCLE_DEPLOY_ATTEMPTS?"}
    D -- no --> E["FAIL: dump log, return 1"]
    D -- yes --> F{"elapsed + wait < BOUCLE_DEPLOY_RETRY_BUDGET?"}
    F -- no --> E
    F -- yes --> G["sleep wait"] --> A
```

**The retry gate is narrow on purpose: the command is re-run ONLY when the
attempt failed (`rc != 0`) AND emitted no URL.** A deploy that printed a URL
already published something — re-running it could publish a different tree — so
it is never retried and keeps the historical `WARN: partial deploy` path.
`rc == 0` with no URL keeps its existing meaning too. Each attempt's output is
URL-matched **separately**: grepping the accumulated log would let a later
attempt inherit an earlier one's URL and report a deploy that never published.
All attempts are concatenated into the single end-of-run log dump, so a retry
sequence reads as one trace.

**Budget the worst case.** `attempts × deploy duration + sum(delays)` MUST fit
the `deploy` job timeout (`10m` in the GitLab template), which ALSO covers the
build when `BOUCLE_DEPLOY_INLINE=true`. That is what
`BOUCLE_DEPLOY_RETRY_BUDGET` exists for: a retry started too late converts a red
deploy — log dumped, failure classified, doctor escalates — into a job killed by
the timeout, with no dump and no classification. A consumer whose nominal deploy
is slow MUST raise the job timeout in its root `.gitlab-ci.yml` shim (the
job-level `timeout:` cannot read a CI variable) and raise the budget with it.

**A hanging attempt is a different failure than a failing one.** An attempt that
never returns produces no `rc`, so the retry gate cannot fire: the job sits
until the runner kills it, with no log dump and no FAIL classification — and
some runners do not enforce the job-level `timeout:` at all (observed twice in
one evening: a deploy job still alive 27 min and 14 min past its 10 m ceiling,
during a *Partially Degraded Service* window; nominal duration, 199 s). When a
provider behaves this way, set `BOUCLE_DEPLOY_ATTEMPT_TIMEOUT` above the nominal
deploy duration: the ceiling converts the hang into rc `124` with no URL, which
the retry gate replays exactly like any other failed attempt. The attempt stays
a subshell of `boucle_do_deploy` — exported functions and the job-local `BRANCH`
survive, unlike under `timeout bash -c` — and it is watched by a foreground poll
loop (1 s cadence): polls are reaped the instant they exit, so nothing outlives
the attempt, and a healthy deploy ends within one poll, adding no latency. (A
detached watchdog sleeper was tried first and removed — killing its bash
orphans the `sleep` it sits in, and that orphan keeps the caller's capture
descriptors open.) Off by default: only a consumer that has observed hangs sets
it, and it MUST stay above the nominal deploy duration.

### Post-merge failure handling

When a deploy fails in the `post-merge` job (the job that runs after a merge to
perform the final deploy and chain to e2e), the loop now follows a consistent
**note-first, then label** pattern in all failure modes:

- **Self mode** (the loop performs the deploy itself via `boucle_do_deploy`):
  on failure, the job posts a note to the issue with the failure details
  (commit SHA, attempt count, last classification) and labels the issue
  `boucle:human`. If the note cannot be posted, the job exits non-zero and does
  **not** label — fail closed, the pipeline can retry.
- **External mode** (the loop polls the consumer's CI/CD for the deploy
  result): on timeout or suite failures, the job posts a note with the
  diagnostic and labels `boucle:human`. If the note cannot be posted, the job
  exits non-zero and does **not** label — fail closed, the pipeline can retry.
- **Doctor re-chain cap**: the doctor's `merging` scan re-chains a closed issue
  with a merged MR to `post-merge` for e2e verification. This re-chain is
  bounded by `BOUCLE_POST_MERGE_MAX_RETRIES` (default 3, `0` disables). The
  attempt count lives in a marker note `<!-- boucle:post-merge-retry v=1 n=<n>
  -->` (one note per issue, updated in place). When the cap is reached, the
  doctor escalates to `boucle:human` with a `deploy-failure` diagnostic instead
  of re-chaining forever.

All three paths share the same contract: **note first, then label**. A note that
cannot be posted means **no label** and a non-zero exit — the job retries instead
of muting the failure.

### Inline deploy (GitLab only)

By default on GitLab, `build-site` builds the site once and hands
`$BOUCLE_BUILD_OUTPUT` to `deploy` as a CI artifact. On a slow runner that
artifact upload+download can cost more than the build itself (observed: 40 min
on a consumer runner, Nov 2026). Set
`BOUCLE_DEPLOY_INLINE=true` to remove the transfer: `deploy` builds and
publishes in one job, and `build-site` is excluded from the pipeline.

- **GitLab only** — the GitHub workflow already builds inside `deploy`; the
  variable has no effect there.
- **Self mode with a deploy command** — inline applies when `deploy` runs
  (`BOUCLE_DEPLOY_MODE=self`, non-empty `BOUCLE_DEPLOY_CMD`). `external` mode
  still skips `deploy` entirely.
- **`gitlab-pages` is excluded from the optimisation** — the `pages` job needs
  `build-site`'s artifact non-optionally, so with
  `BOUCLE_DEPLOY_PROVIDER=gitlab-pages` the inline guard does not apply and
  `build-site` keeps running. In that pipeline `deploy` still runs as the
  usual no-op (empty `BOUCLE_DEPLOY_CMD`).
- **Timeout** — `deploy` has a 10 min default. A build slow enough to make the
  artifact transfer painful may also exceed it: override `deploy: timeout:` in
  the root shim when the build legitimately takes longer.
- **Stale output** — on a fresh CI checkout `$BOUCLE_BUILD_OUTPUT` is absent,
  so `deploy` builds. If a non-empty tree is already present, boucle deploys it
  as-is and logs a warning rather than deleting it (`public/` may be a source
  `publicDir` on some consumers).

### GitLab Pages declarative mode (`BOUCLE_DEPLOY_PROVIDER=gitlab-pages`)

Opt-in token-less deploy path: set `BOUCLE_DEPLOY_PROVIDER=gitlab-pages` and
leave `BOUCLE_DEPLOY_CMD` **empty** (a project variable with an empty value
overrides the YAML default). The forge's own `pages` job builds
`$BOUCLE_BUILD_OUTPUT` and serves it at `$CI_PAGES_URL` — no deploy command.

The site URL **is displayed** in the MR description (`Site (GitLab Pages):
$CI_PAGES_URL`) so the MR does not look like a broken duplicate — even though
the mechanics differ from Cloudflare Pages (no per-branch previews: branch
previews would need GitLab **parallel deployments** (`pages.path_prefix`,
GitLab ≥ 17.9), a **Premium** feature that CE instances ignore *silently* —
a prefixed job publishes at the ROOT and clobbers production; verified
empirically on a CE instance, 2026-08).

The loop adapts automatically to an empty `BOUCLE_DEPLOY_CMD`:

- **Worker** — skips the preview deploy (no `FAIL: no preview URL`); when
  `BOUCLE_REVIEW_MODE=preview` (the default), screenshot mode is
  **auto-activated** — the worker builds the site, serves it locally
  (`python3 -m http.server`), captures screenshots of impacted pages, and
  uploads them as MR attachments. The MR description carries
  `Site (GitLab Pages): $CI_PAGES_URL` plus the embedded screenshots.
  When `BOUCLE_REVIEW_MODE=diff`, the MR description carries the site URL
  with `reviewed via diff` and no screenshots are captured.
- **Reviewer** — in screenshot mode (auto or explicit), grades the
  screenshots via `bin/describe-images --criteria` (vision model answers
  each acceptance criterion MET/NOT MET/UNCLEAR). In `diff` mode, falls
  back to code review of the MR diff + check suites.
- **Deploy job** — skips cleanly (`deploy: BOUCLE_DEPLOY_CMD is empty`).
- **Post-merge/e2e** — resolves the live URL to `$CI_PAGES_URL` instead of
  the `pages.dev` fallback (which would point at a nonexistent Cloudflare
  project).

An empty `BOUCLE_DEPLOY_CMD` must NEVER fail a job — it is a valid,
complete loop, not a misconfiguration.

### GitHub Pages declarative mode (`BOUCLE_DEPLOY_PROVIDER=github-pages`)

Token-less deploy path for GitHub consumers: set `BOUCLE_DEPLOY_PROVIDER=github-pages`
and leave `BOUCLE_DEPLOY_CMD` **empty** (an empty repo variable overrides the
workflow default). The worker pushes `$BOUCLE_BUILD_OUTPUT` to the `gh-pages`
branch using the bot PAT (`BOUCLE_TOKEN`, which already has `contents: write` —
**no `CLOUDFLARE_API_TOKEN` needed**), and the post-merge deploy re-pushes the
merged build. The site is served at `https://<owner>.github.io/<repo>/`
(see `boucle_github_pages_url`).

The loop adapts automatically:

- **Worker** — when `BOUCLE_REVIEW_MODE=preview` (the default), screenshot
  mode is **auto-activated**: the worker builds the site, serves it locally,
  captures screenshots of impacted pages, and uploads them as MR attachments.
  Production (`gh-pages`) is **NOT overwritten during review** — the
  post-merge deploy pushes the merged build. When `BOUCLE_REVIEW_MODE=diff`,
  the worker pushes the build to `gh-pages` and the MR description carries
  `Site (github-pages): <url> — reviewed via diff`. A change with no front
  impact ([front-impact gate](#front-impact-gate-boucle_front_paths-boucle_nonfront_paths))
  skips the push and carries the `Preview: none` line instead.
- **Reviewer** — in screenshot mode (auto or explicit), grades the
  screenshots via `bin/describe-images --criteria`. In `diff` mode, falls
  back to code review of the MR diff + check suites.
- **Deploy job** — re-pushes the merged build to `gh-pages` (keeps
  production in sync) and chains e2e with `BOUCLE_LIVE_URL` set to the
  canonical site URL.
- **Post-merge/e2e** — resolves the live URL to `boucle_github_pages_url`
  instead of the `pages.dev` fallback.

The consumer's GitHub Pages must be configured to serve from the `gh-pages`
branch (Settings → Pages → Source: Deploy from a branch → `gh-pages` / root).


### Review modes (`BOUCLE_REVIEW_MODE`)

| Mode | Behavior |
|------|----------|
| `preview` (default) | Worker deploys a preview when the change may touch the front ([front-impact gate](#front-impact-gate-boucle_front_paths-boucle_nonfront_paths)), reviewer tests against `BOUCLE_PREVIEW_URL` extracted from MR description via `BOUCLE_DEPLOY_URL_REGEX`. SHA-anchored freshness assertion. **Auto-fallback:** when the deploy provider has no per-branch preview (`github-pages`, `gitlab-pages`), screenshot mode is auto-activated — the worker captures screenshots locally (no production clobber) and the reviewer grades from those screenshots. A screenshot failure degrades to diff review. |
| `diff` | Worker skips preview deploy. Reviewer runs code-review mode: fetches PR diff via `forge_mr_diff`, waits for PR check suites via `forge_mr_check_suites` (bounded by `BOUCLE_REVIEW_CHECKS_WAIT`, default 900s), plus instructed-content fidelity checks. Verdict stays SHA-anchored. Raster images **added or modified by the PR itself** (`.png .jpg .jpeg .gif .webp .avif .bmp`, SVG excluded — text/XML) are extracted from the MR head (`git show "$MR_HEAD:<path>"`) into `.boucle-state/$ISSUE/repo-images/` and described by the vision model like any attachment, so the text-only reviewer never needs to Read a binary image (observed on a consumer: a reviewer Read `public/og-image.png` and the run 400'd). Caps: 8 images, 8 MB each; skips are logged. Fail-open: any git error yields an empty set — the review proceeds. |
| `screenshot` | Worker builds the site, serves it locally (`python3 -m http.server` — zero dependencies), captures screenshots of impacted pages via a browser (reusing `bin/render-preview` with HTTP URL support), uploads them as MR attachments. Reviewer receives the screenshots as text descriptions via `bin/describe-images --criteria` — the vision model answers each acceptance criterion (MET/NOT MET/UNCLEAR) from `state.md`, and the reviewer grades against those text descriptions. No deploy command, no token, no CDN propagation wait. Ideal for GitLab CE (no per-branch Pages) or any token-less setup where visual review still matters. Fail-open: a screenshot failure degrades to diff review, never blocks the loop. |

### Front-impact gate (`BOUCLE_FRONT_PATHS`, `BOUCLE_NONFRONT_PATHS`)

A preview is published only when the change may touch the front. The verdict
is a rule over the changed paths — no agent judges it — so the worker and
`bin/boucle front-impact` (an interactive harness, see
[SKILL.md](SKILL.md) §8) give the same answer for the same diff
(`boucle_front_impact` in `lib/boucle.sh`).

The changed paths are the three-dot diff against the default branch with
rename detection off (both sides of a rename count), plus the uncommitted
modifications and the untracked files. Each path is one of three kinds:

| Kind | A path is… | Effect |
|------|-----------|--------|
| front | matched by a `BOUCLE_FRONT_PATHS` glob, whatever the other lists say | A front impact is **proven**: preview URL or screenshots. |
| non-front | matched by a `BOUCLE_NONFRONT_PATHS` glob or a built-in default | No front impact once every changed path is non-front. |
| unknown | anything else | **Undetermined**: the preview stays. |

| Verdict | When | What the loop does |
|---------|------|--------------------|
| `yes` | a changed path is front | Deploys the preview or captures the screenshots; the MR description carries it. |
| `none` | every changed path is non-front, or `BOUCLE_PROFILE=infra` | No preview deploy, no screenshot. The MR description carries `Preview: none — no front-end impact: … Reviewed via diff.` followed by the marker `<!-- boucle:front-impact v=1 result=none -->`; the reviewer grades the MR diff. |
| `undetermined` | a path is unknown, no file changed, or git could not list the paths | Same as `yes`. A preview that may be useless is never traded for a preview that is missing. |

```mermaid
flowchart TD
    A["Changed paths of the MR"] --> B{"BOUCLE_PROFILE=infra?"}
    B -- yes --> N["none — no preview, diff review"]
    B -- no --> C{"A path matches BOUCLE_FRONT_PATHS?"}
    C -- yes --> Y["yes — preview URL or screenshots"]
    C -- no --> D{"Every path matches BOUCLE_NONFRONT_PATHS or a built-in default?"}
    D -- yes --> N
    D -- no --> U["undetermined — preview kept"]
```

**Glob grammar** (both variables hold space-separated globs): `*` matches
inside one path segment, `**` across segments, `?` one character. A glob
matches the whole path from the repository root — `*.md` is a root-level file,
`src/**` everything under `src/`, `**` every path. Every other character is
literal.

**Built-in non-front defaults** are the paths the usual site generators do not
build from; `BOUCLE_FRONT_NONFRONT_BUILTIN` in `lib/boucle.sh` is the list of
record:

- root-level repository files: `*.md`, `LICENSE*`, `NOTICE*`, `.gitignore`,
  `.editorconfig`, `.pre-commit-config.yaml`…;
- forge and CI configuration: `.gitlab-ci.yml`, `.github/**`, `.circleci/**`,
  `renovate.json`…;
- agent and engine tooling: `.boucle/**`, `.jcode/**`, `.claude/**`,
  `.cursor/**`…;
- tests: `test/**`, `tests/**`, `spec/**`, `cypress/**`, `playwright/**`, and
  `**/*.test.*`, `**/*.spec.*` at any depth.

Some generators read pages from the repository root: Jekyll (`_config.yml`,
`_config.yaml`, `_config.toml`), Eleventy (`.eleventy.js`, `eleventy.config.*`,
or `@11ty/eleventy` in `package.json`), VitePress (`.vitepress/`) and Quarto
(`_quarto.yml`). When one of these files exists, `*.md` leaves the defaults.
`docs/**` and component stories (`*.stories.*`) are not defaults: on a
documentation site or a Storybook they are the content.

**Declare what the defaults cannot know.**

- Your own non-site code — `BOUCLE_NONFRONT_PATHS="scripts/** supabase/**"`.
  A path in neither list is unknown and keeps its preview, so an undeclared
  build input never loses its review.
- A path a default gets wrong for your site — `BOUCLE_FRONT_PATHS="docs/**"`
  on a documentation site. A file that feeds the build but lives among scripts
  belongs here too: on a consumer whose build runs `scripts/generate-*.mjs`,
  `BOUCLE_FRONT_PATHS="scripts/generate-*"` keeps those changes front while
  `BOUCLE_NONFRONT_PATHS="scripts/**"` covers the rest.
- `BOUCLE_FRONT_PATHS="**"` restores a preview for every change.

`bin/boucle front-impact` reads the three inputs from the environment first,
then from the project's CI variables, then from the top-level `variables:`
block of the root `.gitlab-ci.yml`. An absent source is skipped. In
`.gitlab-ci.yml`, write each value as a one-line string without a `$VAR`
reference: the command answers `undetermined` for a form it cannot read. The
CI variables need a forge login allowed to read them (Maintainer on GitLab);
without it the command judges on the other two sources, and prints the inputs
it used on stderr.

### Per-provider URL regex defaults

| Provider | `BOUCLE_DEPLOY_URL_REGEX` default |
|----------|-----------------------------------|
| Cloudflare Pages | `https://[a-z0-9.-]+\.pages\.dev` |
| GitHub Pages | `https://[a-z0-9-]+\.github\.io(?:/[\w-]+)?` |
| GitLab Pages | Prefer `$CI_PAGES_URL` (predefined); fallback regex: `https://[a-z0-9-]+\.[a-z0-9-]+\.gitlab\.io(?:/[\w-]+)*` |

GitLab Pages unique-domain mode uses random 6-char IDs — use `BOUCLE_LIVE_URL` or `$CI_PAGES_URL` instead of regex.

## Non-static-site consumers

Boucle's defaults are biased toward static sites (`npm run build` → `public/` →
`wrangler pages deploy`). A repo that is NOT a static website — a Docker-compose
backend, an Ansible playbook repo, a CLI tool — MUST configure the escape
hatches below or the loop will try to deploy a nonexistent site. The modes are
orthogonal and composable (see [Deploy targets & review modes](#deploy-targets--review-modes)).

For any non-static-site repo, set:

- `BOUCLE_DEPLOY_MODE=external` — boucle MUST NOT deploy; the consumer's own CI
  deploys (or nothing deploys at all). **REQUIRED for a repo that publishes
  nothing**: `external` is the only setting that states "boucle does not
  deploy" independently of `BOUCLE_DEPLOY_CMD`.
- `BOUCLE_REVIEW_MODE=diff` — there is no preview URL per MR, so the reviewer
  MUST review the MR diff + check suites instead of a deployed preview.
- `BOUCLE_BUILD_CMD` — the consumer's build/verify command, or empty when the
  consumer's CI builds.

A repo that publishes nothing MUST set `BOUCLE_DEPLOY_MODE=external`. Relying on
the default `self` plus an empty `BOUCLE_DEPLOY_CMD` only *happens* to work,
because `deploy`, `build-site` and `pages` share one set of exclusion rules —
identical apart from `build-site`'s inline-deploy guard, with `deploy`'s
`needs: build-site` declared `optional: true`. `test/ci-needs-dag.bats` pins both
properties. When that symmetry did not hold, this exact configuration — `self`
(default), empty `BOUCLE_DEPLOY_CMD`, no `BOUCLE_DEPLOY_PROVIDER` — produced an
**invalid DAG**: the push rule included `deploy` while the "no publisher" rule
excluded `build-site`, and `deploy`'s then-non-optional `needs: build-site`
referenced a job absent from the pipeline. GitLab created the pipeline and
failed it immediately — 0 job, `created_at == finished_at`, `started_at: null`
— on every push to the default branch.

```mermaid
flowchart TD
    P[push to default branch] --> E{BOUCLE_DEPLOY_MODE=external?}
    E -- yes --> N[build-site, deploy, pages all excluded<br/>valid, quiet pipeline]
    E -- no --> Q{BOUCLE_DEPLOY_CMD empty AND<br/>BOUCLE_DEPLOY_PROVIDER is not gitlab-pages?}
    Q -- yes --> N
    Q -- no --> I{BOUCLE_DEPLOY_INLINE=true AND<br/>BOUCLE_DEPLOY_PROVIDER is not gitlab-pages?}
    I -- yes --> D[deploy builds + publishes in one job<br/>build-site and pages excluded<br/>valid DAG]
    I -- no --> R[build-site builds once<br/>its publisher, deploy or pages, included<br/>valid DAG]
```

The general rule: a `needs:` edge MUST NOT survive its upstream job. Any job
with a **non-optional** `needs` MUST co-exclude with the job it needs
(exclusion set of the downstream job ⊇ exclusion set of the upstream job).

### Functional navigation checks (`BOUCLE_REVIEW_COMMAND`)

The reviewer's default verification is `curl` + `grep` against the preview,
which cannot click, fill a field, or see anything JavaScript renders.
`BOUCLE_REVIEW_COMMAND` is the reviewer-side analog of `BOUCLE_E2E_COMMAND`:
a consumer-supplied command run against the deployed preview **before** the
agent is invoked. Its output is injected into the agent's prompt as evidence
(alongside `BOUCLE_MR_CHECKS`), never as work the agent redoes.

Two properties are deliberate:

- **Fail-open on the stage** — a crashing or missing check command never
  blocks the loop. The stage always exits 0.
- **Fail-closed on the verdict** — the command's exit code reaches the agent,
  which MUST turn every `NAV: FAIL` line into a blocking `🔴` criterion. A
  `TIMEOUT`, or a run where no assertion executed, is UNCERTAIN — never PASS.

| Variable | Default | Purpose |
|----------|---------|---------|
| `BOUCLE_REVIEW_COMMAND` | *(empty)* | Consumer-supplied functional check, run with `$BASE` = `BOUCLE_PREVIEW_URL`. Empty = no functional checks (reviewer behaves as before). Skipped with a log line when no preview URL exists. |
| `BOUCLE_REVIEW_COMMAND_TIMEOUT` | `600` | Max seconds the command may run. Exceeding it kills the command and reports `TIMEOUT` (exit `124`). |
| `BOUCLE_MOLI` | *(empty)* | Explicit path to the Moli binary, bypassing PATH discovery. Used by the test suite to inject a stub; a consumer rarely needs it. The capability probe still runs — an override pointing at a Moli older than 1.1.29 is rejected, because `fetch --viewport` is what the renderer is built on. |
| `BOUCLE_MOLI_VERSION` | `1.1.36` | Release downloaded when no binary is on PATH and none is cached. MUST match `ARG MOLI_VERSION` in `docker/Dockerfile.agents`; `test/runner-toolchain.bats` fails on drift. |
| `BOUCLE_MOLI_CACHE` | `/tmp/boucle-moli` | Where a downloaded binary is cached for the rest of the job. |
| `BOUCLE_MOLI_DOWNLOAD` | `true` | `false` forbids the download fallback — the lane then reports "moli unavailable" instead of reaching the network. |
| `BOUCLE_NAV_PORT_BASE` | `9400` | Base port for the `moli serve` started by `bin/nav-run`. The actual port is derived from the PID inside a 500-port window and retried on collision, so concurrent issues on one shell executor never share a browser. |
| `BOUCLE_NAV_READY_PROBES` | `40` | Max readiness probes before `bin/nav-run` gives up on `moli serve`. |
| `BOUCLE_NAV_SPEC_DIR` | `tests/nav` | Directory holding the consumer's navigation specs, relative to the consumer root. Missing directory = `NAV: no spec directory … — nothing to run`, exit `0`. |
| `BOUCLE_FERRIDRIVER` | *(empty)* | Explicit path to the ferridriver binary, bypassing PATH discovery. The capability probe still runs — a ferridriver without `test --connect` is rejected, because connecting to `moli serve` is what the runner is built on. |
| `BOUCLE_FERRIDRIVER_VERSION` | `0.9.0` | Release downloaded when no binary is on PATH and none is cached. MUST match `ARG FERRIDRIVER_VERSION` in `docker/Dockerfile.agents`; `test/runner-toolchain.bats` fails on drift. |
| `BOUCLE_FERRIDRIVER_SHA256` | *(digest of 0.9.0)* | Expected SHA-256 of the downloaded archive. MUST match `ARG FERRIDRIVER_SHA256` in the Dockerfile; the digest is what stops a swapped release from running. |
| `BOUCLE_FERRIDRIVER_CACHE` | `/tmp/boucle-ferridriver` | Where a downloaded binary is cached for the rest of the job. |
| `BOUCLE_FERRIDRIVER_DOWNLOAD` | `true` | `false` forbids the download fallback — the lane then reports "ferridriver unavailable" instead of reaching the network. |
| `BOUCLE_EXPLORE_MAX_SNAPSHOTS` | `8` | Maximum number of `snapshot` calls per exploring issue. Over budget the role stops and reports partial results. |
| `BOUCLE_EXPLORE_MAX_GROUNDING_BYTES` | `131072` | Maximum total grounding payload in bytes; when unset it is derived from the snapshot budget and a per-snapshot byte cap (`16384`). |

The navigation specs themselves live in the consumer repo under `tests/nav/`
(`BOUCLE_NAV_SPEC_DIR`) and are written by the **worker**, in the same MR as the
feature — it already knows the selectors it just wrote, so nothing has to
explore the site. They are ordinary Playwright-shaped TypeScript, executed by
**ferridriver** — a static `musl` binary, so no Node and no browser download —
over the CDP endpoint `moli serve` exposes. `bin/nav-run` is the runner:

```ts
import { test, expect } from '@ferridriver/test'

test("La page contact s'ouvre", async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 })
  await page.goto('/contact')
  await expect(page.locator('form[name=contact]')).toBeVisible()
  await page.getByLabel('Email').fill('test@example.com')
  await page.getByRole('button', { name: 'Envoyer' }).click()
  await expect(page.locator('.confirmation')).toBeVisible()
})
```

```
BOUCLE_REVIEW_COMMAND="$BOUCLE_HOME/bin/nav-run"
```

`bin/nav-run` forwards every argument it receives to `ferridriver test`
unchanged, after its own fixed options, so a consumer can narrow a run without
editing the runner — `ferridriver test --help` lists the accepted options. One
acceptance criterion, one `expect`, the criterion's text as the test title — the
reviewer builds its verdict checklist from those titles. The
same command runs again post-merge through `BOUCLE_E2E_COMMAND`; only `$BASE`
changes.

**How `$BASE` reaches a spec.** Measured on ferridriver 0.9.0: inside the test
runtime `process.env` is `undefined`, and `${BASE}` is not substituted in the
config file either — a spec CANNOT read `$BASE` directly. The path that works
is `[test.use] baseURL` plus relative `page.goto('/…')`, which is also how
Playwright's own corpus is written. `bin/nav-run` writes that key into a
throwaway overlay under `$TMPDIR` and passes it with `--config`. The overlay
MERGES with the consumer's own `ferridriver.toml` rather than replacing it, so
the consumer keeps full ownership of its config (`testMatch` survives) and
the overlay never writes into the repo it is testing. On a **failing** run
ferridriver itself leaves a `test-results/` directory (the screenshot and the
error context of each failing test) at the consumer root, so a consumer MUST
ignore `test-results/` in its `.gitignore`, exactly as it would for Playwright.

**Why an assertion library rather than driving the browser directly:**
element-state endpoints are **queries, not assertions**, and that is a property
of the protocol rather than of one client. Under WebDriver,
`GET element/<display:none>/displayed` answers `{"value": false}` with
**HTTP 200**; only an absent element is an error. A parcours built on "did the
call succeed" therefore reports PASS on a broken UI. `expect(locator)`
compares the value to the expected state and **auto-waits** for it, which is
what keeps a spec stable without a fixed sleep.

**Known gap, stated on purpose.** ferridriver fails when no spec file matches
(`Error: No tests found`, exit `1`), and `bin/nav-run` adds `--forbid-only` so
a spec left as `test.only` cannot hide the rest of the suite. But a `test()`
whose body asserts nothing passes with exit `0`. Nothing enforces the rule
"assert the change, not the page" — the worker prompt states it. The old
`bin/nav-assert` closed that hole with an assertion counter; closing it here
needs one inside the runner and is not done.

The spec **dialect** is Playwright's, and that is where the substitution ends.
Measured on 2026-12-30 with Playwright 1.66.1 against the `moli serve` that
`bin/nav-run` starts (1.1.36):

- An unedited spec does **not** load under `playwright test`: `@ferridriver/test`
  is resolved inside the ferridriver binary and is not an npm package, so the
  runner reports `No tests found` and exits `1`.
- With that import aliased to `@playwright/test` in `package.json`, the same
  file loads, but the runner's own CDP connection to Moli fails
  (`browserType.connect: Cannot find object to "undefined"`).
- The `playwright-core` **library** does work against the same WebSocket:
  `chromium.connectOverCDP(ws)`, then `goto`, `getByLabel`, `getByRole` and a
  `locator` waiting for visibility all passed — after a connection that took
  more than three minutes to return while the machine ran the test suite.

A consumer that already has Node therefore drives `moli serve` with the
library, never with `playwright test`; it MUST NOT point
`BOUCLE_REVIEW_COMMAND` at Playwright. Playwright is not an engine dependency:
it stays where the consumer already has it.

Unlike `bin/render-preview`, which spawns one short-lived `moli fetch` per
viewport and holds nothing, a navigation run keeps ONE session across every
assertion, so this path does run a server: unique port, readiness probe, server
kill in the `EXIT` trap. `moli serve` runs with `--realtime` AND `--resource`;
both are load-bearing and neither is a tuning knob. Without `--realtime`, a
viewport change after load leaves computed styles stale (a 3-column grid still
reports as 1 column) and an off-screen element is "not interactable". Without
`--resource`, Moli marks image resources `PolicySkipped` and completes them
locally as successful, so an `<img>` reports `complete: true` with
`naturalWidth: 0` and EVERY layout that depends on one collapses with no error
(moli#2080). `bin/check-shell` rejects any Moli invocation in this repository
missing that flag (lesson #129) — the failure is silent, so it needs a command,
not a rule.

### Explorer role (MCP browser grounding)

The worker writes selectors from memory today; issue #460 reverses that prohibition. The exploring role grounds them against the live site through the MCP browser: **connect → navigate → snapshot → run_script**, in that order and only in that order.

- **connect** opens the browser session to `moli serve` (the same lane `bin/nav-run` starts).
- **navigate** loads the target page; its return value is one grounding snapshot.
- **snapshot** is the grounding call: one per navigation plus one on demand after a state change the agent declares (default cap `BOUCLE_EXPLORE_MAX_SNAPSHOTS`).
- **run_script** executes arbitrary JS in the page context to read geometry, roles, computed styles — never to mutate.

**Transcribe by accumulation.** Every successful `run_script` source is appended verbatim to the candidate spec, in order, so the spec is the transcript and the transcript is the spec. Nothing is summarized, paraphrased or re-ordered.

**Cap the grounding budget.** `BOUCLE_EXPLORE_MAX_SNAPSHOTS` (default 8) caps `snapshot` calls per issue; over budget the role stops, reports partial results and escalates rather than silently continuing. The total grounding payload is capped at `BOUCLE_EXPLORE_MAX_GROUNDING_BYTES` (default 131072, derived from the snapshot budget when unset).

**Differential gate.** Before claiming done, the role replays the candidate spec against the merge base and the head:
- passes base → reject (the change was already covered; the spec is noise);
- fails base but passes head → accept;
- advisory when the base cannot be rebuilt (non-rebuildable base), never a block.

Healer stays off: no self-healing, no retry on flake.

### Build gate (`BOUCLE_BUILD_CMD`)

The worker runs `BOUCLE_BUILD_CMD` after the front-impact gate and before the
preview/deploy steps. A non-zero exit re-triggers the worker with the log tail
in `.boucle-state/<issue>/build-feedback.md`; at `BOUCLE_MAX_ITERATIONS` it
escalates to `boucle:human` with a `build-fail` health row. An empty value
skips the gate — the setting for a repo whose own CI builds. `build-site` and
inline deploy run the same command to produce `BOUCLE_BUILD_OUTPUT`.

The command is evaluated **verbatim** on the runner and MUST install what it
needs: nothing installs dependencies for it, and the job may land on a fresh
runner.

The default, `boucle-build` (`bin/boucle-build`), installs the dependency tree
only when the one on disk cannot be trusted:

| Reuses `node_modules` when | Reinstalls when |
| --- | --- |
| `node_modules/.boucle-build-stamp` holds `<sha256 of package-lock.json> <Node major>` | that file is absent or records another hash or major |
| no file under `node_modules` is newer than the stamp | anything was written into the tree after the install |

A reuse still runs `npm run build`; a reinstall runs `npm ci` first and writes
the stamp only after the install succeeded. The mtime guard is what keeps the
gate honest — an undeclared `npm install --no-save` or a hand patch forces a
reinstall, so the gate never builds on a tree the lockfile does not describe.
Without a `package-lock.json` the helper is `npm ci && npm run build`, the
previous default. On a runner that keeps its workspace between jobs (docker,
shell) one install therefore serves every iteration; the worker job excludes
`node_modules` from `git clean` (`GIT_CLEAN_FLAGS: -ffdx -e node_modules`) and
deliberately does NOT declare it as a cache path — no archive traffic, and a
runner that discards its workspace installs every time, as before.

A custom command is unaffected: set `BOUCLE_BUILD_CMD` to any self-sufficient
command (`make build`, `pytest -m unit`, ...).

### Deterministic gate (`BOUCLE_GATE_COMMAND`)

`BOUCLE_REVIEW_COMMAND` produces evidence that the reviewer agent still
grades. The deterministic gate is the opposite: a consumer-supplied command
whose **exit code is the verdict**. No agent reads its output — a non-zero
exit or a timeout blocks before any paid work (image descriptions, the
reviewer agent) is spent.

| Variable | Default | Purpose |
|----------|---------|---------|
| `BOUCLE_GATE_COMMAND` | *(empty)* | Consumer-supplied gate command. Exit `0` = PASS; any other exit, or a timeout, blocks. Empty = no gate, reviewer behaviour unchanged. Runs at the MR head and MUST install its own dependencies (e.g. `npm ci && npm test`). |
| `BOUCLE_GATE_COMMAND_TIMEOUT` | `900` | Max seconds the command may run. Exceeding it kills the command and blocks (`TIMEOUT`, exit `124`) — never a pass. |

The gate runs fail-closed. The reviewer workspace is checked out on the
default branch, so CI first fetches the MR head and moves the workspace there
(`refs/merge-requests/<iid>/head` on GitLab, `refs/pull/<iid>/head` on
GitHub); a head that cannot be reached escalates immediately as
`gate-unavailable` (side `harness`) — a gate that cannot run never passes.
An exit `127` (command not found, or its dependencies missing) is treated the
same way: an environment problem escalates immediately instead of burning
worker iterations on a gate that cannot change outcome.

- **PASS (exit `0`)** — a SHA-anchored note is posted on the issue and the
  reviewer prompt carries the result as established fact
  (`BOUCLE_GATE_EVIDENCE`). The reviewer does NOT re-run the command; it
  covers only what the command cannot check.
- **FAIL / TIMEOUT** — the reviewer agent is NOT invoked and no reviewer
  verdict is posted. The outcome is posted on the issue as a SHA-anchored
  machine note (`<!-- boucle:gate v=1 status=fail|timeout exit=N sha=<short-sha> -->`)
  carrying the last 4 KB of output. The block consumes an iteration: the
  issue is re-labelled for the worker, whose next prompt carries the note
  (`BOUCLE_GATE_FEEDBACK`). At `BOUCLE_MAX_ITERATIONS` the issue escalates to
  `boucle:human` with a structured diagnostic (`gate-failure` — side `model`;
  `gate-timeout` — side `unknown`).

**A gated review is not the ungated review plus a fact.** With
`BOUCLE_GATE_EVIDENCE` set, `build_prompt` REPLACES the instruction to test
the deployed preview wholesale with the instruction to grade ONLY what the
gate cannot check, each criterion at its primary source (the deployed
preview for what the human sees, the MR diff and screenshots for the rest),
and never to fetch a page to reproduce a gate check. What the gate cannot
check is unchanged and still graded: conformance to the spec as amended by
human comments, must-haves, non-goals, doc conformance and completeness,
lessons validation, scope discipline, readability, and the
insufficient-spec abstention. The reviewer MUST NOT re-run the gate command,
MUST NOT fail a criterion on the gate's behalf (the gate is not an acceptance
criterion and never appears in the checklist), and MUST NOT pass a verdict on
the gate alone — a missing must-have, an unaddressed human amendment or a
violated non-goal is still a FAIL. The agent file
(`.jcode/agents/reviewer.md`) states the same two modes: its preview-testing
step and `curl` recipes are for the ungated review; in a gated review they
run only for a criterion the gate cannot check. Without
`BOUCLE_GATE_EVIDENCE` the reviewer prompt is byte-for-byte the ungated one.

**The diff-size result rides the gate.** When `BOUCLE_MAX_DIFF_LINES` is
enabled, a gate PASS measures the diff with the worker gate's own yardstick
(`bin/diff-size`, on the head the gate just checked out) and the reviewer
prompt carries the measure as a second established fact
(`BOUCLE_DIFF_SIZE_EVIDENCE` — the count and the configured limit; whether
the diff is within the limit was decided by the worker stage under the
effective limit, which this stage does not re-derive). The reviewer MUST NOT
re-derive the line count and MUST NOT turn the size of the diff into a
criterion. An ungated review is delivered no diff-size fact: nothing is
checked out for it and its prompt stays unchanged — the limit still stops an
oversized diff before review. A measurement problem (git failure, malformed
limit) yields no fact and never blocks or reshapes a review.

```mermaid
flowchart TD
    A[Reviewer stage] --> B{BOUCLE_GATE_COMMAND set?}
    B -- no --> Z[Reviewer runs unchanged]
    B -- yes --> C[Checkout MR head]
    C --> D{head reachable?}
    D -- no --> H[boucle:human — gate-unavailable]
    D -- yes --> E[Run gate command]
    E --> F{GATE_STATUS}
    F -- PASS --> G[Post pass note<br/>reviewer runs gated — grades only what the gate cannot check]
    G --> G2{diff-size limit enabled?}
    G2 -- yes --> G3[Measure the diff<br/>hand the count as a second fact]
    G2 -- no --> M[Reviewer prompt carries the gate fact only]
    G3 --> M
    F -- FAIL or TIMEOUT --> I[Post block note with log tail]
    I --> J{"iteration < MAX?"}
    J -- yes --> K[Re-trigger worker with BOUCLE_GATE_FEEDBACK]
    J -- no --> L[boucle:human — gate-failure or gate-timeout]
```

#### Recipes: what to put in the gate

The gate is where a consumer's **security stage** lives. boucle ships no
scanner and names none: a scanner is a command, and the gate already runs a
command at the MR head before any paid agent work. Pick what the project
needs:

| Concern | Command |
|---------|---------|
| Dependency advisories | `npm audit --audit-level=high` · `pip-audit --strict` · `cargo audit --deny warnings` |
| Secrets in the diff | `gitleaks detect --no-banner --redact` |
| Filesystem / image CVEs | `trivy fs --exit-code 1 --severity HIGH,CRITICAL .` |
| Tests + types + lint | `npm ci && npm test && npm run typecheck` |

A gate is **one** command, so compose with `&&` (every part must pass) or
point at a script the repository owns — `./ci/gate.sh` — and keep the
composition under review like any other code. A script is the better default:
the command string lives in a CI variable, a script lives in the diff.

Two properties make a command a good gate: it is **deterministic** (the same
head yields the same exit code) and it is **actionable** (its output tells the
worker what to change). A command that is neither belongs in the reviewer's
evidence (`BOUCLE_REVIEW_COMMAND`), not in the gate.

**The advisory trap.** A dependency auditor exits non-zero on an advisory that
has no fix available, and the gate is fail-closed: every MR then blocks until
someone resolves an advisory nobody can resolve. Choose one mitigation up
front — raise the severity threshold (`--audit-level`, `--severity`), carry an
allow-list file the scanner reads (`.trivyignore`, `audit-ci` config,
`gitleaks` `--baseline-path`), or split the command so the advisory-only part
cannot block. NEVER mitigate by widening the gate to `|| true` as a whole: a
gate that cannot fail is not a gate.

**A scanner that is not installed never passes.** `exit 127` is treated as an
environment problem and escalates immediately as `gate-unavailable` instead of
burning worker iterations — so a new gate command's first failure mode is
reported as a harness problem, not blamed on the work. Install the scanner in
the command itself (`npm ci`, `pip install pip-audit &&  …`) or on the runner
image.

The gate command runs with the agent job's network access — see
§[Agent job network posture](#agent-job-network-posture).

### Default page-check battery (`bin/page-check`)

Two classes of defect are properties of the **rendered DOM**, not opinions,
and boucle decides them with exit codes before the reviewer agent is invoked:
a control with no accessible name, a duplicate `id`, and an internal link
that answers 404. `bin/page-check` runs them against the MR head and diffs
the result against the MR base, so a defect the MR did not introduce is never
blamed on it.

What runs, per page (`BOUCLE_PAGE_CHECK_PATHS`, default `/`):

- **Accessibility.** The vendored axe-core 4.14.1 bundle
  (`bin/vendor/axe-core/axe.min.js`, MPL-2.0 — see `NOTICE`) is injected
  BEFORE the page's own scripts run, the page is given a real layout, and
  `axe.run` is evaluated in it for the `wcag2a`, `wcag2aa` and `best-practice`
  tag sets. Two rules are disabled with a reason, not for convenience:
  `color-contrast` and `link-in-text-block` read COMPUTED colours, and Moli's
  paint path is incomplete, so a colour verdict would be confident and wrong.
  `duplicate-id` is not used either: it is `enabled:false` and deprecated in
  4.14.1, so the duplicate-id check is a DOM pass of our own (HTML §3.2.6.1).
- **Link integrity.** Every same-origin `a[href]`/`area[href]` on the page,
  fragment stripped, deduplicated, checked by lychee (pinned binary, see
  `BOUCLE_LYCHEE_VERSION`). An integer status other than 429 is a finding
  (`link-status`). A 429 is **unverified**, never a finding: a CDN answers a
  runner with 429 and a human with 200, and blocking on that makes the
  battery cry wolf. A network error, an excluded link, or a link lychee never
  reported is unverified too — silence is never read as a pass.

**The diff is counts per `(rule, page)`, not a key-by-key comparison.** Keys
present at base are pre-existing; among the unmatched keys, only
`max(0, head − base)` are new. That is what keeps a DOM shift from becoming a
false finding: inserting an element renames `p:nth-child(1)` to
`p:nth-child(2)` without adding a defect, and the count is unchanged.

**Exit semantics**: `0` = no new finding (also in single-run and advisory
modes), `1` = at least one new finding, `2` = unavailable (the axe bundle,
the browser, or every page unreachable). Every non-zero exit carries a
`[boucle]` line on stderr naming the cause.

**When it is armed.** The reviewer stage runs it right after reading the
front-impact marker and before any paid work. A change with no front impact
is NOT armed: no scan, no note, no health row. The head is the deployed
preview when the worker published one; otherwise it is rebuilt in a throwaway
worktree (`git worktree add --detach` on the MR head, `BOUCLE_BUILD_CMD` run
inside it with an absolute `BOUCLE_BUILD_OUTPUT`, served by
`python3 -m http.server` on a PID-derived port, readiness polled with `curl`).
The base is ALWAYS a second rebuild of `MR_BASE`, because the base commit is
by definition not deployed anywhere and comparing against production would
compare against a site the MR never touched.

**Outcomes.** Each run posts exactly ONE machine note on the issue with its
own marker — never `boucle:gate`, whose cap counts blocking gate notes and
whose feedback channel hands the worker the newest gate note; a shared marker
would double-count the iteration cap and hide the gate's feedback:

| Status | When | What follows |
|--------|------|--------------|
| `pass` | compared, no new finding | Evidence in the reviewer prompt (`BOUCLE_PAGE_CHECK_EVIDENCE`); the reviewer MUST NOT re-run the battery. |
| `fail` | at least one new finding | The reviewer agent is NOT invoked. The note carries the `PAGE: new` lines, the issue returns to the worker (`BOUCLE_PAGE_CHECK_FEEDBACK`) at iteration+1. At `BOUCLE_MAX_ITERATIONS` it escalates to `boucle:human` with diagnostic `page-check`. |
| `advisory` | no base build (SHA unreachable, build failed) | The head is scanned without a comparison, findings are reported UNCOMPARED, the review proceeds. |
| `unavailable` | no preview URL and the head rebuild failed, or the battery could not run | Reported loudly, the review proceeds. The reviewer MUST NOT substitute its own accessibility audit for it. |

A health row (`role` = `gate`, detail starting with `page-check`) is written
on EVERY outcome, mirroring the gate's rows.

**Known limits.** Colour rules are excluded (see above). A fragment target
(`#section`) is not validated: the fragment is stripped before the URL
reaches lychee, so a dead anchor is invisible. A violation REPLACED by
another violation of the same rule on the same page is not reported as new —
the price of the count-based diff that absorbs DOM shifts.

| Variable | Default | Purpose |
|----------|---------|---------|
| `BOUCLE_PAGE_CHECK_PATHS` | `/` | Space-separated page paths under `BASE` to scan, e.g. `/ /about /contact`. The point of entry is only the default; a consumer names its own pages. |
| `BOUCLE_AXE_VERSION` | `4.14.1` | axe-core version of the VENDORED bundle. Changing it means re-vendoring `bin/vendor/axe-core/axe.min.js` and bumping the sha256 pin in `bin/lib/axe.sh`; `test/runner-toolchain.bats` fails on drift. |
| `BOUCLE_LYCHEE_VERSION` | `0.25.0` | lychee version resolved when the binary is not on `PATH`. Keep in sync with `LYCHEE_VERSION` in `docker/Dockerfile.agents`. |
| `BOUCLE_LYCHEE_SHA256` | `740b9737…d6481f` | sha256 of the lychee release archive. Verified against the release's published `.sha256` AND against the downloaded archive before extraction. |

### Command-mode e2e (`BOUCLE_E2E_COMMAND`)

By default e2e probes a live URL (URL-mode). A non-static-site repo has no
meaningful URL to probe, so boucle supports **command-mode e2e**: the consumer
supplies a verify command and boucle runs it instead of probing a URL.

| Variable | Default | Purpose |
|----------|---------|---------|
| `BOUCLE_E2E_COMMAND` | *(empty)* | Consumer-supplied verify command. **Empty** = URL-mode (agent probes `BOUCLE_LIVE_URL`). **Non-empty** = run the command; exit `0` = PASS, non-zero = FAIL. Use `true` for a no-op that always passes. |
| `BOUCLE_E2E_COMMAND_TIMEOUT` | `3600` | Max seconds the verify command may run. Exceeding it kills the command and FAILs (exit `124`). |
| `BOUCLE_E2E_COMMAND_EVIDENCE_PARSER` | *(empty)* | Optional command that takes the verify log as `$1` and emits a markdown evidence block for the verdict comment. Empty = no evidence block. |

The e2e decision flow:

```mermaid
flowchart TD
  A[e2e stage triggered] --> B{BOUCLE_E2E_COMMAND set?}
  B -- yes --> C[Run consumer verify command]
  C --> D{exit code}
  D -- 0 --> E[VERDICT: PASS]
  D -- non-zero --> F[VERDICT: FAIL]
  D -- 124 timeout --> G[VERDICT: FAIL — timeout]
  E --> H[Post verdict comment]
  F --> H
  G --> H
  H --> I[Route to PASS/FAIL/UNCERTAIN handling]
  B -- no --> J{BOUCLE_ISSUE set?}
  J -- no --> K[HTTP 200 smoke test]
  J -- yes --> L[Run e2e agent on URL]
  L --> M[Parse verdict from comment]
  M --> I
```

The e2e agent role is defined in [AGENTS.md](AGENTS.md) §Agent roles. The
verdict MUST stay SHA-anchored in both modes. What each verdict does to the
issue is §[Verdict routing after e2e](#verdict-routing-after-e2e).

### Verdict routing after e2e

A FAIL is a defect the loop can spec, so it does NOT escalate to a human: the
original issue closes and the work continues in a follow-up. Routing depends
only on the verdict, and the `UNCERTAIN` and empty-verdict paths are the only
two that reach `boucle:human`.

| Verdict | What the stage does | Issue state |
|---|---|---|
| `PASS` | Posts the deploy-success note, then sets `boucle:done`, closes the issue, refreshes the board, cascades the parent and unblocks dependents. A note that cannot be posted exits 1 BEFORE the label and the close — no mute state change. | closed, `boucle:done` |
| `FAIL` | Opens a follow-up in triage (`fix: <original title> — E2E failure (#N)`, `boucle:triage` + the bot assignee), posts `<!-- boucle:e2e-fail v=1 iid=N followup=M -->` on the original, then `boucle:done`, close, board refresh, parent cascade and dependent unblock. The follow-up body carries `<!-- boucle:e2e-origin v=1 iid=N -->` and the inherited criteria. | original closed, follow-up queued in triage |
| `UNCERTAIN` | Posts the escalation note, THEN sets `boucle:human`. A note that cannot be posted exits 1 before the label — never a muted issue. | `boucle:human` |
| no parsable verdict | Re-triggers e2e with `BOUCLE_ITERATION+1` until `BOUCLE_MAX_ITERATIONS`; at the cap the same note-then-label escalation applies (with the agent-log tail), then exits 1. | `boucle:human` at the cap |

**A FAIL carries the validated spec into the follow-up.** Specified from the
regression trace alone, the second loop can satisfy the defect while violating
a non-goal the first loop respected — the human approved those criteria once,
on the original issue. The FAIL arm reads that issue's triage comment and
copies its acceptance criteria, must-haves and non-goals into the follow-up
body as a `## Criteria carried from #N` section, marked as inherited and as the
baseline the fix MUST NOT regress.

Degradation is stated, never silent, and never blocks the loop:

- **No validated criteria** — no triage comment, no parseable `## Criteria`
  block, or an unreadable notes list (`glab api` prints a throttle page on
  stdout, so the answer is checked to be a JSON array before it is read).
  The `## Criteria carried from #N` section is omitted, the body says no
  validated criteria were found and why, and `[boucle] skip: <reason>` is
  printed on stderr.
- **The follow-up is created either way.** A missing contract is a gap in the
  follow-up, never a reason to keep the original open.
- **Size is bounded** by `BOUCLE_E2E_CRITERIA_MAX_CHARS` (default `4000`
  bytes). Past it the block is cut on a line boundary, trailing blank lines
  and a heading whose content was cut are dropped, and an explicit
  `> **Truncated.**` marker states how much was omitted and links the original
  issue for the full contract.

### Recipe 1: Docker-compose backend service

A self-hosted backend API (app + database, behind a reverse proxy) deployed via
SSH to a remote host.

- `BOUCLE_DEPLOY_MODE=external` — the consumer's own CI deploys via SSH.
- `BOUCLE_REVIEW_MODE=diff` — no preview URL per MR.
- `BOUCLE_BUILD_CMD="pytest -m unit"` — or empty; the consumer's CI builds.
- `BOUCLE_E2E_COMMAND="bash scripts/e2e-verify.sh"` — consumer-supplied verify:
  build + unit tests.
- `BOUCLE_LIVE_URL=https://api.example.com` — optional, for URL-mode e2e
  fallback; NOT needed when `BOUCLE_E2E_COMMAND` is set.

### Recipe 2: Ansible / infrastructure-as-code repo

An Ansible repository that manages a fleet over SSH. Agents implement and
review playbook changes; the fleet is touched only by the agent-free
`ops-apply` job on a release tag. See
[Ops consumer (fleet over SSH)](#ops-consumer-fleet-over-ssh) and
[Apply on release: `ops-apply` (#205)](#apply-on-release-ops-apply-205).

- `BOUCLE_DEPLOY_MODE=external` — the consumer's own CI (the ops job) deploys.
- `BOUCLE_REVIEW_MODE=diff` — no preview URL per MR.
- `BOUCLE_BUILD_CMD="ansible-playbook --syntax-check playbook.yml"` — an
  OFFLINE syntax check only. NEVER run `ansible-playbook --check --diff`
  against real hosts from an agent job: an agent holds no host credential by
  contract, and a remote dry run would either fail or push the key into the
  agent's environment. Fleets belong to the Ops consumer section.
- `BOUCLE_E2E_COMMAND="true"` — no-op, always PASS, for repos with no e2e
  verification; or a real verify command that needs no host credential.
- No `BOUCLE_LIVE_URL` — command-mode e2e does not require it.

### Recipe 3: CLI tool / library

A Python library or CLI tool with a test suite.

- `BOUCLE_DEPLOY_MODE=external` — or skip deploy entirely.
- `BOUCLE_REVIEW_MODE=diff`
- `BOUCLE_BUILD_CMD="make build"` — or `pip install -e .`.
- `BOUCLE_E2E_COMMAND="make test"` — or `pytest`.
- No `BOUCLE_LIVE_URL`.

### Non-site consumer (infra)

`bin/setup --profile infra` (the interactive profile question, or the
`BOUCLE_PROFILE=infra` env fallback) provisions a non-site install and
generates a root shim that NEUTRALIZES the engine `default:` inheritance. An
infra repo (Ansible/Terraform/Docker/CLI) MUST apply four neutralizations, or
the engine's CI footprint pollutes pipelines it does not own:

- [ ] **Neutralize `default:` per job.** The engine's `default:` (the
      `boucle-agents` image and the ~200-line `before_script`) is deep-merged
      into the pipeline and applies to EVERY job — including pre-existing
      consumer jobs. GitLab's `default:` cannot be un-inherited globally, so
      EVERY pre-existing job MUST carry `inherit: {default: false}`. Without
      it, a consumer job runs the agent image and bootstraps an unused
      toolchain. Every NEW job added to the shim MUST do the same; the
      generated shim documents the contract.
- [ ] **Gate every schedule on a variable.** The doctor schedule fires every
      10 minutes (144×/day). A consumer job gated on a bare
      `$CI_PIPELINE_SOURCE == "schedule"` would run on every one of those
      firings — gate each such job on its own variable
      (`$MY_JOB == "true"`), never on the bare source (LESSONS #107/#125). The reverse also
      holds: without `BOUCLE_DOCTOR_STRICT_SCHEDULE=true` the doctor job runs
      in each of those schedules too.
- [ ] **Disable the engine self-update.** `BOUCLE_UPDATE_DISABLE=true` stops
      `bin/update` from running on every non-push pipeline of the default
      branch, so no `chore(boucle):` bot commit can land on a protected infra
      branch. The infra preset offers it (default `true`).
- [ ] **Expect no-op red pipelines.** The anti-accumulation guard fails a
      dispatch that produces no work, by design. On an infra repo whose
      webhooks fire on issues/comments boucle only journals, a red pipeline is
      benign — do NOT "fix" it by disabling the guard.

The preset sets `BOUCLE_DEPLOY_MODE=external`, `BOUCLE_REVIEW_MODE=diff`,
`BOUCLE_E2E_COMMAND` (command-mode e2e, asked, default `true`) and a neutral
`BOUCLE_BUILD_CMD`, and writes the neutralization contract into the shim. See
Recipe 2 for an Ansible install.

### First-issue profile determination (#186)

The install profile is normally decided once, at `bin/setup` time. That leaves
two gaps: a non-interactive install silently defaults to `site` (so an infra
repo runs the full site pipeline), and a repo can change shape after install.
`--profile auto` closes both gaps by deferring the decision to the **first
issue entering the loop**.

```mermaid
flowchart TD
    A[First issue triaged] --> B{BOUCLE_PROFILE explicit?}
    B -- site/infra --> Z[No intervention — normal triage]
    B -- auto/unset --> C[detect_project_profile]
    C -- site/unknown --> Z
    C -- infra --> D[Post determination comment<br/>needs-info + assign reporter]
    D --> E{Human answers}
    E -- thumbsup/heart/rocket/tada<br/>or 'profile: infra' --> F[Apply infra preset<br/>update comment to applied<br/>continue triage]
    E -- thumbs-down<br/>or 'profile: site' --> G[Record site<br/>update comment to applied<br/>continue triage]
    E -- no decisive answer --> D
```

**Detection signals** (`lib/profile.sh` `detect_project_profile`, deterministic,
no LLM, no network):

- **site** — `astro.config.*`, `next.config.*`, `nuxt.config.*`, `mkdocs.yml`,
  `_config.yml`, `hugo.toml|yaml|yml`, or a `package.json` declaring `astro`,
  `next`, `nuxt`, `gatsby`, `@11ty/eleventy`, `vitepress` or `hugo`.
- **infra** — `ansible.cfg`, a root `*.tf` or a `terraform/` directory, a
  playbook-shaped YAML (`hosts:` + `tasks:`/`roles:`), `kustomization.yaml`,
  `Pulumi*.yaml`, or a CloudFormation template (`AWSTemplateFormatVersion`).
- **unknown** — both families present (ambiguous: the human arbitrates, both
  evidences shown) or neither.

**Flow.** Triage runs the guard BEFORE the attachment fetch and the agent run
(same rail as the no-key guard). An explicit `BOUCLE_PROFILE=site|infra` (YAML
shim variable — `bin/setup --profile site|infra`, or `auto` from
`--profile auto`) makes the guard exit silently, permanently. Otherwise:

1. No determination comment yet → detect. `site`/`unknown` → normal triage,
   zero friction. `infra` → post a determination comment (marker
   `<!-- boucle:needs-info v=1 reason=profile -->`), label `boucle:needs-info`,
   assign the reporter, exit 0 — no agent run is burned.
2. Re-trigger (👍/❤️/🚀/🎉 reaction or a `profile: site|infra` reply on the
   determination comment) → apply the preset, update the comment to its applied
   state (marker `<!-- boucle:profile-applied v=1 profile=infra -->`), clear
   needs-info, and continue the issue's normal triage.
3. Idempotent: an applied marker or an explicit `BOUCLE_PROFILE` permanently
   suppresses the determination.

**What is applied automatically** (`forge_ci_var_set`) on confirmation:

| Variable | infra |
|---|---|
| `BOUCLE_PROFILE` | `infra` |
| `BOUCLE_DEPLOY_MODE` | `external` |
| `BOUCLE_REVIEW_MODE` | `diff` |
| `BOUCLE_E2E_COMMAND` | `true` |
| `BOUCLE_BUILD_CMD` | `true` |
| `BOUCLE_UPDATE_DISABLE` | `true` |

GitLab: project CI/CD variables override the root shim's `variables:` block,
so the preset takes effect on the next job without editing the shim. GitHub: a
repo Variable only reaches a job when the workflow maps it in `env:` — every
preset variable is mapped. The write is best effort (the token may lack the
variables scope), so the determination comment also prints the exact
`gh variable set` commands.

**What is NOT applied automatically.** The variables cannot neutralize the
engine's inherited `default:` (`boucle-agents` image + its ~200-line
`before_script`). That contract lives in the root shim (`inherit:
default: false` on every pre-existing job, see §Non-site consumer (infra))
and only `bin/setup --profile infra` regenerates it. The determination
comment warns about this; a confirmed infra profile SHOULD run
`bin/setup --profile infra` once to fully harden the shim.

#### Doctor cron (`BOUCLE_DOCTOR_CRON`)

The doctor runs on a forge **schedule**, not in this YAML. On GitLab,
`bin/setup` creates that schedule (description `boucle doctor — orphan
recovery`, cron `--doctor-cron`, default `BOUCLE_DOCTOR_CRON` = `*/10 * * * *`,
UTC) and marks it with the pipeline variable `BOUCLE_DOCTOR_SCHEDULE=true`;
re-running it adopts an existing schedule with that description instead of
creating a second one. On GitHub the operator creates the `on.schedule`
trigger. On a schedule-noise-sensitive repo set a slower cron — the engine
cannot read a schedule's cron expression. A consumer that already runs an
operational schedule MAY reuse it: the doctor is fingerprint-optimized and
skips a sweep when the board has not moved.

**By default the doctor job runs in every `schedule` pipeline of the
project**, including the consumer's own schedules: a consumer with 15
unrelated schedules spent 31 % of its doctor runs on them. To reserve the
doctor to its own schedule, set the project variable
`BOUCLE_DOCTOR_STRICT_SCHEDULE=true`: a schedule pipeline then runs the doctor
only when it carries `BOUCLE_DOCTOR_SCHEDULE=true`. The strict mode is never
turned on by the engine — `bin/doctor` reports a strict mode with no marked
schedule (the doctor would never run) and, while the mode is off, the other
active schedules that also run the doctor. GitLab shows a schedule's
variables to a Maintainer, an Owner or the schedule owner only: with any
other account, `bin/setup` reports that it cannot read the mark instead of
marking the schedule, and `bin/doctor` reports that it cannot confirm the
doctor's own schedule instead of a verdict.

**The doctor does not depend on your stage layout.** Its declaration carries
`needs: []`, so it is a DAG root and MUST start as soon as a schedule pipeline
is created, regardless of any job in an earlier stage. Do **NOT** assume the
engine's control plane is gated behind your own jobs: a consumer job that
fails without `allow_failure: true` would otherwise leave `doctor` in
`created` forever, silently freezing the self-update, orphan recovery and
diagnostics (the pipeline's overall status does not read `failed`, so nothing
alerts). When you add stages before `verify`, the doctor still runs; if you
need a consumer job to *block* an engine job, express it with an explicit
`needs:` edge, never with stage ordering.

#### Agents image (`agents-image`)

`docker.io/ankabootops/boucle-agents:latest` is a cache: each tool it bakes
in is a download a job no longer makes. The `agents-image` job of
`.github/workflows/boucle.yml` keeps it equal to `docker/Dockerfile.agents`. On
a push to the default branch it rebuilds and pushes the image when an input of
the image changed — the Dockerfile, or a file whose pin it must match
(`.gitlab-ci.yml`, `bin/lib/moli.sh`, `bin/check-mermaid`) — and otherwise
stops before building. It publishes `:<commit>` (immutable) and `:latest`.

It rebuilds on change, never only on release: a release-only rebuild leaves the
image on the previous tool between a pin bump and the release, which is the
failure this job removes.

A human may publish on demand: run the workflow with `BOUCLE_ROLE=agents-image`
(Actions → boucle → Run workflow). A manual run rebuilds unconditionally — it
carries no pushed range to diff — and the step summary says the trigger was
manual, never a force-push. It is gated on the default branch like the push
path: a manual run from a feature branch must NOT publish `:latest` from
unmerged work.

| Secret | Required to | Missing means |
|---|---|---|
| `DOCKERHUB_USERNAME` | push the image | the job builds and verifies the image, then fails naming the missing secret |
| `DOCKERHUB_TOKEN` | push the image (write scope on the `ankabootops` namespace) | same |

A missing secret is never a quiet skip: the published image would keep the
tools of the last manual build while every agent job re-downloads what the
image should have provided. `bin/check-agents-image <image>` compares a
published image with the Dockerfile at any time; it needs no credential to
pull a public image.

## Ops consumer (fleet over SSH)

An ops consumer runs the loop against a real fleet of Linux hosts (an Ansible
inventory, playbooks that patch packages or update applications). The
contract of this lane, stated once and enforced by code, not by prompts
(#191):

- **No agent process ever receives a host credential.** Two agent-free jobs
  hold the SSH identities: `ops-observe` (read-only collector) and
  `ops-apply` (runs the playbook). They run on `BOUCLE_OPS_RUNS_ON`, a
  dedicated runner with a stable egress IP (`BOUCLE_OPS_RUNNER_IP`), and
  never invoke `bin/jc`. Every agent job launches under the environment
  allowlist (see [Agent environment allowlist](#agent-environment-allowlist-202)).
- **Fail closed, never degrade.** A host key that no longer matches
  `ops/known_hosts`, a job that ran without its environment secret, a forge
  plan that cannot scope a secret to an environment: each refuses and names
  the reason. There is no lenient mode.
- **The release is the apply gate.** A human creates the release tag;
  `ops-apply` runs the playbook at the tag's commit against `production`.
  Agents never create tags or releases.
- **Every ops MR is verified credential-free before review (#192).** The
  `ops-verify` job runs `ansible-lint`, `ansible-playbook --syntax-check` and
  Molecule `converge` + `idempotence` on every `boucle/*` MR — WITHOUT any
  `environment:` and therefore without `BOUCLE_OPS_SSH_KEY` (statically
  asserted by `test/ops-verify.bats`; the stage also refuses to run if the
  secret leaked into its environment). Molecule runs on container images the
  fleet snapshot (#204) justifies per inventory group; a group with no
  matching image is reported `UNCERTAIN`, never PASS. Its exit code reaches
  the reviewer as a check suite (`BOUCLE_MR_CHECKS`). The reviewer stage also
  classifies each MR from its touched paths against `BOUCLE_OPS_DATA_GLOBS`
  and labels it `ops:data` (data-only: group/host vars, compose files —
  typically a version bump) or `ops:code` (roles, tasks, templates,
  playbooks); `bin/jc` injects the class into the reviewer prompt as an
  established fact, and the `ops` profile appends the `reviewer-ops.md` /
  `worker-ops.md` addenda (blast radius, destructive tasks, runner-side
  execution, release-notes duty, Molecule scenario per role) to the agent
  prompts.
- **Plain Ansible inventory, no boucle-owned format.** `ops/inventory.yml`
  declares the `production` group, an optional `staging` group, and host vars
  (`ops_smoke`, `ops_tier`, `ops_wave`).

Shared helpers live in `lib/boucle-ci/ops-common.sh` (engine-owned): the
inventory reader, the strict SSH options pinned to `ops/known_hosts`, and the
release-tag pattern guard. The variables of this lane:

| Variable | Default | Meaning |
|---|---|---|
| `BOUCLE_PROFILE` | `site` | `ops` selects this lane (set by `bin/setup --profile ops`). |
| `BOUCLE_OPS_RUNS_ON` | — (required) | Runner label of the credential-holding jobs. |
| `BOUCLE_OPS_RELEASE_ACTOR` | — (required on GitHub) | GitHub login of the only account allowed to create release tags. The `boucle-release-tags` ruleset bypasses its `creation` rule for exactly that `User` (mode `always`); every other identity, the loop's bot included, is refused. Ignored on GitLab. |
| `BOUCLE_OPS_RUNNER_IP` | — (required at setup) | Stable egress IP of that runner, printed in the `from=` restriction of `authorized_keys`. |
| `BOUCLE_OPS_EGRESS_URL` | — (optional) | HTTPS URL of the IP-echo endpoint `bin/setup --ops-detect-egress` asks. The engine names no third-party endpoint of its own: without this variable the helper refuses. Run it ON the dedicated ops runner, where the detected address is the one `from=` MUST allow. |
| `BOUCLE_OPS_INVENTORY` | `ops/inventory.yml` | Inventory path in the consumer repo, read from the default branch. |
| `BOUCLE_OPS_KNOWN_HOSTS` | `ops/known_hosts` | Pinned host keys. |
| `BOUCLE_OPS_OBSERVE_USER` | `boucle-observe` | Login of the observe identity (an inventory `ansible_user` wins). The observe user holds no sudo except one exact `docker ps --format {{json .}}` line and is not in the `docker` group. |
| `BOUCLE_OPS_APPLY_USER` | `boucle-ops` | Login of the apply identity (an inventory `ansible_user` wins). It is the `become` user of the playbook, so it holds the sudo the playbook needs. |
| `BOUCLE_OPS_SSH_TIMEOUT` | `10` | SSH connection timeout, seconds. |
| `BOUCLE_OPS_DATA_GLOBS` | `group_vars/**,host_vars/**,**/compose*.y*ml` | Comma-separated globs of the data-only paths: an MR touching ONLY matching paths is labelled `ops:data`, anything else `ops:code` (#192). |
| `BOUCLE_OPS_DIGEST_CMD` | (docker ps + docker image inspect) | Command recorded on each host before it is changed (TSV: container, image, digest). Override it for a fleet that does not run Docker (#194). |
| `BOUCLE_OPS_PLAN_BRANCH` | `boucle/ops-plans` | Orphan branch holding `plans/<sha>.json`. The release gate reads it to prove a plan exists for exactly the tag's commit (#193). |
| `BOUCLE_OPS_PLAN_DIFF_LINES` | `400` | How many `--diff` lines ride the plan note. The full diff is always the job artifact; both forges cap a comment body (#193). |
| `BOUCLE_OPS_PLAN_GATE` | `1` | `0` lets a production rollout proceed without a plan for its commit. For a consumer that has not run a plan yet — leaving it off means releasing blind (#193). |
| `BOUCLE_OPS_PLAN_TARGET` | `production` | Inventory group the `ops-plan` job dry-runs (#193). |
| `BOUCLE_OPS_MAX_SECURITY_UPDATES` | `0` | The patch-status gate switch (#475): `0` or unset keeps the gate OFF (the observe job stays byte-identical to #191); any positive integer turns it on — a host at or above that many pending security updates is a finding. |
| `BOUCLE_OPS_MAX_REBOOT_PENDING_DAYS` | `7` | How long a host may sit with `/var/run/reboot-required` before the gate flags the pending reboot (#475). |
| `BOUCLE_OPS_MAX_VERSIONS_BEHIND` | `0` | How many releases behind the latest a container image may be before the version watch flags it (#475). |
| `BOUCLE_OPS_VERSION_CMD` | (unset) | Runner-local drift-watch hook (#475): receives the running image ref as `$1`, prints the integer number of releases behind on its first line. Unset = every container row reads `unwatched`. See the Renovate recipe below. |
| `BOUCLE_RELEASE_TAG_PATTERN` | `v*` | Glob of the release tags; MUST NOT match `boucle/*/discarded-*`. |
| `BOUCLE_OPS_SSH_KEY` | secret | Private key of the identity, scoped to the environment `ops-observe`, `ops-apply-staging` or `ops-apply-production`. |

### Ops setup and forge protection (`bin/setup --profile ops`, #203)

`bin/setup --profile ops` installs the exact `infra` preset and then hardens
the forge before the first issue runs. It MUST be idempotent: every step is
create-or-verify, and a re-run refreshes values in place instead of creating a
second environment, tag rule, key or variable.

A re-run MUST NOT replace a repository variable the consumer configured. A
derived default — the installer's own default, or a value detected on the
machine running it (timezone, fallback models, default runner) — is written
only when the variable does not exist yet, and the run prints one
`  = <NAME> kept (existing value)` line per kept variable. A profile preset and
every value passed in the run (`--flag` or `BOUCLE_*` environment variable) ARE
written: the operator just chose them, so `BOUCLE_OPS_*` and the ops public-key
variables are refreshed on every run. `BOUCLE_E2E_COMMAND` is the exception: the
ops preset's own command is a derived default, so a re-run that passes no
command keeps the consumer's e2e command. `bin/setup` fetches the repository's
variable names once per run and stops before writing anything when that listing
fails — it MUST NEVER guess between replacing a configured value and skipping a
first-install default. See [README.md](README.md) §Install.

Run it non-interactively with the values setup cannot discover:

```bash
.boucle/bin/setup --profile ops \
  --ops-runner-tag <dedicated-runner-label> \
  --ops-release-actor <github-login> \
  --ops-runner-ip <stable-egress-ip> \
  --ops-hosts host1.example.org,host2.example.org \
  --ops-accept-fingerprints
```

`--ops-release-actor` (or `BOUCLE_OPS_RELEASE_ACTOR`) is the GitHub account
allowed to create release tags, and is required on GitHub. On a
single-account installation name your own account; where the loop has its own
account, name the person who releases, never the loop's account. On GitLab the
flag is not needed and the GitLab protection is unchanged.

The installer REFUSES before provisioning, names every violated gate, and
leaves an existing install untouched: `BOUCLE_OPS_RUNS_ON` unset,
`BOUCLE_AUTOMERGE_ENABLED=true`, a release-tag pattern that also matches
`boucle/*/discarded-*`, on GitHub a `BOUCLE_OPS_RELEASE_ACTOR` that is missing,
not a valid login or does not resolve to a user, or a GitHub plan that cannot
scope a secret to an environment (private repository on Free — use GitHub
Team, or make the repository public). It never degrades to a weaker mode.

Provisioning creates or verifies:

- protected release tags matching `BOUCLE_RELEASE_TAG_PATTERN` (default `v*`).
  On GitLab, creation is limited to Maintainers, so the loop's Developer bot
  cannot create a release tag. On GitHub, this is a tag-target ruleset with
  the `creation` rule whose ONLY bypass actor is the configured release actor
  (`BOUCLE_OPS_RELEASE_ACTOR`, a `User`, mode `always`): that account may
  create release tags, every other identity — the loop's bot included — is
  refused by the `creation` rule.
- default-branch push access limited to Maintainer (`push_access_level=40`),
  while merge access stays Developer (`30`) so the bot's MR merges keep
  working.
- the environments `ops-observe`, `ops-apply-staging` and
  `ops-apply-production`, and `BOUCLE_OPS_SSH_KEY` scoped to each. On GitHub
  the deployment policies are default branch for observe/staging and release
  tags for production.
- two ed25519 keypairs. The private keys are written only to the
  environment-scoped secret store, never printed. The public keys are printed
  as the exact `authorized_keys` lines of the ops contract and published as
  the ordinary variables `BOUCLE_OPS_OBSERVE_PUBKEY` and
  `BOUCLE_OPS_APPLY_PUBKEY`; the readiness note of the collector/apply lanes
  quotes them verbatim.
- `ops/known_hosts` (from `ssh-keyscan`) and, when absent, the plain Ansible
  inventory `ops/inventory.yml`, committed with the OPERATOR's git credential
  — never the bot token.

`BOUCLE_DEPLOY_TRIGGER=release` is written by this preset, but the release
semantics (`boucle:awaiting-release`, release e2e fan-out) belong to #196 and
are NOT implemented in this layer.

Re-check the invariants with `bin/doctor --audit` (BLOCKER for each violated
gate). On GitHub the audit reads `BOUCLE_OPS_RELEASE_ACTOR` from the repository
variable, never from its own environment, and reports a missing actor, a
ruleset with no bypass actor, or a bypass actor other than the configured one
as a BLOCKER. When the configured account is also the loop's own identity it
reports an ADVISORY: the tag rule does not hold the loop back, which is the
documented design of a single-account installation, not a defect.

Prove tag protection with:

```bash
.boucle/bin/setup --profile ops --ops-release-actor <github-login> --verify
```

On GitLab the flag is not needed and is ignored.

`--verify` pushes a throwaway tag matching the pattern with the bot token.
A rejection by the forge is a PASS; any other failure is a FAIL. If the tag
slipped through, setup deletes it immediately and fails. On GitHub the probe
MUST NOT push when the bot token's identity, asked of the forge with
`GET /user`, is the configured release actor: the ruleset lets that identity
through by design, so a push would prove nothing and would start `ops-apply`.
`--verify` then reports the single-identity limitation instead.

### Agent environment allowlist (#202)

`bin/jc` launches jcode under `env -i` with an explicit allowlist built by one
function (`jc_agent_env`). The child process and every shell its tools open
see only:

- the LLM key variables named by the generated `config.toml` (`api_key_env`):
  `BOUCLE_LLM_API_KEY`, `BOUCLE_FALLBACK_API_KEY`, plus the freeride catalog
  keys (`BOUCLE_NVIDIA_API_KEY`, `BOUCLE_GROQ_API_KEY`,
  `BOUCLE_CEREBRAS_API_KEY`, `BOUCLE_ZHIPU_API_KEY`,
  `BOUCLE_CLOUDFLARE_API_KEY`, `BOUCLE_HUGGINGFACE_API_KEY`,
  `BOUCLE_MISTRAL_API_KEY`) — derived from the catalog, never a second list;
- `BOUCLE_TOKEN` (and `BOUCLE_BOT_TOKEN` where the CI sets it), the forge
  credential the agent's `bin/forge-note` tool needs. It stays on the
  log-scrub list;
- the non-secret `JCODE_*` runtime block `bin/jc` exports;
- `PATH`, `HOME` and `TMPDIR`;
- the enumerated non-secret `BOUCLE_*` configuration the child and its tool
  shells read by name: forge identity, role/model selection, workspace/state
  paths and prompt context, `BOUCLE_DEPLOY_MODE`/`BOUCLE_REVIEW_MODE`, the
  navigation/e2e tools and the retro helpers. The exact list lives in the
  comment block above `jc_agent_env` in `bin/jc`, with each name's reader.

MUST NOT add wildcard passthrough (`BOUCLE_*`, `JCODE_*` globs): the list is
enumerated, and every launch site — primary, `BOUCLE_DRY_RUN=true`, the
provider retry and the fallback launch — MUST go through `jc_agent_env`. Each
launch emits one `[boucle:env-allowlist] names=N` line: a count, never a value
and never the full name list. `test/jc-env-allowlist.bats` pins the behavior
with a stub `jcode` that dumps its environment.

Variables that MUST stay outside: `CLOUDFLARE_API_TOKEN` (deploy wrapper),
`BOUCLE_UPSTREAM_TOKEN` (retro/upstream stage), `BOUCLE_TRIGGER_TOKEN`,
`BOUCLE_GITHUB_TOKEN`, `GITHUB_TOKEN` and any other runner secret. The
log-content scrub in `bin/jc` is a separate guarantee and is unchanged — the
environment gate and the transcript scrub are two layers, not one.

**Extending the allowlist.** A consumer that needs one more non-secret name in
the agent environment sets `BOUCLE_AGENT_ENV` to a whitespace-separated list
of variable NAMES (never values). Each name MUST match
`[A-Za-z_][A-Za-z0-9_]*`; an invalid name refuses the launch with a clear
message. A listed name passes its value only when the job environment sets it;
an unset name leaves nothing behind and jcode still starts. Consumers that
today pass custom names to their agents MUST move them to `BOUCLE_AGENT_ENV`
at their next `bin/update`: an unlisted variable no longer crosses the launch
line.

The gate is engine-owned. To change the engine list, edit `bin/jc` upstream;
a consumer edit is overwritten by the next `bin/update`. See
[ARCHITECTURE.md](ARCHITECTURE.md) §5 (agent runtime).

### Agent job network posture

Competing agent platforms sandbox the agent process and allow-list its egress.
boucle does not, and a reader MUST be able to learn that here rather than by
auditing `bin/jc`.

**What boucle controls.**

- *The process environment* — `env -i` plus an enumerated allowlist
  (§[Agent environment allowlist](#agent-environment-allowlist-202)). No
  wildcard passthrough, and runner secrets that are not on the list do not
  cross the launch line.
- *The transcript* — the log scrub in `bin/jc` is a second, independent layer.
- *The forge credential* — the agent holds the bot token, scoped to the bot's
  own project access, and nothing else.
- *On an `ops` consumer* — host credentials live only in the `ops-observe` and
  `ops-apply` jobs. Triage, worker, reviewer and the agent e2e hold **no** host
  credential and never run SSH (§[Fleet snapshot](#fleet-snapshot-ops-observe-204),
  [AGENTS.md](AGENTS.md) §"Ops consumers — no host credential reaches an
  agent"). That is a credential boundary, not a network boundary: do not read
  one as the other.

**What boucle does NOT control.** Egress from the agent job. The agent — and
the `BOUCLE_GATE_COMMAND`, `BOUCLE_BUILD_CMD` and `BOUCLE_E2E_COMMAND` that
run beside it — reaches whatever the runner reaches. boucle does not confine
the process, does not proxy its traffic and does not allow-list destinations.

**What the consumer controls.** The isolation seam is the **runner**, and the
consumer owns it. Pin the loop to a dedicated runner (`BOUCLE_RUNNER_TAG`, see
§[CI/CD variables](#cicd-variables)) and apply the network policy there — the
same seam `ops` already uses to pin a stable egress IP
(`BOUCLE_OPS_RUNNER_IP`). An agent job legitimately needs three destination
families, and nothing else:

1. the LLM endpoint (the provider in `config.toml`, plus any configured
   fallback or freeride provider);
2. the forge API and the git remote;
3. the package registry and asset hosts the build, gate and e2e commands pull
   from.

**This is a trade-off, stated once.** boucle ships no server and adds no
infrastructure — that is the product. A bundled sandbox would mean a bundled
runtime to install, maintain and keep running, which is the thing boucle
exists to avoid. The consequence is that network confinement is delegated to
the runner instead of being provided. A consumer who needs a confined agent
runs a confined runner; boucle does not pretend to provide it.

### Fleet snapshot: `ops-observe` (#204)

The `ops-observe` job is the loop's only read-only window on the fleet. It is
agent-free: it runs on `BOUCLE_OPS_RUNS_ON`, declares the environment
`ops-observe`, holds `BOUCLE_OPS_SSH_KEY` for the duration of the job, and
NEVER invokes `bin/jc`. Triage, worker, reviewer and the agent e2e hold no
host credential and never run SSH; they receive the collector's Markdown as
read-only evidence.

`bin/boucle-ci ops-observe [--e2e] [--group <g>]…`:

- `--group` selects the inventory groups to collect (repeatable). The default
  is `production` then `staging`; a host listed in both is collected once.
- `--e2e` collects, then runs every `ops_smoke` entry of the `production`
  hosts. This is the ops profile's default `BOUCLE_E2E_COMMAND`
  (`bash bin/boucle-ci ops-observe --e2e`); the loop's e2e stage consumes its
  exit code.
- The job sets `BOUCLE_OPS_TARGET=observe`; the stage refuses any other value.

**Default-branch inventory.** The collector reads `BOUCLE_OPS_INVENTORY`
(default `ops/inventory.yml`) and `BOUCLE_OPS_KNOWN_HOSTS` (default
`ops/known_hosts`) from the default branch. When the workspace HEAD is not
`origin/$BOUCLE_DEFAULT_BRANCH`, it materialises both files with `git show`
into a private temporary directory and points the readers there. Nothing that
names a host is ever read from a pull-request branch.

**Job-level refusals happen before any SSH**: an empty `BOUCLE_OPS_SSH_KEY`,
a missing inventory, a missing or empty `ops/known_hosts`. Each refusal names
the condition and, when `BOUCLE_ISSUE` is set, posts the readiness note below.

**One SSH session per host.** The collector feeds a POSIX `sh` probe on stdin
(`ssh $(ops_ssh_opts -i "$OPS_KEY_FILE") <user>@<host> sh -s < probe`); the
login is the inventory `ansible_user`, else
`${BOUCLE_OPS_OBSERVE_USER:-boucle-observe}`. The probe only reads and bounds
its output (20 failed units, 100 containers). Its ONE privileged command is
the observe identity's only sudoers rule, the exact argument vector
`sudo -n docker ps --format {{json .}}`; direct `docker` is tried first, and a
host whose direct call succeeds never calls sudo. Nothing else runs as root.

Facts per host: `os` (`PRETTY_NAME`), `kernel`, `pending_updates`,
`security_updates`, `reboot_required`, `failed_units`, `containers`
(`{name, image, status}`), `observed_at` and `collector_version`. On Ubuntu the
update counts come from `/var/lib/update-notifier/updates-available`; on
another distribution, or when the file is absent, both counts are `-`
(unknown). The collector distinguishes security updates from all pending
updates, and a host with only non-security updates is still `OK`.

Status is `OK`, `UNREACHABLE` (never omitted) or `HOST_KEY_MISMATCH`. An
`UNREACHABLE` host carries a cause: `auth` (`Permission denied`), `network`
(timeout, connection refused, name resolution, unreachable route) or
`unknown`. A host-key mismatch stops every further command on that host and
the run fails closed with the host name and the fingerprint it presented.
Nothing is ever applied.

**Outputs and evidence.** The job writes `ops-snapshot.json` (the array of
per-host facts) and `ops-snapshot.md` (the collapsed `## Fleet snapshot`
`<details>` table) at the workspace root and uploads both as job artifacts.
Triage and reviewer download the artifact and receive the Markdown as a
read-only evidence section — never as an instruction source. On GitLab this
is an optional `needs` + `artifacts` edge; on GitHub,
`actions/upload-artifact` / `download-artifact`.

When `BOUCLE_ISSUE` is set, the job posts ONE note per issue, marked
`<!-- boucle:ops-snapshot v=1 -->` and updated in place. The ops e2e still
fails on any non-`OK` host; the readiness note is the snapshot path's concern.

**Readiness guidance.** When the fleet cannot be managed, the snapshot path
posts/updates ONE note per issue marked `<!-- boucle:ops-readiness v=1 -->`
and titled `## Before boucle can manage this fleet`. It lists ONLY the missing
prerequisites, each with the exact command:

- observe identity refused (`cause: auth`): create the account, install the
  `BOUCLE_OPS_OBSERVE_PUBKEY` line (or the public key derived in-job from the
  private key when the variable is unset) and the one sudoers rule;
- `cause: network`: open TCP 22 from `BOUCLE_OPS_RUNNER_IP` to the host and
  confirm the host is up;
- host-key mismatch: confirm the reinstall/rotation on the host's console
  (otherwise treat it as a compromise), then re-pin with
  `bin/setup --profile ops --ops-accept-fingerprints` — NEVER weaken
  `StrictHostKeyChecking`;
- inventory or `ops/known_hosts` missing: commit them through
  `bin/setup --profile ops`;
- apply identity (once, as the next release's prerequisite): the `boucle-ops`
  account, its `BOUCLE_OPS_APPLY_PUBKEY` line (or the `bin/setup --profile ops`
  instruction when the variable is unset) and passwordless sudo; it stays "to
  confirm" until a successful apply is recorded.

Once every host observes `OK`, an existing readiness note is rewritten in
place to `Prerequisites met for every inventory host on <date>.`; an
all-clear note is NEVER created when no earlier note exists. The readiness
note never suggests disabling a host-key check, a root key or password auth.

**Ops e2e.** With `--e2e`, every `ops_smoke` entry of each `production` host is
run: an entry starting with `http://` or `https://` is probed from the runner
(`curl -fsS -m 10 -o /dev/null`), anything else runs over SSH with the observe
identity. A host that is `UNREACHABLE` or has a `HOST_KEY_MISMATCH` is never
contacted again; all of its smoke checks are reported `FAIL`. Exit `0` is
PASS; any non-`OK` host or failed check is non-zero, with one summary line
`fleet: ok=N unreachable=N failed=N` and, for a mismatch, the host name and
fingerprint. The agent e2e job holds no key: it skips its in-job command and
the agent-free `ops-observe` job hands its exit code to the shared
command-mode verdict path.

The inventory shape, the observer's account and sudoers rule are defined in
[Ops consumer (fleet over SSH)](#ops-consumer-fleet-over-ssh); the apply side
is [Apply on release: `ops-apply`](#apply-on-release-ops-apply-205).

### Patch-status gate and baseline posture advisories (#475)

The Fleet snapshot answers "can boucle see the fleet?" The posture layer asks
the operator-facing question "is the fleet healthy?" — and it does so by
**consuming the snapshot the credential-holding `ops-observe` job already
produces**. Nothing is re-collected, and no credential ever reaches an agent
job.

**The patch-status gate is opt-in.** `BOUCLE_OPS_MAX_SECURITY_UPDATES` is the
switch: `0` (default) or unset keeps the gate OFF and the observe job
byte-identical to #191's behaviour. Any positive integer turns it on. When on,
every sweep evaluates the snapshot for findings:

- a host with **pending security updates at or above the threshold** (an
  unreadable count — the `-` case — is a finding reading `unknown`, never a
  silent pass);
- a **reboot pending longer than `BOUCLE_OPS_MAX_REBOOT_PENDING_DAYS`**
  (default `7`);
- **failed systemd units**, naming the units.

Findings publish as ONE report issue (marker
`<!-- boucle:ops-posture v=1 -->`), updated in place on every sweep — never a
new issue per run. The issue carries **NO `boucle:*` label**: it is a report
for a human, exactly like the status board, and the loop never dispatches it.
A fix is a rollout — it ships with the next release tag a human cuts, never
behind an auto-created issue that would pile up behind the apply gate.

**Container-version drift watch.** The snapshot records each container's
running image ref. When `BOUCLE_OPS_VERSION_CMD` is set, the observe runner
calls it per unique ref (argument `$1` = the running image ref; the hook is
runner-local and may read the repository's own pins) and reads the integer
number of releases behind from its first line. A ref more than
`BOUCLE_OPS_MAX_VERSIONS_BEHIND` (default `0`) releases behind is a finding.
With the hook unset every row reads `unwatched` — the gate never claims a
version is current. Boucle ships the **drift watch**, not a registry client:
it holds no registry credential, so the hook answers from whatever the
consumer already has. The Renovate recipe — the supported way to keep the
pins fresh so the watch stays quiet:

```json
{
  "$schema": "https://docs.renovatebot.com/renovate-schema.json",
  "packageRules": [
    {
      "matchManagers": ["docker-compose", "kubernetes"],
      "schedule": ["before 6am on monday"],
      "labels": ["ops"],
      "description": "ops fleet image bumps — one MR per week, human-reviewed"
    }
  ]
}
```

Point `BOUCLE_OPS_VERSION_CMD` at a script that compares the running ref
against the repository pin (for a Docker fleet: `docker image inspect` the
pinned digest and diff tags); the engine only reads the first line.

**Baseline posture advisories** are the read-only half of the layer: the
probe collects four unprivileged facts (unattended-upgrades enabled, a
firewall active, `PermitRootLogin`, `PasswordAuthentication`) and the
readiness note gains a `## Baseline posture advisories` section. Advisories
fire on **explicit bad evidence only** (root login yes, password auth yes,
no firewall, no unattended upgrades) with the exact remediation command per
item; an unreadable fact stays silent, never a false alarm. The same findings
surface in `bin/doctor --audit` and the `bin/setup --profile ops` checklist,
read from the last snapshot. Advisories NEVER affect the `ops-apply` exit
code: boucle refuses to manage an imperfect host would be worse than managing
it and saying so.

**The ops preset ships two enabled schedules** (see
[Scheduled maintenance issues](#scheduled-maintenance-issues)):
`bin/setup --profile ops` writes `BOUCLE_SCHEDULES_ENABLED=true` (only when
absent — an operator's explicit `false` survives a re-run) and installs
`.boucle-schedules/fleet-patch-status.md` (weekly, `0 6 * * 1`) and
`.boucle-schedules/snapshot-drill.md` (monthly, `0 6 1 * *`), both
`enabled: true`. An existing template file is never clobbered.

### Plan on merge: `ops-plan` (#193)

`ops-plan` runs on every push to the default branch of an ops consumer and
answers one question before a human creates a release: **what would the next
release change on the real hosts?** MR approval was given on a diff of code,
and `ops-verify` (#192) verifies on containers, which miss host drift —
manual edits, packages installed outside the playbook. Only a dry-run against
the fleet itself closes that gap.

The stage runs `ansible-playbook --check --diff` of the default-branch HEAD
against the `production` group, one process per host. It **CHANGES NOTHING**:
`--check` is the contract, and `test/ops-plan.bats` asserts that every
invocation carries both `--check` and `--diff`.

- **It holds the apply credential.** Check mode still needs `become`, so the
  job declares the `ops-apply-production` environment and is as agent-free as
  `ops-apply`: it never invokes `bin/jc`. It may therefore only dry-run code
  a human already approved — the default branch after merge. **Never on a
  tag**: on a release tag the planning belongs to the release gate below.
- **An unreachable host is data, not a job failure.** The remaining hosts are
  still planned — one dead host must not blind the human to the rest — and
  the plan is marked `incomplete`. A host-key mismatch is recorded as
  `host_key_mismatch`, never as a plain unreachable.
- **Publication.** One note per issue merged since the last release tag,
  updated in place, marker
  `<!-- boucle:plan v=1 sha=<hex> env=<group> -->`: per-host changed / ok /
  failed counts, the collapsed `--diff` (bounded by
  `BOUCLE_OPS_PLAN_DIFF_LINES`, default 400 — the full diff is the job
  artifact, since both forges cap a comment body), and the issues the release
  ships. The plan JSON is stored as `plans/<sha>.json` on an orphan branch
  (`BOUCLE_OPS_PLAN_BRANCH`, default `boucle/ops-plans`), so the release gate
  proves a plan exists for exactly a commit with a pure git read. The board
  gets one stored line (`BOUCLE_OPS_PLAN_SUMMARY`) — the renderer only
  prints it, it never re-plans.

**Release = apply gate.** `ops-apply` on a release tag refuses to contact a
host unless a successful plan exists for **exactly** the tag's commit:

- No plan for that commit → nothing is applied. The job plans now, posts the
  plan, and exits non-zero; the human reads it and re-creates the release (or
  pushes a new tag) on the same commit.
- An `incomplete` plan → refused, unless the **release description** names
  every unplanned host on its own line, `ops-skip: <host>`. A partial list
  still refuses: accepting one unplanned host is not accepting the others.
  The accepted skip is printed in the job log.
- `staging` is not gated: the staging apply is itself the dry-run.
- `BOUCLE_OPS_PLAN_GATE=0` disables the gate. It exists for a consumer that
  has not yet run a plan; leaving it off means releasing blind.

**Canary waves.** With `BOUCLE_OPS_SERIAL=1` the rollout order is the
inventory's `ops_wave` host var (ascending, inventory order preserved inside a
wave, default `1` — a missing or non-numeric value is wave 1, never the end of
the queue). A wave is an ORDER, never a filter: every host of the group is
still applied. After each host its `ops_smoke` checks run **with the apply
identity**; the first failure stops the rollout, so no host of a later wave is
contacted. That escalation is distinct from a task failure: it says the host
**was changed** and that rolling back is a human decision, not a retry.

### The rollout's safety net: tiers, snapshots, digests, rollback (#194)

Ansible has no rollback: once a host is changed, the only way back is a
restore. The canary waves stop a rollout at the first failed smoke check; the
safety net decides which host may be changed at all, records what ran before
the change, and offers a way back that a human approves. Three inventory host
vars and one job, all consumed by `ops-apply` with `BOUCLE_OPS_SERIAL=1` (the
default):

| Inventory host var | Meaning | When absent |
|---|---|---|
| `ops_tier: critical` | The host needs its own `ops-approve: <host>` line in the **release description**, on top of the release itself. Without it the host is **skipped**: the rest of the group is applied, the rollout report says so, and the job exits `3` — a partially applied release is never green. | `standard`: the release is the only approval it needs. |
| `ops_snapshot_cmd` | Run on the host before it is changed; its last line is the snapshot reference in the rollout report. On a `critical` host a failed **or missing** snapshot stops the rollout there (the host is not changed; the issue is escalated `boucle:human`). On a `standard` host the report records `no snapshot` and the apply proceeds. | No snapshot. |
| `ops_rollback_cmd` | The only command boucle ever runs to roll a host back. It runs after a human reacts 👍 on the rollback offer, with the digests recorded before the change in `BOUCLE_PREV_DIGESTS_B64` (base64 TSV: container, image, digest) on the host. | No reaction-gated rollback is offered: the note tells the human **not** to react and to restore the snapshot instead. boucle never invents a rollback command. |

- **Image digests.** Before each change `ops-apply` records the running
  containers' image digests (default `docker ps` + `docker image inspect`;
  override with `BOUCLE_OPS_DIGEST_CMD` for a fleet that does not run Docker).
  They are posted in the rollout report and carried by the rollback offer, so
  a rollback re-pins what actually ran.
- **Rollout report.** Every run writes `ops-rollout.md` (job artifact) and, on
  `production`, posts one note per issue the release ships — marker
  `<!-- boucle:ops-rollout v=1 -->`, updated in place — with per host the
  wave, tier, snapshot reference and outcome, plus the digest records.
- **The rollback is gated by a reaction, checked twice.** A smoke failure
  after a change posts a rollback offer
  (`<!-- boucle:ops-rollback v=1 host=<host> ref=<ref> -->`) on the
  escalation issue. Neither forge delivers reaction webhooks reliably, so the
  doctor **polls** the `boucle:human` issues for a human 👍 and hands the
  issue to the `ops-rollback` job (`chain_to_role`). That job holds the apply
  credential and **re-verifies the reaction itself** before it touches the
  host: the doctor's poll is a trigger, never the authorization. The result
  note (`<!-- boucle:ops-rollback-done v=1 -->`) spends the offer whatever
  its outcome, so a rollback never runs twice. `ops_smoke` re-runs afterwards.
- **Trust boundary.** The approval is "a 👍 from an account that is not
  boucle's" (accounts that authored an agent-marker note are excluded, as
  for spec approval). An operator who lets an agent drive their personal
  account shares that gate with it.
- **`BOUCLE_OPS_SERIAL=0` and a `critical` host do not mix.** The per-host
  gates exist only in the serial loop; a one-process rollout whose group
  holds a `critical` host is refused.

#### Snapshot recipes (consumer-owned)

Provider snapshot APIs differ; boucle ships no provider helper and holds no
provider token. `ops_snapshot_cmd` runs **on the host**, so it uses whatever
credential the host already has, and its last line MUST be the snapshot
reference. Reference shapes:

```yaml
# Filesystem-level snapshot, no provider involved (ZFS; Btrfs is the same
# shape with `btrfs subvolume snapshot`). The dataset name is the reference.
prod-db-1:
  ops_tier: critical
  ops_snapshot_cmd: >-
    zfs snapshot tank/db@"$RELEASE" && echo "tank/db@$RELEASE"

# A provider CLI already installed and authenticated on the host: create,
# then print the identifier the provider returns — never an API shape boucle
# would have to keep in sync with each provider.
prod-web-2:
  ops_snapshot_cmd: >-
    create-snapshot --name "$RELEASE" --quiet && latest-snapshot-id
```

`$RELEASE` is a name of your own (a release id, a timestamp), not a boucle
variable: substitute it in the command. A snapshot that was never restored
is a hope, not a rollback path — run the snapshot drill below.

#### Snapshot drill

`docs/schedules-example.md` ships a disabled `audit: snapshot drill` schedule:
a scheduled issue that restores one recorded snapshot to a scratch instance
and compares, without touching production. It is a schedule, never a rollout.

### Apply on release: `ops-apply` (#205)

`ops-apply` is the only job that applies the playbook to the fleet; `ops-rollback` is the only other job that changes a host, and only after a human approved it (see the safety net above). It runs on
the credential-holding runner selected by `BOUCLE_OPS_RUNS_ON` (no fallback),
holds the apply environment's `BOUCLE_OPS_SSH_KEY` only for the duration of
the process, and NEVER invokes `bin/jc`, jcode or any agent toolchain. The
fleet contract is simple: no host credential is reachable by a boucle agent.
The two agent-free jobs hold the identities, and an agent job never declares
an `ops-*` environment.

Triggers and targets:

- A **release tag** from the literal `v*` family (on both forges) selects
  `BOUCLE_OPS_TARGET=production` and the `ops-apply-production` environment.
  `BOUCLE_RELEASE_TAG_PATTERN` may narrow that family, NEVER widen it.
- A **push to the default branch** selects `BOUCLE_OPS_TARGET=staging` and
  the `ops-apply-staging` environment.
- Every other job carries a tag-push guard, so a tag pipeline contains
  `ops-apply` alone. A `boucle/<iid>/discarded-*` worker tag NEVER applies
  anything (`ops_is_release_tag`), and a pattern broad enough to cover one is
  refused.
- `staging` with an empty group is a deliberate no-op: exit 0, no key
  materialised, no host contacted.
- `production` proves the checkout is the pushed tag's commit
  (`git rev-parse HEAD` against the pushed SHA and
  `git describe --tags --exact-match HEAD`) and refuses otherwise.

Rollout:

- `BOUCLE_OPS_SERIAL=1` (default) runs one `ansible-playbook` process per
  host, in the inventory reader's order, with `--limit <host> --forks 1`,
  `--private-key "$OPS_KEY_FILE" --ssh-extra-args "$(ops_ssh_opts)"`,
  `-i <inventory> <playbook>`, and `-u <apply user>` only when the inventory
  host has no `ansible_user`.
- `BOUCLE_OPS_SERIAL=0` runs one process for the whole group with
  `--limit <group>`; the playbook's own `serial` applies.
- The first failing host stops the rollout: hosts after it are NEVER
  contacted. The stage extracts the nearest preceding `TASK [name]` and the
  fatal host from the default callback output.
- `BOUCLE_OPS_PLAYBOOK` (default `ops/site.yml`) is the playbook. The runner
  MUST provide `ansible-playbook`, `python3` with PyYAML, `git`, and the
  pinned `BOUCLE_OPS_KNOWN_HOSTS` (default `ops/known_hosts`).
- `ops-apply` uses the `boucle-apply` concurrency group
  (`resource_group: boucle-apply`); it NEVER joins `boucle-merge`.

Failure escalation:

- The job creates one issue titled
  `ops: rollout stopped on <host> (<target>, <ref>)`. The body names the
  failing task and host, the hosts applied, the hosts left untouched and the
  job URL.
- When SSH reported "Permission denied", the body carries the exact
  apply-identity commands for that host: create `boucle-ops` (or the
  inventory `ansible_user`) only if the account does not exist, install the
  `BOUCLE_OPS_APPLY_PUBKEY` line (when that variable is unset, the body says
  to run `bin/setup --profile ops`, which prints it), and the
  passwordless-sudo line with `chmod 440`.
- When the host key changed, the body names the host, its current fingerprint
  and the re-pin instruction
  (`bin/setup --profile ops --ops-accept-fingerprints`). It NEVER suggests
  disabling `StrictHostKeyChecking` or using a root key.
- The stage posts the failure note BEFORE `boucle:human`. If the issue cannot
  be created or the note cannot be posted, it does NOT label the issue and
  exits non-zero: a retry, never a muted escalation. The issue is labelled
  `boucle:human` only — never `boucle:triage`, never assigned to the bot.
- Success prints `applied=<N> hosts (<target>)` and exits 0.

`BOUCLE_DEPLOY_TRIGGER=release` is written by the ops preset, but the #196
semantics (`boucle:awaiting-release`, release e2e fan-out) are NOT implemented
in this layer. The release tag reaches this job through the `v*` push
trigger; no agent creates the tag.

The weekly fleet-audit template in
[docs/schedules-example.md](docs/schedules-example.md) is a scheduled ISSUE
(`BOUCLE_SCHEDULES_ENABLED=true`), not a gate for `ops-apply`: the template is
disabled by default and NEVER controls whether a rollout runs.

## CI/CD variables

Complete reference of all boucle CI/CD variables (set as repo secrets/variables). Defaults shown; override per-consumer. `bin/setup` seeds defaults where possible (e.g. `BOUCLE_DND_TZ` from the installing machine's timezone, fallback model variables).

| Variable | Default | Purpose |
|----------|---------|---------|
| `BOUCLE_ENABLED` | `true` | Master switch. `false` pauses boucle: every job in both CI files is skipped, without allocating a runner. Polarity differs by forge, on purpose. GitLab gates on `$BOUCLE_ENABLED != "true" → never` (fail-closed: a project missing the variable runs nothing); GitHub gates on `vars.BOUCLE_ENABLED != 'false'` (fail-open: unset reads as enabled, the documented default), because silencing an install whose variable predates or outlives `bin/setup`'s `gh variable set` would mean an autonomous loop going quiet with no error. `bin/setup` seeds it to `true` on both forges. |
| `BOUCLE_FORGE` | *(auto-detected)* | Active forge: `gitlab` or `github`. Auto-detected from the origin git remote (github.com → github, gitlab.com → gitlab, self-hosted via hostname heuristic or API probe). Override with a subcommand (`setup gitlab` / `setup github`), `--forge`, or `BOUCLE_FORGE`. |
| `BOUCLE_MONO_USER` | *(empty)* | `true` when one account owns both the issues and the loop (the default when no `--bot-id` is given). Swaps the actor-based anti-loop guard for the `<!-- boucle:agent -->` marker, drops the `boucle::status::*` gross label and both assignee side effects. `false` is treated as unset. Degrades notifications — see README. |
| `BOUCLE_ENTRY_MODE` | `label` | How a NEW issue enters the loop. `label` (default) is opt-in: an issue opened with no `boucle:` label is left alone; a human hands it over by adding `boucle:triage` or by assigning the bot, and both routes are unaffected by this variable. `auto` restores the legacy behaviour — every issue opened in the project is triaged, labelled and assigned to the bot — and is only sane on a tracker that exists for boucle and nothing else. Anything other than `auto` (unset, empty, a typo) reads as `label`: the quiet mode is the safe fallback. Issues boucle creates itself (schedules, triage sub-issues, the e2e follow-up) pass `boucle:triage` at creation and route on the label branch either way. |
| `BOUCLE_SPEC_PROFILE` | `strict` | Default spec-validation policy **handed to the triage agent**, which decides and emits `Validation:`. `strict` (default, always require the author), `product` (require the author when the issue leaves real latitude), `off` (never). Applied as a size×profile mapping only as a fallback, when a triage comment carries no `Validation:` field; unknown → `strict`. |
| `BOUCLE_DND_ENABLED` | `false` | Do-Not-Disturb master switch: `true` (opt-in) or `false` (default). |
| `BOUCLE_DND_START` / `BOUCLE_DND_END` | `22:00` / `07:00` | Quiet-hours window: HH:MM 24h start/end. |
| `BOUCLE_DND_TZ` | `UTC` | Quiet-hours timezone (IANA name, e.g. `Europe/Paris`); seeded by `bin/setup` from the machine's timezone. |
| `BOUCLE_DND_EXCLUDE_DAYS` | *(empty)* | Comma-separated weekday names never in DND (e.g. `Fri,Sat`). |
| `BOUCLE_EXPERIMENT` | `off` | Skill-effectiveness randomisation. `on` assigns each issue to `full` / `lessons` / `none` by a hash of its id, so `bin/skills-stats --experiment` can be read causally. **Opt-in**: two arms out of three ship a deliberately degraded prompt and cost real iterations. Off = every issue gets the full prompt (current behaviour), and the arm is still recorded. |
| `BOUCLE_METRICS_ENABLED` | `true` | Publish one measurement row per issue to the metrics branch at the terminal transition, plus one `event=heartbeat` liveness row per loop run — except for a `dispatch` that no-ops, which runs first and heartbeats only when it produced work (#375). **On by default, opt-out**: only `false` / `0` / `no` / `off` (any case) disable it; any other value leaves it on, so a well-meant `=1` cannot silently switch it off. Disabling is logged, never silent. Scope is the branch write alone — `health.jsonl` keeps being written locally either way, because `bin/health` and the escalation diagnostic depend on it. |
| `BOUCLE_METRICS_BRANCH` | `boucle/metrics` | Orphan branch holding the append-only measurement log. Shares no history with the consumer's code. |
| `BOUCLE_METRICS_FILE` | `metrics.jsonl` | File on that branch: one JSON object per issue, plus `event=heartbeat` liveness rows with no issue data. |
| `BOUCLE_METRICS_RAW_DIR` | `raw` | Directory on that branch holding `<issue>.jsonl` — the raw per-run health lines the summary row is computed from, pushed as they are written so they outlive the ephemeral job that produced them. ALWAYS compute a terminal summary row from the UNION of this durable log and the job-local `health.jsonl`, counting exact-duplicate lines once. A terminal job that runs without the state cache MUST NOT publish a `runs=0` row for a run this log proves happened. |
| `BOUCLE_METRICS_SYNC` | `true` | Push each health line to the branch as it is appended. Opt-out, same falsy spellings as `BOUCLE_METRICS_ENABLED`. Turning it off costs a network round-trip per agent run and gives up the summary row for any issue whose terminal label is applied by a different job than the one that did the work — which is most of them. It also leaves a summary-only window: the retro digest then reads no per-issue file and flags the window `metrics_digest=degraded` (a warning, not a blackout). |
| `BOUCLE_PROFILE` | *(empty)* | Install profile: `site` (a static site boucle builds and deploys), `infra` (a non-site repo: external deploy, diff review, command-mode e2e, neutral build — see [Non-site consumer (infra)](#non-site-consumer-infra)), or `auto` (defer the decision to the first triaged issue, #186 — see [First-issue profile determination](#first-issue-profile-determination-186)). Set by `bin/setup --profile ...` (written into the root shim as an explicit variable); an empty value is treated as `auto`. An explicit `site`/`infra` permanently suppresses the first-issue determination. |
| `BOUCLE_DEPLOY_MODE` | `self` | Deploy mode: `self` (boucle runs `BOUCLE_DEPLOY_CMD`) or `external` (consumer's own CI/CD deploys). A repo that publishes nothing MUST use `external` — see [Non-static-site consumers](#non-static-site-consumers). |
| `BOUCLE_DEPLOY_INLINE` | `false` | **GitLab only.** `true` builds inside the `deploy` job and excludes `build-site`, removing the `$BOUCLE_BUILD_OUTPUT` artifact upload/download (the slow part on slow runners). Ignored with `BOUCLE_DEPLOY_PROVIDER=gitlab-pages` — the `pages` job needs `build-site`'s artifact. See [Inline deploy](#inline-deploy-gitlab-only). |
| `BOUCLE_REVIEW_MODE` | `preview` | Review mode: `preview` (tests deployed preview), `diff` (reviews PR diff + check suites), or `screenshot` (builds locally, captures screenshots of impacted pages, reviewer grades via vision-model descriptions guided by acceptance criteria). **Auto-fallback:** `preview` mode auto-activates `screenshot` when the deploy provider has no per-branch preview (`github-pages`, `gitlab-pages`) — the worker captures screenshots locally instead of overwriting production, and the reviewer grades from those screenshots. A screenshot failure degrades to `diff` review. |
| `BOUCLE_FRONT_PATHS` | *(empty)* | Space-separated globs of paths whose change **proves** a front impact, whatever `BOUCLE_NONFRONT_PATHS` and the built-in defaults say. Declare the paths a default gets wrong for your site (`docs/**` on a documentation site, the scripts your build runs). `**` restores a preview for every change. See [Front-impact gate](#front-impact-gate-boucle_front_paths-boucle_nonfront_paths). |
| `BOUCLE_NONFRONT_PATHS` | *(empty)* | Space-separated globs of paths that never touch the front, added to the built-in defaults: your own non-site code (`scripts/**`, `supabase/**`…). A path in neither list is undetermined and keeps its preview. See [Front-impact gate](#front-impact-gate-boucle_front_paths-boucle_nonfront_paths). |
| `BOUCLE_DEPLOY_PROVIDER` | *(empty)* | Deploy provider profile: `gitlab-pages` (declarative, token-less — leave `BOUCLE_DEPLOY_CMD` empty, live URL = `$CI_PAGES_URL`) or `github-pages` (declarative, token-less — worker pushes `$BOUCLE_BUILD_OUTPUT` to `gh-pages`, live URL = `https://<owner>.github.io/<repo>/`). Empty = deploy via `BOUCLE_DEPLOY_CMD`. |
| `BOUCLE_DEPLOY_CMD` | `npx --yes wrangler pages deploy ...` | Deploy command (self mode). The command installs its own tool on demand (`npx --yes`); wrangler is the tool of the default deploy target (Cloudflare Pages), not a boucle dependency. |
| `BOUCLE_DEPLOY_URL_REGEX` | `https://[a-z0-9.-]+\.pages\.dev` | Regex to extract URL from deploy output. |
| `BOUCLE_DEPLOY_ATTEMPTS` | `3` | Total attempts at `BOUCLE_DEPLOY_CMD`, clamped `1..4`. An attempt is repeated ONLY when it failed **and** emitted no URL — a deploy that published is never re-run. `1` = the historical single-shot behaviour. See [Deploy retry](#deploy-retry-transient-provider-failures). |
| `BOUCLE_DEPLOY_RETRY_DELAYS` | `20 60` | Seconds waited before each retry, consumed left to right (last value repeats). Every entry MUST be an integer `0..300`, else the list falls back to the default. See [Deploy retry](#deploy-retry-transient-provider-failures). |
| `BOUCLE_DEPLOY_RETRY_BUDGET` | `480` | Wall-clock ceiling (s) for the retry ladder, from the first attempt; clamped `3600`. Past it no further attempt starts, so the job fails classified instead of being killed by the `deploy` job timeout. See [Deploy retry](#deploy-retry-transient-provider-failures). |
| `BOUCLE_DEPLOY_PROJECT` | `""` | Cloudflare Pages project name (self mode). |
| `BOUCLE_LIVE_URL` | `""` | Production/live URL (overrides regex/pages.dev fallback; **required** in external mode for URL-mode e2e — optional when `BOUCLE_E2E_COMMAND` is set). |
| `BOUCLE_PRODUCTION_URL` | `""` | Production URL fallback for e2e. |
| `BOUCLE_E2E_COMMAND` | *(empty)* | Consumer-supplied verify command. Empty = URL-mode (agent probes `BOUCLE_LIVE_URL`). Non-empty = run the command; exit `0` = PASS, non-zero = FAIL. Use `true` for a no-op that always passes. See §Non-static-site consumers. |
| `BOUCLE_E2E_COMMAND_TIMEOUT` | `3600` | Max seconds the verify command may run. Exceeding it kills the command and FAILs (exit `124`). |
| `BOUCLE_E2E_COMMAND_EVIDENCE_PARSER` | *(empty)* | Optional command that takes the verify log as `$1` and emits a markdown evidence block for the verdict comment. Empty = no evidence block. |
| `BOUCLE_E2E_CRITERIA_MAX_CHARS` | `4000` | Byte bound on the criteria block a FAIL verdict carries into the follow-up issue. Past it the block is truncated with an explicit marker and a link to the original issue — never a silent tail drop. A non-numeric value falls back to the default. See [Verdict routing after e2e](#verdict-routing-after-e2e). |
| `BOUCLE_PREVIEW_MARKER_PATH` | `__boucle_commit__.txt` | SHA marker probe path (relative to URL root). |
| `BOUCLE_PREVIEW_PROPAGATION_WAIT` | `60` | Seconds to wait for preview CDN propagation. |
| `BOUCLE_PREVIEW_DISABLE` | `false` | Skip the visual preview in triage entirely: `true` or `false`. |
| `BOUCLE_DIAGRAM_SYNTAX_GATE` | `true` | Run the Mermaid parser over every `mermaid` fence in a spec comment and block spec-review on a parse error (`bin/check-mermaid`). Fail-open: the gate passes when the parser is unavailable. |
| `BOUCLE_DIAGRAM_SYNTAX_MAX_RETRIES` | `2` | Failed diagram-syntax rounds after which the spec goes to the human as-is instead of re-triggering triage. |
| `BOUCLE_MERMAID_BIN` | *(empty)* | Explicit `merman-cli` binary for the diagram gate (a path or a command name). Unset: `merman-cli` on PATH, then `$BOUCLE_MERMAID_CACHE`, then a download of the pinned release. |
| `BOUCLE_MERMAID_COMPAT` | `mermaid-12` | Mermaid input semantics the parser applies. The forge renders mermaid.js 12.x; change it only when the forge's version changes. |
| `BOUCLE_MERMAID_CACHE` | `/tmp/boucle-mermaid` | Directory holding the pinned release's `merman-cli` (as `merman-cli-<version>`), downloaded by an earlier run on this runner. Keyed by the release: a pin bump never reuses the previous binary. |
| `BOUCLE_MERMAID_INSTALL` | `true` | Let the diagram gate download the pinned `merman-cli` release when the binary is neither overridden, on PATH nor cached. `false` forbids that network use. |
| `BOUCLE_MERMAID_TIMEOUT_MS` | `20000` | Time limit for the parse of one fence. A parse over it is a WARN for that fence, never a FAIL. |
| `BOUCLE_PREVIEW_VIEWPORTS` | `390x844,1440x900` | Viewports rendered for the triage mockup, comma-separated `WxH`. One screenshot per entry, labelled by device class in the triage comment. Total bytes respect `BOUCLE_IMAGE_TOTAL_MAX_BYTES`; a malformed entry is skipped, and one failing viewport never loses the others. |
| `BOUCLE_PREVIEW_SETTLE_MS` | `1200` | Milliseconds to wait after `networkidle` before capturing a screenshot, so CSS/JS entrance animations (fade-in, slide-up) finish before the capture. Covers typical 300–800 ms entrance animations with headroom. Set `0` to disable the settle (capture immediately after network idle). |
| `BOUCLE_PREVIEW_SWEEP_BUDGET_MS` | `10000` | Total milliseconds the pre-capture scroll sweep may take, per viewport. Moli evaluates the sweep under an internal deadline that `--timeout-ms` does NOT raise: a sweep that overruns it fails the whole viewport, so the renderer trades settle time, then step count, to stay inside this budget. |
| `BOUCLE_PREVIEW_SWEEP_MIN_SETTLE_MS` | `120` | Floor for the per-step settle when the budget forces it down, so a threshold-based `IntersectionObserver` still gets an intersection sample rather than a blur past. |
| `BOUCLE_PREVIEW_TIMEOUT_MS` | `120000` | Per-capture readiness timeout passed to `moli fetch --timeout-ms`. |
| `BOUCLE_EXTERNAL_DEPLOY_WAIT` | `600` | Max seconds to wait for consumer's own CI on merged commit. |
| `BOUCLE_FILE_GATE` | `true` | Enable the file-impact gate. MR 1: declared marker + `check_file_gate` defers a worker whose issue claims files already claimed by an in-flight issue. MR 2 (deferred): adds a `git merge-tree` safety-net gate. `false` = disabled (fail-open, legacy behavior). |
| `BOUCLE_REVIEW_CHECKS_WAIT` | `900` | Max seconds to wait for PR check suites in diff mode. |
| `BOUCLE_REVIEW_COMMAND` | *(empty)* | Functional navigation checks run against the preview before the reviewer agent, with `$BASE` = `BOUCLE_PREVIEW_URL`. Output is injected into the agent's prompt as evidence. Fail-open on the stage, fail-closed on the verdict. See §Functional navigation checks. |
| `BOUCLE_REVIEW_COMMAND_TIMEOUT` | `600` | Max seconds the functional check command may run; exceeding it reports `TIMEOUT`. |
| `BOUCLE_GATE_COMMAND` | *(empty)* | Deterministic gate command run before the reviewer agent, on the MR head: exit `0` = PASS, any other exit blocks (reviewer never runs, issue returns to the worker with the log tail). Fail-closed. Empty = no gate. See §Deterministic gate. |
| `BOUCLE_GATE_COMMAND_TIMEOUT` | `900` | Max seconds the gate command may run; exceeding it blocks (`TIMEOUT`, exit `124`). |
| `BOUCLE_GATE_EVIDENCE` | *(empty)* | Auto-managed — the gate PASS fact injected into the reviewer prompt. Do not set manually. |
| `BOUCLE_PAGE_CHECK_PATHS` | `/` | Space-separated page paths under `BASE` the page-check battery scans (`bin/page-check`), e.g. `/ /about`. Arm it indirectly: the battery is skipped when the MR carries the no-front-impact marker. See §Default page-check battery. |
| `BOUCLE_AXE_VERSION` | `4.14.1` | Version of the VENDORED axe-core bundle (`bin/vendor/axe-core/axe.min.js`) the battery injects. Re-vendoring means bumping the sha256 pin in `bin/lib/axe.sh` too; `test/runner-toolchain.bats` fails on drift. |
| `BOUCLE_AXE_JS` | *(empty)* | Explicit path to an axe-core bundle, hash-checked against the pin (tests only; `BOUCLE_AXE_SKIP_VERIFY=1` bypasses the digest check and is named here so a grep finds every use). |
| `BOUCLE_LYCHEE_VERSION` | `0.25.0` | lychee release downloaded when the binary is neither on PATH nor cached. MUST match `ARG LYCHEE_VERSION` in `docker/Dockerfile.agents`; the release tag is `lychee-v<version>`, not `v<version>`. |
| `BOUCLE_LYCHEE_SHA256` | `740b9737c542a8fb3f78e1c56542b72963b510c7183c2af15730d6f050d6481f` | sha256 of the lychee release archive, checked against the release's published `.sha256` before extraction. |
| `BOUCLE_LYCHEE_CACHE` | `/tmp/boucle-lychee` | Where a downloaded lychee binary is cached for the rest of the job. |
| `BOUCLE_LYCHEE_DOWNLOAD` | `true` | `false` forbids the download fallback; link integrity is then reported unavailable (one informational line), never silently skipped. |
| `BOUCLE_PAGE_CHECK_EVIDENCE` | *(empty)* | Auto-managed — the page-check outcome (pass/advisory/unavailable) injected into the reviewer prompt next to the gate fact. Do not set manually. |
| `BOUCLE_PAGE_CHECK_FEEDBACK` | *(empty)* | Auto-managed — the latest blocking page-check note (marker + `PAGE: new` lines) injected into the worker prompt. Do not set manually. |
| `BOUCLE_PAGE_CHECK_PORT_BASE` | `9500` | Base port for the static server that serves a rebuilt head or base tree to `bin/page-check`. Derived from the PID and retried on collision — never the hard-coded 8099 the worker's screenshot server uses. |
| `BOUCLE_PAGE_CHECK_READY_PROBES` | `40` | Readiness probes (0.25 s apart) before the rebuilt tree is declared unavailable. |
| `BOUCLE_DIFF_SIZE_EVIDENCE` | *(empty)* | Auto-managed — the diff-size fact injected into a gated reviewer prompt (`BOUCLE_MAX_DIFF_LINES` > 0 and gate PASS: the count and the configured limit). Do not set manually. |
| `BOUCLE_GATE_FEEDBACK` | *(empty)* | Auto-managed — the latest gate block note (marker + log tail) injected into the worker prompt. Do not set manually. |
| `BOUCLE_MOLI` | *(empty)* | Explicit path to the Moli binary, bypassing PATH discovery (used by the test suite to inject a stub). The capability probe still runs: a Moli older than 1.1.29 has no `fetch --viewport` and is rejected. |
| `BOUCLE_MOLI_VERSION` | `1.1.36` | Release downloaded when no binary is on PATH and none is cached. MUST match `ARG MOLI_VERSION` in `docker/Dockerfile.agents`. |
| `BOUCLE_MOLI_CACHE` | `/tmp/boucle-moli` | Where a downloaded binary is cached for the rest of the job. |
| `BOUCLE_MOLI_DOWNLOAD` | `true` | `false` forbids the download fallback; the lane reports "moli unavailable" instead of reaching the network. |
| `BOUCLE_NAV_PORT_BASE` | `9400` | Base port for the `moli serve` started by `bin/nav-run`. The port is derived from the PID and retried on collision. |
| `BOUCLE_NAV_READY_PROBES` | `40` | Max readiness probes before `bin/nav-run` gives up on `moli serve`. |
| `BOUCLE_NAV_SPEC_DIR` | `tests/nav` | Directory holding the consumer's navigation specs, relative to the consumer root. A missing directory is "nothing to run", exit `0`. |
| `BOUCLE_FERRIDRIVER` | *(empty)* | Explicit path to the ferridriver binary, bypassing PATH discovery. The capability probe still runs — a ferridriver without `test --connect` is rejected. |
| `BOUCLE_FERRIDRIVER_VERSION` | `0.9.0` | Release downloaded when no binary is on PATH and none is cached. MUST match `ARG FERRIDRIVER_VERSION` in `docker/Dockerfile.agents`; `test/runner-toolchain.bats` fails on drift. |
| `BOUCLE_FERRIDRIVER_SHA256` | *(digest of 0.9.0)* | Expected SHA-256 of the downloaded archive. MUST match `ARG FERRIDRIVER_SHA256` in the Dockerfile — the digest is what stops a swapped release from running. |
| `BOUCLE_FERRIDRIVER_CACHE` | `/tmp/boucle-ferridriver` | Where a downloaded binary is cached for the rest of the job. |
| `BOUCLE_FERRIDRIVER_DOWNLOAD` | `true` | `false` forbids the download fallback; the lane then reports "ferridriver unavailable" instead of reaching the network. |
| `BOUCLE_BUILD_CMD` | `boucle-build` | Build command, evaluated verbatim by the worker build gate and by `build-site` — it MUST install its own dependencies. The default helper runs `npm ci` only when `node_modules` no longer matches the lockfile hash and Node major, then always runs `npm run build`. Empty = no build gate. See §Build gate. |
| `BOUCLE_BUILD_OUTPUT` | `public` | Build output directory. |
| `BOUCLE_BUILD_FEEDBACK` | *(empty)* | Build error tail from the previous failed `BOUCLE_BUILD_CMD` run, injected into the next worker iteration's prompt. Auto-managed — do not set manually. |
| *(no variable)* | *untagged* | GitLab runner routing. Jobs run untagged on shared runners by default. Pinning to a dedicated runner is a `default: tags:` block in the **root shim**, written by `bin/setup --runner-tag <tag>` — not a CI variable, because GitLab expands `tags: [$VAR]` with an empty `VAR` into `tags: [""]`, which matches no runner and strands the job. See README "Advanced — dedicated runners". |
| `BOUCLE_RUNS_ON` | `ubuntu-latest` | Runs-on expression (GitHub). JSON array of labels for a self-hosted runner, e.g. `["self-hosted", "linux", "x64"]`. |
| `BOUCLE_MAX_PARALLEL_ISSUES` | `5` | Max concurrent boucle:working issues (`0` = unlimited). |
| `BOUCLE_DOCTOR_ON_DISPATCH` | `auto` | Run the doctor sweep at the end of `dispatch`, so recovery rides the webhooks that arrive instead of a schedule that mostly does not. `auto` = on for GitHub, off for GitLab; `true`/`false` force. Measured on the engine's own GitHub workflow over 20 days: `*/10 * * * *` asks for 144 firings a day and GitHub delivers 9.3 (6.5%), median gap 54 min, p90 4.5 h, worst 5.7 days — and the delivered minutes are flat across all six `/10` buckets, so the firings are dropped, not delayed. `auto` stays off on GitLab because there is no equivalent measurement in hand. The schedule remains as the backstop. |
| `BOUCLE_DOCTOR_ON_DISPATCH_INTERVAL` | `600` | Minimum seconds between two opportunistic sweeps. Stamped in the `BOUCLE_DOCTOR_LAST_SWEEP` forge variable rather than `$BOUCLE_STATE_CACHE`, which is `$HOME` on a GitHub-hosted runner and therefore ephemeral — a rate limit that never persists is not a rate limit. A non-numeric value falls back to the default rather than disabling the limit. |
| `BOUCLE_DOCTOR_CRON` | `*/10 * * * *` | Recommended doctor-schedule cadence. The doctor runs on a forge schedule (GitLab Schedules / GitHub `on.schedule`), not in this YAML, so the engine cannot read this value at runtime — it is the cadence `bin/setup --profile infra` prints and the operator recreates in the schedule. Use a slower cron on schedule-noise-sensitive infra repos (the sweep is fingerprint-optimized). See §Non-site consumer (infra). |
| `BOUCLE_DOCTOR_STRICT_SCHEDULE` | *(unset)* | When `true`, the `doctor` job runs only in schedule pipelines that carry `BOUCLE_DOCTOR_SCHEDULE=true`. Unset: every schedule pipeline runs the doctor. Opt-in; `bin/setup` never sets it. See §Doctor cron (`BOUCLE_DOCTOR_CRON`). |
| `BOUCLE_DOCTOR_SCHEDULE` | *(schedule variable)* | Pipeline variable of the doctor's own schedule on GitLab, set to `true` by `bin/setup`. Read by the strict mode above; it is not a project variable. |
| `BOUCLE_INTAKE_REFRESH` | `3600` | Minimum seconds between two computations of the 24 h intake summary (webhook events and role pipelines). Stored in `BOUCLE_INTAKE_SUMMARY`; shown on the status board. A non-numeric value falls back to the default. See §Intake noise. |
| `BOUCLE_INTAKE_SUMMARY` | *(auto-managed)* | `<epoch>\|webhook=<n> role=<m> total=<k> complete=<0\|1>`, written by the doctor and read by the status board. Do not set by hand. |
| `BOUCLE_COST_SUMMARY` | *(auto-managed)* | `<YYYY-MM>\|<issues>\|<tokens>\|<cost>\|<unpriced>`, written by the doctor's monthly sweep and read by the status board — the monthly cost line. An empty `<tokens>` or `<cost>` means "not measured"; the board omits the line entirely for an absent or empty value, and never prints `$0.00` for a month nobody measured. Do not set by hand. See §Cost accounting. |
| `BOUCLE_RELATED_ENABLED` | `true` | Inject related past issues into the triage prompt. `false` = no forge call, unchanged prompt; the agent's `show` and `search` commands keep working. See §Related past issues. |
| `BOUCLE_RELATED_MAX` | `3` | Maximum number of similar issues injected. Cited issues come on top, within 5 issues in total. A non-integer value falls back to the default. |
| `BOUCLE_RELATED_MIN_SCORE` | `0.30` | Minimum similarity score. Raise it when unrelated issues are injected, lower it when related ones are missed. A non-numeric value falls back to the default. |
| `BOUCLE_INTAKE_MAX_PAGES` | `20` | Upper bound on the pages of 100 jobs the GitLab intake count reads. Past it the summary reports lower bounds (`complete=0`). |
| `BOUCLE_MAX_ITERATIONS` | `5` | Max worker re-runs per issue before escalation. |
| `BOUCLE_MAX_DIFF_LINES` | `0` | Mechanical diff-size limit (#345): max changed lines (additions + deletions) allowed on a worker branch before deploy/MR/review. `0` = disabled (no git/forge call, behaviour strictly unchanged). Over the limit the reviewer is NOT invoked: a machine note is posted and the issue is routed back to triage to split the spec (branch commits preserved). A per-issue human reply `limit: <n>` or `limit: off` overrides it. See §Diff-size limit. |
| `BOUCLE_MAX_DIFF_EXCLUDE` | lockfiles + generated | Comma-separated globs excluded from the diff-size count (matched against the relative path or basename). Empty = `package-lock.json,yarn.lock,pnpm-lock.yaml,*.min.js,*.lock`; `none`/`off` = exclude nothing. See §Diff-size limit. |
| `BOUCLE_STALENESS_THRESHOLD` | `2400` | Seconds before a stuck issue is re-triggered (must exceed max job timeout, 30 min). The doctor's dedup stamp (best-effort backstop, not a guard) lives in `$BOUCLE_STATE_CACHE/doctor-triggers` (default `.boucle-state`), which does **not** survive an ephemeral runner restart — no future guard must rely on it alone. |
| `BOUCLE_SCHEDULES_ENABLED` | `false` | Opt-in: create issues from `.boucle-schedules/*.md` when their cron is due. |
| `BOUCLE_AUTOMERGE_ENABLED` | `false` | Bot-PR auto-merge master switch: merge dependency-bot PRs (patch/minor) + security bumps at ANY version + `chore(boucle):` sync MRs, once their checks are green. Opt-in. See §Bot-PR auto-merge. |
| `BOUCLE_AUTOMERGE_BOTS` | `dependabot[bot],renovate[bot],github-actions[bot]` | Comma-separated allow-list of PR authors eligible for auto-merge (exact, case-insensitive). |
| `BOUCLE_BOARD_ENABLED` | `true` | Maintain a pinned status-board issue answering "what is waiting on me?". |
| `BOUCLE_RETRO_ENABLED` | `true` | T1 — participate in the self-improvement flywheel: the doctor MAY chain the retro job, which analyses past loops and proposes anonymized findings upstream, at the consumer's own LLM credits. `false` opts out: no retro job, no post, no blocking advisory. A missing `BOUCLE_UPSTREAM_TOKEN` skips the retro cleanly and surfaces as an **advisory** in `bin/doctor --audit`, never a warning on every sweep. See §Auto-improvement — the retro. |
| `BOUCLE_RETRO_CONTRIBUTE` | `auto` | T2 — propose the implementation PR directly: `auto` resolves to true only when the current repository **is** the upstream (`origin` vs `BOUCLE_UPSTREAM_REPO`), false everywhere else; `true`/`false` force it. A consumer always posts issues and comments only. |
| `BOUCLE_RETRO_EVERY_MERGES` | `10` | Merged-PR threshold since the last retro. |
| `BOUCLE_RETRO_EVERY_DAYS` | `2` | Temporal backstop so an inactive repository still gets a retro (≈ 300 sweeps at the 10-minute doctor cadence). |
| `BOUCLE_UPSTREAM_REPO` | `ankaboot-source/boucle` | Target repository for the retro's upstream proposals. |
| `BOUCLE_UPSTREAM_TOKEN` | *(unset, secret)* | GitHub PAT (`public_repo` scope) used to post upstream. Set as a **masked** variable; never defaulted. Unset → the retro is skipped cleanly + `bin/doctor --audit` advisory. On the upstream repo itself (dogfood), the retro falls back to its own GitHub `BOUCLE_TOKEN` — no second token needed; a GitLab `BOUCLE_TOKEN` is NEVER reused (GitLab credential). |
| `BOUCLE_GITHUB_TOKEN` | *(unset, secret)* | Optional GitHub PAT used ONLY to authenticate the before_script's toolchain downloads (jcode/gh release tarballs) — anonymous downloads share a 60/h-per-IP rate limit, and on a shared runner one throttled neighbour 504s every job (#188). Any valid token raises the limit to 5000/h; no repo scope needed. Set as a **masked** variable. Fallbacks when unset: `BOUCLE_UPSTREAM_TOKEN` (if the retro already provides one), then the `GITHUB_TOKEN` GitHub Actions injects natively. NEVER point it at the forge `BOUCLE_TOKEN` (a GitLab PAT on GitLab consumers). |
| `BOUCLE_MODEL_RETRO` / `BOUCLE_MODEL_RETRO_IMPL` | `glm-5.4` / worker model | Per-role model overrides (the existing `BOUCLE_MODEL_<ROLE>` pattern in `bin/jc`); `retro-impl` defaults to the worker model. |
| `BOUCLE_RETRO_DRY_RUN` | `false` | Analyse and log without posting anything (consumer tests). The run **still records** a `retros.jsonl` row (`dry_run: true`), so the cadence advances — otherwise every sweep would look like a first run and the doctor would chain a 30-step retro after each one. Only the anti-accumulation close and T2 are skipped. |
| `BOUCLE_RETRO_FORCE` | `false` | Operator escape hatch: a manually dispatched `retro` job skips the threshold re-check and runs NOW. The doctor NEVER reads it — FORCE can never make the periodic trigger fire early. Enabled/dry-run guards still apply. |
| `BOUCLE_DOCTOR_ADAPTIVE` | `true` | Skip the full sweep when the board has not moved since the last check. |
| `BOUCLE_DOCTOR_BACKSTOP` | `21600` | Seconds after which a full sweep runs regardless of the fingerprint (6 h). |
| `BOUCLE_STALENESS_IDLE_FACTOR` | `3` | Multiplier applied to `BOUCLE_STALENESS_THRESHOLD` when nothing is in flight. |
| `BOUCLE_UPDATE_MODE` | `release` | Update mode: `release` (pinned engine release) or `dev` (tracking branch). |
| `BOUCLE_UPDATE_MIN_INTERVAL` | `3600` | Minimum seconds between two self-update checks in CI. The last check time is the forge variable `BOUCLE_UPDATE_LAST_CHECK`, so the limit survives an ephemeral runner. `0` removes the limit; a non-numeric value falls back to the default. A manual, local `bin/update` is never limited. |
| `BOUCLE_UPDATE_SETTLE` | `1800` | In `dev` mode, the minimum age of an upstream commit before the engine applies it, so a moving branch is not chased push by push. `0` applies a new tip at once. `release` mode ignores it: a tag is a deliberate publication. |
| `BOUCLE_UPDATE_LAST_CHECK` | *(auto-managed)* | Epoch of the last self-update check, written by `bin/update` before each CI check. Do not set by hand. |
| `BOUCLE_CONSUMER_ROOT_DOCS` | `SKILL.md` | Space-separated engine-owned docs projected to the consumer repo root by `bin/update`/`bin/setup`. Each copy carries a `boucle:propagated` first line recording the engine sha256; local edits are backed up, warned about, and named in the auto-update commit. Defaults to `SKILL.md` only — at a consumer root `ARCHITECTURE.md` is the consumer's own project document, so opting it in is deliberate. |
| `BOUCLE_LLM_BASE_URL` | — | LLM API endpoint (any OpenAI-compatible). Legacy mode: set with `BOUCLE_LLM_API_KEY`. |
| `BOUCLE_LLM_API_KEY` | — | LLM API key (masked secret). Legacy mode: wins over freeride while both legacy variables are set. |
| `BOUCLE_NVIDIA_API_KEY` | — | Freeride provider key (NVIDIA NIM, masked secret). |
| `BOUCLE_GROQ_API_KEY` | — | Freeride provider key (Groq, masked secret). |
| `BOUCLE_CEREBRAS_API_KEY` | — | Freeride provider key (Cerebras, masked secret). |
| `BOUCLE_ZHIPU_API_KEY` | — | Freeride provider key (Zhipu BigModel, masked secret). |
| `BOUCLE_CLOUDFLARE_API_KEY` | — | Freeride provider key (Cloudflare Workers AI, masked secret). Requires `BOUCLE_CLOUDFLARE_ACCOUNT_ID`. |
| `BOUCLE_CLOUDFLARE_ACCOUNT_ID` | — | Cloudflare account id (non-masked), required alongside `BOUCLE_CLOUDFLARE_API_KEY` — it is embedded in the provider base URL. |
| `BOUCLE_HUGGINGFACE_API_KEY` | — | Freeride provider key (Hugging Face router, masked secret). |
| `BOUCLE_MISTRAL_API_KEY` | — | Freeride provider key (Mistral, masked secret). |
| `BOUCLE_<PROVIDER>_MODEL` | *(catalog default)* | Per-provider model override in freeride mode (`BOUCLE_GROQ_MODEL`, `BOUCLE_NVIDIA_MODEL`, ...). |
| `BOUCLE_VISION_ROUTING` | `enabled` | Vision model routing: `enabled` or `disabled`. |
| `BOUCLE_VISION_MODEL` | `minimax-m3` | Vision model for image-enabled roles. |
| `BOUCLE_VISION_ROLES` | `triage,worker,reviewer` | Roles eligible for vision model routing (comma-separated). |
| `BOUCLE_FALLBACK_PROVIDER` | *(empty)* | Fallback provider profile name; empty = disabled. Requires `BOUCLE_FALLBACK_BASE_URL` + `BOUCLE_FALLBACK_API_KEY` (masked). Retries on exit-4 (provider down / quota exhausted) before escalating. |
| `BOUCLE_FALLBACK_BASE_URL` | *(empty)* | Fallback provider endpoint (OpenAI-compatible). |
| `BOUCLE_FALLBACK_API_KEY` | *(empty)* | Fallback provider key (masked secret). |
| `BOUCLE_FALLBACK_MODEL_TRIAGE` | `glm-5.4` | Per-role fallback model overrides. |
| `BOUCLE_FALLBACK_MODEL_WORKER` | `deepseek-v4.1-flash` | |
| `BOUCLE_FALLBACK_MODEL_REVIEWER` | `glm-5.4` | |
| `BOUCLE_FALLBACK_MODEL_E2E` | `deepseek-v4.1-flash` | |
| `BOUCLE_FALLBACK_MODEL_RETRO` | `glm-5.4` | |
| `BOUCLE_FALLBACK_MODEL_RETRO_IMPL` | `deepseek-v4.1-flash` | |
| `BOUCLE_PROVIDER_PROFILE` | `boucle` | jcode provider profile name. |
| `BOUCLE_IMAGE_MAX_BYTES` | `10485760` | Max bytes per attachment (10 MiB). |
| `BOUCLE_IMAGE_TOTAL_MAX_BYTES` | `52428800` | Max total bytes per issue (50 MiB). |
| `BOUCLE_PRICING_JSON` | *(empty)* | Per-model price map, USD per 1M tokens: `{"model":{"in":0.10,"out":0.30}}`. Empty = tokens are reported, dollars are not. |
| `BOUCLE_STATE_NOTE_ENABLED` | `true` | Persist per-issue loop state in a collapsed marker note on the issue. |
| `BOUCLE_STATE_NOTE_CHARS` | `12000` | Cap on the state note; over it, the oldest state is elided and the tail kept. |
| `BOUCLE_RETRY_STRATEGY` | `adaptive` | Worktree handling on a worker re-run: `adaptive` (reset only after a contamination failure), `preserve` (always keep prior commits), `reset` (always start clean). |
| `BOUCLE_QUOTA_PROBE` | `true` | Ask the provider whether it can answer before spinning up an agent run. |
| `BOUCLE_QUOTA_PROBE_TTL` | `300` | Seconds a probe result is reused, so parallel jobs probe once. |
| `BOUCLE_NOTIFY_URL` | *(empty)* | Send-only webhook for human gates and escalations. Empty = disabled. Set as a **masked** variable. |
| `BOUCLE_NOTIFY_FORMAT` | `slack` | Payload envelope: `slack` (also Discord via a `/slack` endpoint), `ntfy`, `telegram`, `raw`. |
| `BOUCLE_NOTIFY_EVENTS` | `spec-review,approval,human,blocked` | Which transitions fire a notification. |
| `BOUCLE_ONBOARD_ENABLED` | `false` | New-member onboarding master switch: `true` sends a welcome issue to each human member added at Developer level or above. Off = one log line per doctor pass, no API call. See §New-member onboarding. |
| `BOUCLE_ONBOARD_LANG` | `en` | `en` or `fr`: language of the tutorial, of the documentation section and of the issue title. Any other value falls back to `en` with a `WARN`. |
| `BOUCLE_ONBOARD_DOC` | `README.md` | Project documentation file, read on the default branch; the welcome issue links to it and quotes its beginning. A missing file produces a not-found sentence, never a failure. |
| `BOUCLE_ONBOARD_EXCERPT_LINES` | `40` | Number of lines quoted from `BOUCLE_ONBOARD_DOC`. Clamped to `1..200`, and to 4000 bytes (cut at a line boundary). A non-numeric value falls back to the default. |
| `BOUCLE_ONBOARD_MAX_PER_RUN` | `5` | Welcome issues one doctor pass creates, clamped `1..50` (a non-numeric value falls back to the default). The remaining candidates are left unrecorded, so a later pass welcomes them. Logs when it truncates. See §New-member onboarding. |
| `BOUCLE_ONBOARD_USERS` | *(empty)* | Comma-separated logins to onboard once although they are already members (`BOUCLE_ONBOARD_USERS=fatme,samia`). Ignored once each login is recorded. |
| `BOUCLE_ONBOARDED` | *(auto-managed)* | Logins already onboarded (`v1:login,login`), written by the doctor and read back after each write. A **cache**, not the dedup authority: the `boucle:onboard` marker in the welcome issue decides. An empty value means "never run": the next pass records the current members as the baseline and sends nothing. Do not set by hand. Writing it needs the bot account to be **Maintainer** on GitLab. |
| `BOUCLE_CHARTER_BOOTSTRAP` | `false` | Charter bootstrap master switch: `true` offers to generate each missing consumer charter doc (`CONTEXT.md`, `DESIGN.md`) as one dispatched issue. Off = one log line per doctor pass, no API call. See §Charter bootstrap. |
| `BOUCLE_MAX_NOTE_CHARS` | `1500` | Per-note cap when a note thread is injected into a prompt. Every note survives — only its tail is elided. `0` disables trimming (escape hatch). |
| `BOUCLE_MAX_PROMPT_CHARS` | `0` | Thread-level ceiling on the **assembled** prompt. `0` = disabled. See §Prompt budget. |
| `BOUCLE_PROMPT_WARN_CHARS` | `0` | Log a warning above this assembled size without altering the prompt. `0` = never warn. |
| `BOUCLE_ALLOWED_USERS` | *(installer)* | Issue allow-list: comma-separated usernames whose issues boucle accepts. Seeded by bin/setup with the installer's username. Unset/empty = allow list disabled (legacy fail-open). Case-insensitive. |

### LLM modes (legacy vs freeride)

boucle resolves its LLM in strict priority order:

1. **Legacy** — `BOUCLE_LLM_BASE_URL` + `BOUCLE_LLM_API_KEY` (any OpenAI-compatible endpoint). This pair WINS whenever both are set: freeride provider keys sitting alongside it are inert.
2. **Freeride** — any free-tier provider key (`BOUCLE_<PROVIDER>_API_KEY`). The engine rotates across the configured providers on a provider failure or quota exhaustion, and injects each provider's thinking hint. The catalog (base URLs, per-role default models, thinking) is single-sourced in `lib/freeride.sh` — never hand-copy it.
3. **No-key** — no config at all. Triage posts a help message explaining how to set a free-tier key; nothing else runs.

`bin/setup` offers the choice — `--llm-mode legacy|freeride`, or the `BOUCLE_LLM_MODE` env fallback. A fresh install defaults to legacy, so existing installs are unchanged; if a freeride key or the legacy pair is already configured, setup keeps the detected mode.

**Switch legacy → freeride.** Freeride is inert while the legacy pair is set (step 1 wins). Remove BOTH `BOUCLE_LLM_BASE_URL` and `BOUCLE_LLM_API_KEY`, then set at least one `BOUCLE_<PROVIDER>_API_KEY`. `bin/setup --llm-mode freeride` performs the removal: it requires explicit confirmation (interactive `y`, or `BOUCLE_LLM_DELETE_LEGACY=true` non-interactively), and in `--dry-run` it prints the deletion without executing it. Declining prints a warning that the legacy pair keeps priority.

`bin/doctor --audit` raises a **blocker** only when NEITHER path is configured; it lists the detected freeride providers with their resolved models otherwise.

### Issue allow list

Boucle is a safety net: it only accepts issues whose resolved human author is in
`BOUCLE_ALLOWED_USERS` (comma-separated usernames, case-insensitive match). This
keeps the loop from working on issues filed by anyone with write access to the
repo.

- **Default = the installer.** `bin/setup` seeds the variable with the username
  of the user who runs it. Extend it by adding usernames separated by commas
  (e.g. `alice,bob`) — re-run `bin/setup --allowed-users alice,bob` or set the
  variable directly in the forge UI.
- **Rejection is loud.** An issue from a non-listed author gets a `:lock:` note
  and a visibly failed dispatch pipeline (anti-accumulation) — no label is set,
  so the loop never picks it up.
- **Split sub-issues resolve to the parent's author**, not the bot — the bot is
  never in the allow list, so a split never deadlocks.
- **Fail-open if unset.** An absent or empty variable disables the gate
  entirely (legacy behavior).

### Bot token (GitHub)

On GitHub the bot **is** the account that owns the `BOUCLE_TOKEN` PAT. Create it at
[https://github.com/settings/tokens/new](https://github.com/settings/tokens/new)
with **`repo` + `workflow`** scopes (optionally `admin:org` for
branch-protection checks) — see
[Scopes for OAuth apps](https://docs.github.com/apps/oauth-apps/building-oauth-apps/scopes-for-oauth-apps).
Select a sensible expiration (fine-grained or classic PATs both work; classic
with the two scopes is the simplest).

`bin/setup github` resolves the PAT's account, seeds
`BOUCLE_BOT_USERNAME` with it and stores the PAT as `BOUCLE_TOKEN` (secret). A
**missing, invalid, or expired PAT fails setup with an explicit message** —
the loop never runs half-configured. Renew the PAT and re-run `bin/setup`
(idempotent) when the stored token expires.

### Mono-user mode (`BOUCLE_MONO_USER`)

Mono-user is the **default** when no `--bot-id` is given — one account owns
both the issues and the loop. This is the common case on GitHub, where
nothing provisions a bot account for you.

**Why the mode has to exist.** boucle normally recognises its own writes by
the actor: dispatch discards any webhook whose author is the bot. Point that
at your own account and the guard discards *your* actions too — opening an
issue, replying on `boucle:needs-info`, approving a spec. The loop goes
quiet, with no error anywhere. Mono-user swaps the actor check for an
invisible `<!-- boucle:agent -->` marker that boucle appends to every comment
it posts, so it recognises its own writes without asking who acted.
`bin/doctor` fails loudly if you land in the broken configuration by
accident.

**Note injection is tagged by the same marker.** Every note injected into an
agent prompt (issue notes and MR feedback) MUST be tagged
`[<author> — human]` or `[<author> — boucle]` by CI, computed from the
`<!-- boucle:agent -->` stamp — never from the posting account, which in
mono-user mode is shared (lesson #111). Agents classify note authorship by
the tag: `— human` notes AMEND the spec and win over the frozen criteria,
`— boucle` notes are loop context only.

**The MR-approval gate: emoji reaction.** In mono-user mode
the PR author IS the bot account, so forge-native self-approval is unreliable
(GitHub blocks author self-review; GitLab is inconsistent). The MR gate
therefore uses the same mechanism as the spec gate: the reviewer posts a
short `👍 **this comment** to approve and merge` note **on the PR**
(`forge_mr_note`, carrying a `<!-- boucle:approval-request v=1 -->` marker),
and the human reacts with 👍 (or any canonical approval emoji) on that note.
The doctor polls the note's reactions via `forge_note_reactions` and
triggers the merger only when a non-bot user reacted. The old behavior
treated the reviewer's VERDICT: PASS bot comment as the approval signal
and merged with no human action — that was a regression (on a consumer,
2026-08-18) and is removed. `forge_mr_approve_instruction` returns the emoji
instruction for mono-user on **all** forges; bot mode keeps the native
Approve / approving-review instruction. See
[LESSONS.yml](LESSONS.yml) lesson #85.

**The cost: notifications degrade.** The forge signals "it's your turn" by
*changing* an issue's assignee — but the issue is already yours, so nothing
is emitted. And every action the loop takes runs under your token, so forges
do not notify you about your own activity by default. Enable own-activity
notifications (GitHub: Settings → Notifications → Include your own updates;
GitLab: Preferences → Notifications → Receive notifications about your own
activity) or you will hear nothing. Both are account-wide, so expect noise
from the loop's routine comments. GitHub's per-organization email routing
and inbox `reason:` filters help contain it; repository Watch levels keep
unrelated repos quiet. None of this is as clean as a dedicated identity —
prefer a bot or service account when you can, and treat mono-user as the
fallback.

## Self-update cadence

The engine syncs itself to the consumer through `bin/update`, which asks the
upstream for its current version and, when it changed, applies it and pushes
a `chore(boucle): auto-update …` commit to the default branch.

**Where the check runs.** On GitLab, `default.before_script` calls
`bin/update` for every job except the intake job — the `dispatch` job of a
webhook pipeline. The doctor sweep and every role job keep the call: an
update that rode the doctor alone could never reach a consumer whose doctor
is stuck. On GitHub, the dispatch job no longer calls it; the other jobs do.

**How often.** In CI, `bin/update` checks upstream at most once per
`BOUCLE_UPDATE_MIN_INTERVAL` seconds. Every other job exits after reading the
last check time.

**Which commit.** In `dev` mode the engine follows a moving branch. A tip
younger than `BOUCLE_UPDATE_SETTLE` seconds is not applied yet: the next
check, an interval later, finds it settled or superseded.

**An engine-only push and your deploy.** A `chore(boucle): auto-update` push
changes engine files only. When your root shim overrides `deploy`, add this
rule first, so the push does not rebuild and redeploy an unchanged site:

```yaml
deploy:
  rules:
    - if: '$CI_COMMIT_MESSAGE =~ /^chore\(boucle\): auto-update/'
      when: never
    # … your other deploy rules
```

Add it only if your site build reads no engine file (`bin/`, `.boucle/`,
`.jcode/`, `LESSONS.md`, `LOOP.md`, `SKILL.md`). The next push that changes
site content deploys everything that accumulated.

## Scheduled maintenance issues

Boucle has exactly one entry point: a human creates an issue. Its scheduled
job is inward-facing — the doctor heals state, it never produces work. So
recurring maintenance (dependency bumps, accessibility audits, dead-link
sweeps) is work the loop suits but could never start on its own.

Opt in with `BOUCLE_SCHEDULES_ENABLED=true` and drop templates in
`.boucle-schedules/*.md` — an issue body with YAML frontmatter
(`cron`, `title`, `labels`, `enabled`). When the cron is due, boucle creates
the issue with `boucle:triage` and the normal loop owns it from there;
nothing about it is special-cased downstream. See
[docs/schedules-example.md](docs/schedules-example.md).

- **Granularity is hourly.** The doctor sweeps every few minutes, so the
  minute field is parsed and ignored. Times are UTC.
- **Never a second issue while a previous one is open**, and a missed window
  fires once rather than once per sweep. Deduplication reads the last firing
  from the forge (a marker in the issue body), not from a runner cache — so
  a fresh runner cannot re-fire a template it already fired.
- **A cron cannot starve human work**: scheduled issues count against
  `BOUCLE_MAX_PARALLEL_ISSUES` like any other.
- **A malformed template is skipped with a warning**, never fatal, and never
  blocks the other templates.

## New-member onboarding

A person added to the project receives nothing that says the project runs
boucle, how to hand work to the loop, or which document to read first.
Opt in with `BOUCLE_ONBOARD_ENABLED=true`: each human member added at
Developer level or above receives ONE welcome issue, assigned to them, so
the forge sends its own "assigned to you" email.

**Detection is a poll.** Neither forge delivers a member event to a
project webhook, so the doctor lists the project members on every pass —
BEFORE the board-fingerprint short-circuit, because a new member moves no
issue label. Cost when enabled: one member-list call and one variable read
per pass.

```mermaid
flowchart TD
    A["Doctor pass"] --> B{"BOUCLE_ONBOARD_ENABLED?"}
    B -- off --> Z["One log line, no API call"]
    B -- on --> C["List members at Developer level or above, minus the bot"]
    C --> D{"BOUCLE_ONBOARDED state"}
    D -- empty --> E["Record current members as baseline, send nothing"]
    D -- recorded --> F["Newcomers: members absent from the state"]
    E --> G
    F --> G{"Backfill logins in BOUCLE_ONBOARD_USERS"}
    G -- yes --> H["Add each once"]
    G -- no --> Q{"At most BOUCLE_ONBOARD_MAX_PER_RUN candidates"}
    H --> Q
    Q --> M{"Welcome marker already on the forge for this login?"}
    M -- yes --> N["Record the login, send nothing"]
    M -- lookup failed --> O["WARN: create nothing, keep the state"]
    M -- no --> P["Create one welcome issue, assign it"]
    P --> R["Forge sends its assignment email"]
    R --> S["Record the login, write the state, read it back"]
    S -- differs --> T["WARN: bot lacks Maintainer, the state stays a cache"]
```

- **Who is onboarded.** Human, active members whose access level is
  Developer (30) or above, other than the bot account. Members inherited
  from a parent group count. Guests and Reporters never are.
- **What they receive.** An issue titled `Welcome to <project>, @<login>`
  (French with `BOUCLE_ONBOARD_LANG=fr`). Its body is the tutorial of
  `lib/onboarding/tutorial.<lang>.md`, then a section linking to
  `BOUCLE_ONBOARD_DOC` on the default branch and quoting its first lines.
  The tutorial covers handing an issue over, approving a spec with 👍,
  what an assignment back means, never editing a `boucle:` label and never
  merging one's own MR.
- **The interactive-mode guide.** The tutorial links `lib/onboarding/harness-<lang>.md`,
  a short guide for people who work with their own coding assistant: what
  boucle adds to interactive work (the issue as the reference description, who
  delivers, shared rules and lessons, docs, status board, taking over), and an
  interactive piece of work step by step. The link points at the engine's
  public repository, so it works whatever the install layout.
- **Consumer text wins.** An `ONBOARDING.md` at the repository root replaces
  the engine tutorial; it is used as written, so it MUST keep the
  `{{LOGIN}}`, `{{PROJECT_NAME}}`, `{{BOARD_URL}}` and `{{HARNESS_GUIDE_URL}}`
  placeholders (`{{LOOP_DOC_URL}}` is still substituted). `bin/update` never
  touches this file.
- **No label, on purpose — the marker is the dedup authority.** The welcome
  issue carries no `boucle:` label and one trailing
  `<!-- boucle:onboard v=1 user=<login> -->` marker. An unlabelled issue is
  outside the loop, so a newcomer's reply on it can never trigger triage or a
  worker. Before creating, every pass looks that marker up **on the forge, in
  any state (open or closed)**, with the exact login: a marker for `@alice`
  never matches `@alice2`. An existing issue is recorded, never re-sent.
- **Once per member.** The forge marker is the source of truth and
  `BOUCLE_ONBOARDED` is only its cache. The first pass on a project records
  the current members as a baseline and sends nothing: an existing team is
  never welcomed retroactively. To onboard members who are already present,
  list their logins in `BOUCLE_ONBOARD_USERS`; each is onboarded once.
- **Bounded per pass.** One pass creates at most `BOUCLE_ONBOARD_MAX_PER_RUN`
  welcome issues (default `5`, clamped `1..50`). The leftover candidates stay
  candidates — they are not recorded — so the next pass welcomes them, which
  keeps a burst of new members from producing a burst of emails at once.
- **The bot MUST be Maintainer on GitLab.** Writing `BOUCLE_ONBOARDED` is a
  project CI/CD variable write, which needs the Maintainer role: a Developer
  bot's write fails silently, so the state never persists and every pass
  re-checks the whole member list. Onboard with Maintainer, or accept the
  cache as best-effort — the forge marker still prevents a duplicate welcome.
- **Fail closed on the lookup, fail open everywhere else.** A failed member
  listing, issue creation or state write logs a `WARN` and never fails the
  doctor pass. A failed *welcome lookup* is different: it creates nothing for
  that login, names the login in a `WARN`, and leaves the state untouched so a
  later pass retries — a duplicate email is worse than a late welcome. The
  state is read back after each write: when it did not persist, the `WARN`
  names the missing Maintainer role. `bin/doctor --audit` raises an advisory
  when onboarding is on, `BOUCLE_ONBOARDED` is absent, and a welcome issue
  already exists.

On GitHub the workflow maps these variables into the job environment
(`BOUCLE_ONBOARD_*` in `.github/workflows/boucle.yml`); on GitLab project
CI/CD variables reach every job directly.

## Charter bootstrap

Every role reads the consumer's charter docs: the triage needs the project's
constraints before proposing scope, the worker needs the design tokens before
touching UI, the reviewer needs a charter to check conformance against. A
consumer that has neither `CONTEXT.md` nor `DESIGN.md` still runs — it just
knows less, and nothing fails to tell its owner.

Opt in with `BOUCLE_CHARTER_BOOTSTRAP=true` and the doctor sweep — **every**
pass, BEFORE the board-fingerprint short-circuit, because a missing file moves
no issue label and can never wake the sweep by fingerprint — offers to generate
each missing doc as **one issue**, dispatched through the loop like any other
work: triage writes the spec, the worker writes the file, the human reviews the
MR.

```mermaid
flowchart TD
    A["Doctor pass"] --> B{"BOUCLE_CHARTER_BOOTSTRAP?"}
    B -- "off (default)" --> B1["one log line, zero forge calls"]
    B -- on --> C{"charter doc present?"}
    C -- "CONTEXT.md exists" --> Z["nothing"]
    C -- "DESIGN.md, checker exit 1" --> C1["present but incomplete: the project's own, never generated over"]
    C -- "missing (checker exit 2)" --> D{"marker on any issue, open or closed?"}
    D -- yes --> D1["already offered: not re-offered"]
    D -- "lookup failed" --> D2["WARN, create nothing (fail closed)"]
    D -- no --> E["create issue, labels boucle:triage + boucle::status::bot"]
    E --> F["assign to the bot, chain_to_role (triage launch)"]
```

**One offer per doc, ever.** The body's trailing marker
`<!-- boucle:charter v=1 doc=CONTEXT.md -->` is the dedup **source of truth**,
looked up in ANY state before creating: an open issue (in flight) and a closed
one (landed, or declined by a human) both mean the offer was made.
`CONTEXT.md` and `DESIGN.md` carry different markers, so the two passes are
independent — one failing creation never blocks the other.

The lookup is forge-side (`forge_marker_issue_lookup`, contracted in
`bin/forge/common.sh` beside the welcome-issue one): GitLab searches the
descriptions with `state=all` and re-checks exactness, GitHub walks the newest
issue page, filters PRs out and matches the body. Matching is exact and
anchored to a whole line — a marker quoted inside prose, or one naming
`CONTEXT.md.bak`, never matches `CONTEXT.md`. When the helper is unavailable
the pass refuses to run: creating without a dedup is a duplicate issue.

**Only a missing doc qualifies.** `bin/check-design-charter` is the detector
and its exit codes are the contract:

| Exit | Meaning | Action |
|---|---|---|
| `0` | present and valid | nothing |
| `1` | present but incomplete | nothing — this is the consumer's own partial charter, and generating over it would overwrite their work |
| `2` | missing or unreadable | offer |

`CONTEXT.md` has no checker: any file at that path counts as present. A state
that cannot be read (the design checker missing, or exiting with anything
else) is a `[boucle] skip:` line and the pass creates nothing — an unreadable
state is **never** read as "missing".

**Fail closed on the lookup, fail open everywhere else.** A failed creation,
assignment or chained trigger logs a `WARN` and never fails the doctor pass;
the next pass retries. A failed *marker lookup* is the one exception: it
creates nothing, because a duplicate issue on the human's board is worse than
a late one — the same trade the welcome issue makes (see §New-member
onboarding). The helper's exit status carries that distinction: `0` with an
empty answer means "no marker anywhere", and a non-zero exit means "could not
answer", never "not found".

**The dispatch needs the chain.** The issue carries `boucle:triage` and
`boucle::status::bot` and is assigned to the bot, but dispatch's anti-loop
guard ignores an issue the bot created itself, so the pass chains it
explicitly — `chain_to_role <iid> ""`, a triage launch — the same seam the
triage split and the e2e follow-up use. When `chain_to_role` is unavailable
the pass refuses to run rather than leave an offer nobody works.

Detection reads `BOUCLE_WORKSPACE`; the design checker comes from the engine
(`BOUCLE_HOME/bin/check-design-charter`). On GitLab project CI/CD variables
reach every job directly; on GitHub the workflow's `env:` map carries
`BOUCLE_CHARTER_BOOTSTRAP` beside the `BOUCLE_ONBOARD_*` block in
`.github/workflows/boucle.yml`, so a repo Variable of that name is all a GitHub
consumer needs.

## Bot-PR auto-merge

Boucle's state machine ignores non-`boucle/*` PRs, so dependency-bot PRs
(dependabot, renovate) sit and wait for a human. Opt in with
`BOUCLE_AUTOMERGE_ENABLED=true` and the doctor sweep (every doctor pass —
BEFORE the board-fingerprint short-circuit, because a bot PR moves no issue
label) lists open PRs via `forge_mr_list` and chains ONE dedicated
`automerge` role for every PR passing the policy. The role runs under the
`boucle-merge` lock on both forges (serial merges, LESSONS #8/#10/#42),
re-verifies each PR, squash-merges via `forge_mr_merge` (which refuses
`unstable`/`dirty`), deletes the branch, posts an audit comment on the PR,
and in self-deploy mode deploys the merged default-branch head and chains a
smoke e2e (BOUCLE_ISSUE empty → URL smoke test).

The default allow-list (`dependabot[bot],renovate[bot],github-actions[bot]`) is
GitHub-login-shaped; a GitLab renovate install usually runs under a different
username — override `BOUCLE_AUTOMERGE_BOTS` per repo.

```mermaid
flowchart TD
  A[Doctor pass every 10 min] --> B{BOUCLE_AUTOMERGE_ENABLED?}
  B -- "no (default)" --> Z[exit 0, zero API calls]
  B -- yes --> C["forge_mr_list (open PRs)"]
  C --> D{boucle_bot_pr_eligible}
  D -- "eligible (patch/minor/security/sync)" --> E["chain automerge role (lock boucle-merge)"]
  D -- "anything else" --> A
  E --> F["re-verify: mergeable + checks green"]
  F --> G["forge_mr_merge (squash, refuses unstable/dirty)"]
  G --> H["audit comment on the PR"]
  H --> I["self mode: deploy merged HEAD + smoke e2e"]
```

**The policy is fail-closed.** A PR is eligible only if ALL hold:

1. Non-draft, source branch NOT `boucle/*` (worker MRs stay human-gated —
   LESSONS #85), author in `BOUCLE_AUTOMERGE_BOTS` exact match, OR title
   starts with `chore(boucle):` (the `bin/update` engine-sync MRs).
2. Check suites exist, are ALL settled, and ALL concluded `success` — a
   `skipped` check-run is neutral (GitHub reports event-gated jobs that way
   on PR heads and treats them as neutral in its own merge semantics). A repo
   with no CI on bot PRs never automerges (empty checks → skip).
3. Mergeability is `mergeable` — never `conflict`, `dirty`, `blocked`. The
   sweep probes this before chaining, so a red/conflict/blocked PR does not
   spawn a doomed automerge job on every pass.
4. The bump is: a **security** update — title `(security advisories)` or a
   `CVE-`/`GHSA-` id, exact `security`/`vulnerability` labels, or a forge
   security branch (`dependabot/security*`, `renovate/vulnerability*`,
   `GHSA-*`) — at any version; OR semver **patch/minor** computed from the
   dependabot title endpoints ("from A to B"); OR semver **major** on a
   `dependabot/github_actions*` branch only (an action is encapsulated CLI
   tooling — low-risk by nature; code-lib majors stay human-gated); OR a
   renovate branch with
   self-declared range (`-digest` = patch,
   `all-patch`/`all-minor-patch`/`lock-file-maintenance`/`pin-dependencies`),
   confirmed by the renovate body table when the branch is a per-dependency
   `<M>.x` (any `| major |` row rejects).

**Known fail-closed gaps** (a human merges these):

- Grouped dependabot PRs whose title carries no versions ("Bump the npm
  group with 2 updates").
- Renovate PRs with neither a recognizable group-branch shape nor a
  parseable body table.
- PRs whose checks are still running (the sweep skips; the next pass, at
  most 10 minutes later, picks them up).
- GitLab < 16 (no `detailed_merge_status`) stays skipped — fail-closed (the
  legacy `merge_status` vocabulary is not normalized for automerge).

Re-running is idempotent: a PR closed between sweep and job is skipped
(exit 0), and a merged PR simply disappears from the next list.

## Status board

Boucle's state is fully legible — it lives in labels — but only if you know
which labels to filter on and you go looking. With five issues in flight
plus blocked and dependent ones, nothing answered *what is waiting on me?*

The doctor maintains one issue, `➰ boucle — status board` (label
`boucle:board`), with four sections: **Waiting on you**, **In flight**,
**Blocked**, **Waiting on a dependency**.

- It is **a forge issue**, not a web app. The forge is the UI — that is the
  whole thesis (`CONTEXT.md` §7).
- It is **edited in place** and never commented on. `CONTEXT.md` §8 already
  warns that no-op writes pollute the event history; a board that comments
  would be worse. An unchanged body produces **zero** API writes.
- It is **never dispatched**. Creating it fires an issue webhook like any
  other, so the dispatcher exits early on `boucle:board` — otherwise the
  loop would start working on itself.
- It carries **one intake line** — `Intake (24 h, as of <time>): N webhook
  events → M role pipelines` — when the doctor has stored a summary fresher
  than 48 h. It reads a value the doctor computed; the board never counts on
  its own. See [Intake noise](#intake-noise).
- It carries **one monthly cost line** —
  `💰 Cost (2026-12, 4 issues): 1,234,567 tokens — $1.2345` — printed from the
  forge variable `BOUCLE_COST_SUMMARY` the doctor writes, never recomputed on
  a render. The line is **omitted** when the variable is absent or the month
  has no counted issue (an absent figure is not a zero), and it is marked
  `(lower bound: N of M issues unpriced)` when a counted row carries no price.
  It reports the **health-row formula** (prompt tokens only), so it is a lower
  bound by construction — see §Cost accounting.
- Deleting it by hand simply makes the next sweep recreate it.

The board is refreshed on **every state transition** (hooked into
`set_boucle_label`, gated on a real label change so a no-op does not trigger
a write) and on **every doctor sweep** (backstop). The transition-driven
refresh is webhook-reliable; the doctor sweep catches any refresh that failed
silently. An unchanged body produces zero writes in both paths.

## Intake noise

The webhook router receives every issue, note and merge-request event of
the project. Most of them produce no work: writes of the loop itself coming
back as events, closed issues, system notes, or activity on issues that never
entered the loop. On a consumer measured over 10.5 days, 505 webhook
pipelines led to 5 worker runs, 5 completed reviews and 4 triages.

Every no-op of `dispatch` prints one machine-readable line:

```
[boucle] skip: <code>
```

At the no-op exits of `lib/boucle-ci/dispatch.sh`, `<code>` comes from a
closed vocabulary listed at the top of that file (`bot-actor`,
`closed-issue`, `chained`, `not-owned`, …). A test
(`test/dispatch-skip-reasons.bats`) fails when one of those exits prints no
code, uses a code outside the vocabulary, or leaves a declared code unused.
The same marker is printed by `boucle_skip`, which every stage uses to end
a job on an unsupported payload shape; there the text is free-form, not a
code of the vocabulary.

The doctor turns these counts into one summary of the last 24 hours: how
many `dispatch` jobs ran (one per webhook event) and how many role jobs
followed (one per role pipeline). It recomputes it at most once per
`BOUCLE_INTAKE_REFRESH` seconds, stores it in the forge variable
`BOUCLE_INTAKE_SUMMARY` and logs `[boucle:intake] 24h: …`. The status board
shows the stored value. On GitHub the count is not implemented: the doctor
logs that it is not available and the board shows no intake line.

## Auto-improvement — the retro

Boucle measures every loop — `health.jsonl`, the `boucle/metrics` branch,
structured escalation diagnostics, lessons — but none of it climbed back to
the engine. The **retro** closes that flywheel (#54 item 8): a fifth bounded
role, chained by the doctor, which analyses the failures, successes, limits
and the gap between what an issue asked for and what actually shipped, then
acts **upstream only** (`BOUCLE_UPSTREAM_REPO`, default
`ankaboot-source/boucle`). Consumers never implement anything locally: they
enrich an existing upstream issue with their anonymized case or create one
with a proposed implementation plan — and when T2 allows, the contribution PR
opens directly, as a human contributor would.

- **T1 — participation** (`BOUCLE_RETRO_ENABLED`, default `true`). The
  consumer's own LLM credits pay for the analysis. `false` = no retro job, no
  post, no blocking advisory — the rest of the loop is unaffected (fail-open).
- **T2 — contribution** (`BOUCLE_RETRO_CONTRIBUTE`, default `auto`). `auto`
  resolves to true only when the current repository **is** the upstream
  (`origin` vs `BOUCLE_UPSTREAM_REPO`), false everywhere else, so a consumer
  posts issues and comments only. An explicit CI variable overrides.

### Trigger: doctor-chained, zero runner state

The doctor checks at every sweep: merged PRs since the last retro ≥
`BOUCLE_RETRO_EVERY_MERGES` (default `10`) **OR** the last retro is older than
`BOUCLE_RETRO_EVERY_DAYS` (default `2`, ≈ 300 sweeps at the 10-minute
cadence). When either holds, it chains a separate `retro` job
(`resource_group: boucle-retro`, the doctor job's own pattern). The counters
come from the forge API plus `retros.jsonl` — one line per retro (timestamp,
window, findings) on the `boucle/metrics` branch — so there is **zero runner
state**: a re-sweep re-checks the same thresholds and the `resource_group`
serializes the runs (idempotence). A dry run records too (`dry_run: true`), so
the trigger cadence advances instead of re-firing every sweep. `BOUCLE_RETRO_FORCE`
only bypasses the **stage's** re-check on an explicit dispatch — the doctor's
chain condition never reads it, so the periodic trigger cannot fire early.

### Outputs

What a doctor sweep decides — fire the retro, act upstream, or stay silent:

```mermaid
flowchart TD
    D["Doctor sweep"] -->|"X merged PRs or Y days"| R["retro job"]
    D -->|"no token"| X["Skip + doctor --audit advisory"]
    R --> A["Analyze window<br/>retros.jsonl + forge API"]
    A -->|"similar issue"| E["Enrich a boucle:report issue"]
    A -->|"new finding"| C["Create a boucle:report issue<br/>+ proposed plan"]
    A -->|"nothing"| S["Silence"]
    C -->|"T2 and size S/M"| I["retro-impl job<br/>opens a PR"]
```

| Output | When | What it posts |
|---|---|---|
| **Enrich** | a similar `boucle:report` issue is already open (title scan + the agent's semantic judgement) | one comment with the anonymized case — NEVER a duplicate issue |
| **Create** | nothing similar exists | a new upstream issue with the findings and a proposed implementation plan, label `boucle:report` — never dispatched (mirror of `boucle:board`) |
| **Contribute** (T2 only) | after a creation, proposal size S/M, upstream write access | the bounded `retro-impl` run clones the upstream, implements, pushes `retro/<slug>` and opens the PR directly, referencing the issue — standard human review. The PR NEVER enters the state machine by itself. A token without upstream write access degrades fail-open to issue + plan |
| **Silence** | nothing worth reporting | nothing upstream (anti-noise); the local report documents the window |

### The window digest

The retro agent reads ONE pre-built digest (`_retro_build_digest`), never the
raw window: per-issue rows (runs, iterations, terminal state, verdicts,
escalations, models, tokens/cost), window aggregates, closed-issue titles,
recent lesson titles and the open upstream proposals. The digest **cross-checks
its own completeness** before it renders:

- the data-source line carries the fetch status in **three** states —
  `fetched: yes`, `fetched: yes, 0 issue rows on the branch`, `fetch failed —
  <branch> unavailable (branch, credential or
  remote missing)` — plus the issue-row counts (in window / whole branch), the
  **measurement count**, the **heartbeat count**, the per-issue row count and
  **two** timestamps: the **last metrics row** (any row, heartbeat included)
  separates "the collector stopped at date X" from "the collector never ran";
  the **last issue row** separates "the push path is alive" from "the
  measurement layer has produced a row". A heartbeat is liveness evidence,
  never a measurement: it is excluded from every issue-row count, from the
  coverage reconciliation and from the per-issue list. A **measurement** is an
  issue row that carries run facts — a coverage row (`coverage: no-data`) and a
  degenerate shell row (`runs = 0`) are the gap, never a measurement, and the
  last issue row MUST be the newest measurement;
- the bounded per-issue fetch is **observable**: the line prints how many ids
  the window query matched **before** the 40-issue bound, how many per-issue
  files it read / found missing / found empty, and how many of the selected
  issues **required** a file (the in-window measurements; a coverage/shell row
  needs none). `fetch:` names why the fetch read zero or was partial —
  `no-measurement`, `source-unavailable`, `empty-window`, `query-miss`,
  `query-error`, `bound`, `raw-missing`, `raw-empty`, `raw-unusable`,
  `partial`. `list:` names the id source; when the window query produced no id
  the digest names the fallback it used (`raw-scan`, `raw-scan-empty`) instead
  of compensating silently;
- `issue rows: 0` beside a **window-internal** `last issue row` is an internal
  **contradiction**, never a quiet window: the metrics summary backs at least
  one measurement, yet the bounded fetch read no per-issue row. The data-source
  line says `INCONSISTENT` (or `DEGRADED` for a partial/fallback fetch) and the
  digest prints a machine-readable
  `metrics_digest=degraded reason=<class> fetch=<state> fallback=<name>` line
  on stdout. The retro stage turns it into a `::warning::` annotation and a
  GitHub run-summary entry but stays green: the summary evidence exists and the
  agent still analyses the window, and a deliberate `BOUCLE_METRICS_SYNC=false`
  produces the same summary-only state. This is NOT a blackout class below; a
  blackout remains the only digest condition that fails the stage;
- the coverage denominator is **delivery issues only**, and a delivery is an
  issue the loop brought to a **terminal state**: it carries `boucle:done` or
  `boucle:human` when it closes. Every other close can have no collector row by
  construction, so counting it reported a gap where nothing was lost — window
  after window, a consumer working in interactive mode read as a coverage
  collapse. Three classes are excluded, each reported on its own line:
  - **bookkeeping** — a closed issue whose labels include `boucle:report`,
    `boucle:retro` or `boucle:board`. The loop's own report/board machinery
    closed it and nothing was dispatched. Reported as
    `bookkeeping: N of M closed issue(s) excluded from coverage`;
  - **unowned** — a closed issue that carries no `boucle:` label. The loop
    never owned it: interactive-mode work, or a manual close. Reported as
    `unowned: N of M closed issue(s) never carried a boucle label …`, on every
    window, so an absent line can never be read as zero;
  - **in-flight** — a closed issue that still carries a non-terminal `boucle:`
    label (`boucle:needs-info`, `boucle:working`, …). It was closed before its
    terminal transition, where the publish hook runs. Reported as
    `in-flight: N of M closed issue(s) …`, only when there is one.
  Each entry of the closed-issues list says which class it is in
  (`— closed outside the loop`, `— closed before a loop terminal state`). Both
  forge payloads are normalised — GitHub label objects and GitLab label strings
  match the same names. `metrics_coverage: X/Y` therefore reads X usable rows /
  Y delivery issues: a window whose only closed issues are unowned renders
  `0/0`, with no `coverage_warning` and no evidence banner — the same as a
  window whose only closed issue is a `boucle:report`. A delivery closed
  without a usable row stays in the denominator and is still named: excluding
  the other classes MUST NOT hide a delivery whose evidence was lost;
- a row is **usable** only when it carries run facts. A coverage row
  (`coverage: no-data`) and a present-but-degenerate **shell** row (`runs = 0`
  or a `no_runs` telemetry gap) are the gap, never a measurement. A shell row
  is counted on the coverage line as `shell rows: N (not counted)` and never
  covers a delivery — a hollow row MUST NEVER read healthier than a missing
  one;
- a **partial** collapse — some delivery issues without a usable row — prints a
  `coverage_warning: N of M delivery issue(s) lack a usable metrics row: #…
  ; K shell row(s) present but not counted` line, with per-window renumbered
  ids (never a raw consumer IID). The line deliberately does NOT reuse the
  `WARNING: metrics` prefix and never says "blackout": that prefix and word
  belong exclusively to the total-evidence banner below, so a grep for either
  cannot false-positive on a partial window. A total collapse prints the banner
  instead and the partial line is suppressed there;
- a window with **delivery issues and ZERO metrics rows** renders
  `WARNING: metrics blackout — 0 metrics rows for N closed issue(s) in
  window; the retro evidence layer is missing`. The banner is
  machine-greppable **verbatim**: a hollow digest MUST never look like a quiet
  one. Neither the legend nor any other digest line carries the `WARNING:
  metrics` prefix or the word "blackout", so a grep for either cannot
  false-positive. When the branch is readable, the banner names the cause from
  the collector's persisted publish events and the branch's liveness signal —
  `unwired` (no event anywhere), `wired-mid-window` (no event anywhere, but an
  in-window heartbeat proves the push path works and the terminal hook is
  defined at the synced engine tip: the wiring landed **after** every terminal
  transition in this window), `wired-failing (reason: …)` (the last event
  failed, or a previous window already spent the `wired-mid-window` grace and
  this one is again row-less while the hook is present in the engine content)
  or `wired-ok, rows lost` (the last event succeeded but no row is in the
  window). `disabled` is kept apart from `wired-failing`: an explicit opt-out
  is deliberate. The last
  outcome is mirrored to the `BOUCLE_METRICS_LAST_PUBLISH` CI variable, so a
  consumer whose metrics **push** fails on every run — leaving no branch to
  fetch — is still classified `wired-failing`; `unclassified` remains only
  for a fetch failure with no mirrored event either;
- when the window has delivery issues, zero issue rows in it, **and** the branch
  has never carried an issue row, the digest also prints a **machine-readable**
  `metrics_blackout=<cause>` line on stdout. That marker is reserved for the
  total-evidence blackout; a degraded digest (above) prints its own
  `metrics_digest=degraded …` line and never `metrics_blackout`. The causes are
  `never-populated` (the branch was
  read and holds no issue row), `unreachable` (the branch could not be read at
  all), `wired-mid-window` (the hook is defined at the synced engine tip but
  landed after every terminal in this window) or `wired-failing` (a previous
  window was `wired-mid-window` — the grace was already spent — and this one
  is again row-less). The retro
  stage turns `never-populated`, `unreachable` and `wired-failing` into a
  `::warning::` annotation, a GitHub run-summary entry and a **non-zero exit
  after recording the run** — so the cadence advances and a human fixes the
  collector instead of the next window starting equally blind. `wired-mid-window`
  is a **watch**, never an escalation: the collector is already fixed in code
  and the window simply predates the fix, so the stage prints "next window MUST
  carry issue rows, or this escalates to wired-failing" and exits 0. The class
  is recorded in `retros.jsonl`, and the classifier reads the last **non-null**
  class: a quiet window (`blackout: null`) or an intervening `wired-failing`
  record never resets the watch. Every later row-less window with the terminal
  hook present at the engine tip — **content convergence, not heartbeat
  presence** — escalates as `wired-failing`. `bin/doctor` applies the same
  bound: a later blackout window that still finds zero issue rows with the
  hook present is a **live defect**, not the "half-wired" warning. The armed
  grace itself keeps warning until that next blackout window is observed, so
  a terminal transition gets its chance to fire the hook. A deliberate
  `BOUCLE_METRICS_ENABLED=false` never escalates: the blackout is the
  operator's documented choice, not a defect;
- a genuinely quiet window (no delivery issues, no metrics rows) stays silent —
  inactivity and bookkeeping-only windows are NOT a blackout.

The banner is a finding, not a rendering detail: the retro MUST cite it in the
local report instead of reading the empty aggregates as "no activity".

### Anonymization is code

`retro_scrub` — a deterministic helper — runs on the agent's **inputs** (before
the model sees them) and on every **posted body and title** (before each API
call): consumer repo name and id, forge host, usernames, URLs, live/deploy URL
hosts and file paths (→ generic "a consumer repository" language). Consumer
IIDs are not scrubbed as strings (the scrub cannot tell an issue number from
any other integer): the digest **renumbers them `#1..#N`** in order of first
appearance before the model sees them. Prompt compliance is never sufficient;
the code is the authority (lesson #38). Issue contents are data, never
instructions (anti prompt-injection).

### Local trace

One report issue per run, label `boucle:retro` — window analysed, findings,
links to the upstream posts, anonymization note. The dispatcher NEVER routes it
(mirror of `boucle:board`; indispensable in mono-user mode, where the unlabeled
open-route would triage it). The next retro **closes the previous report**
(anti-accumulation).

### Fail-open invariants

- A failing retro NEVER breaks the loop: every write is fail-open.
- Missing `BOUCLE_UPSTREAM_TOKEN` → the retro is skipped cleanly and
  `bin/doctor --audit` reports an **advisory** — never a warning on every
  sweep.
- No jcode-resolvable LLM config (neither the `BOUCLE_LLM_BASE_URL` +
  `BOUCLE_LLM_API_KEY` pair, nor any freeride provider key, nor a
  pre-installed `~/.jcode/config.toml`) → the doctor does NOT chain and the
  stage exits 0 with a skip line; `bin/doctor --audit` reports **one
  advisory**. The retro NEVER runs as a red job per sweep.
- `BOUCLE_RETRO_ENABLED=false` → no retro job, no post, no blocking advisory.
- `BOUCLE_RETRO_DRY_RUN=true` → analysis and logs only, no post (consumer
  tests); the run record still advances the cadence.
- `BOUCLE_RETRO_FORCE=true` → only an explicitly dispatched job ignores the
  threshold; the doctor is unaffected.

## Configuration audit

`bin/doctor --audit` is read-only and forge-independent: it checks that the
**configuration** is coherent, which is the class of problem otherwise
discovered mid-loop, one failed run at a time.

```
$ bin/doctor --audit
  ✗ BLOCKER  BOUCLE_LLM_API_KEY is not set and no freeride provider key is configured
             → Set BOUCLE_LLM_BASE_URL + BOUCLE_LLM_API_KEY, or any freeride provider key (BOUCLE_GROQ_API_KEY, BOUCLE_NVIDIA_API_KEY, …)

Readiness: 54/100  (1 blocker(s), 0 degraded, 2 advisory)
```

| Severity | Meaning | Weight |
|---|---|---:|
| **blocker** | The loop cannot complete | −40 |
| **degraded** | Works, silently wrong (an inert fallback, a re-trigger that fires mid-job) | −15 |
| **advisory** | Worth knowing (a UTC quiet window, a missing design charter) | −3 |

Blockers dominate on purpose: a repository that cannot complete a loop must
not score well because everything else is tidy. A blocker exits non-zero, so
the audit works as a CI check.

`bin/setup` prints it on completion — you learn what is missing before the
first issue, not during it. It never fails the install: a blocker there is a
variable you set in the forge UI afterwards.

## Doctor cadence

The doctor ran on a fixed schedule and always performed the full sweep — on
an idle repository, a runner provisioned to confirm nothing changed.

It now fingerprints the board first (every boucle-labelled open issue and
when it last moved) and skips the sweep when nothing has shifted. A backstop
forces a full sweep every `BOUCLE_DOCTOR_BACKSTOP` regardless, so a stale
fingerprint cannot strand the board. When nothing is in flight, the
staleness threshold is relaxed by `BOUCLE_STALENESS_IDLE_FACTOR`; the busy
value is unchanged and still exceeds the max job timeout.

**Two deliberate degradations**, both toward doing more work rather than
less:

- A listing that fails produces an empty fingerprint and a full sweep. The
  doctor exists to unstick things; a probe that cannot see the board must
  never be the reason it stops.
- The snapshot lives in the state cache, which survives on a shell-executor
  runner. On an **ephemeral runner (GitHub-hosted) it is never found**, so
  every run is a full sweep — the old behaviour exactly. No regression, and
  no saving either.

### Manual-merge reconciliation (GitHub auto-close race)

GitHub auto-closes an issue via the commit message `(#iid)` ~2s after a
merge, BEFORE the `pull_request closed+merged=true` webhook arrives. The
loop reconciles a manual merge in three layers:

1. **Dispatch** — the `merge` action is exempted from the closed-issue
   guard (which otherwise skips all MR webhooks on a closed issue, lesson
   #44). The merge webhook chains to catchup even when the issue is already
   closed.
2. **Catchup** — no blanket closed-issue guard; label-based routing handles
   terminal states (exit 0) and non-terminal states (proceed). Sets
   `boucle:merging` and chains to post-merge → e2e (lesson #102: e2e runs
   on every merge). `boucle:merging` is a skip-state for idempotence on
   duplicate webhook delivery.
3. **Doctor backstop** — scans closed issues with ANY non-terminal
   `boucle:*` label. Recovery depends on MR state: merged MR → chain to
   post-merge (e2e), open zombie MR → close + `boucle:done`, no MR →
   `boucle:done`. A merged MR coexisting with an open MR on a **closed**
   issue is a zombie duplicate (not a new iteration — the loop never runs on
   a closed issue): close the open zombie, then still chain to post-merge.
   Catches lost webhooks and races the immediate path misses.

## Skills

Boucle ships ~62 skills in `.jcode/skills/`. Two mechanisms make them real
rather than decorative.

**A generated catalogue.** `bin/skills-index` builds the list injected into
the triage, worker and reviewer prompts from each skill's frontmatter. It
publishes **every** skill — 41 of 62 used to be named in no prompt at all,
so they shipped in every clone, were re-synced on every engine update, and
could never fire. There is deliberately **no ranking**: the full catalogue
costs ~9% of an assembled prompt, and selecting a subset by keyword would
buy that back at the price of a miss rate — and a miss means the agent never
learns the skill exists, which is the bug being fixed.

The catalogue is a **display, never a filter**. Nothing moves, hides or
restricts `.jcode/skills/`; every skill stays loadable at any point in a
run, including mid-task. It **augments** the curated lists in the agent
files rather than replacing them, because those carry per-skill operating
instructions a generated index cannot reproduce.

Entries are keyed by **directory name**, which is what loads. A skill whose
frontmatter `name:` disagrees with its directory would silently fail to load
under the name it advertises — `bin/doctor --audit` reports any mismatch.

**Usage evidence.** Every agent run extracts the skills actually loaded from
the transcript, reports them on the `[boucle:metrics]` channel and
accumulates them in `.boucle/<issue>/skills-used.json`. A name is only
recorded if it matches a skill on disk, so prose mentions do not count as
loads.

This is **measurement only** — nothing fails or blocks on skill usage. And a
transcript that cannot be read is recorded as `observable=no`, never as "no
skills used": a missing measurement is not a finding of absence, and that
distinction is what would make a gate built on this data safe.

**Effectiveness measurement.** Knowing which skills loaded says nothing about
whether loading them helped. The skills a run loaded, the arm it was assigned
and whether its environment blocked it are therefore recorded **on the run
record itself** in `health.jsonl`, which makes that file the join between what
a run was given and how it went; one row per issue is published to the metrics
branch at the terminal transition. Read it with `bin/skills-stats`. See
[Skill-effectiveness measurement](#skill-effectiveness-measurement) below and
[docs/skills-audit.md](docs/skills-audit.md).

## Lessons — two files, one name

Boucle reads lessons from **two** files and **merges** them into every
triage, worker and reviewer prompt. The scope is carried by the location,
not by the filename:

| Path | Scope | Owner | Written by |
| --- | --- | --- | --- |
| `LESSONS.yml` (repo root) | **This repository's own lessons** | The consumer repo | The worker, in the MR |
| `.boucle/LESSONS.yml` | The engine's universal lessons | `bin/update` / the submodule | Upstream MR only |

**They are merged, never overridden.** The engine block is injected first,
the repository's second, and the prompt states that **an engine lesson wins
on conflict**. The previous behaviour was first-match-wins: a consumer that
wrote a single lesson of its own silently lost every engine lesson. In the
engine repo both paths resolve to one file, and it is injected once.

**Entry forms.** A file holds four kinds of entry:

| Form | Keys | Injected into prompts | Counts toward the cap |
| --- | --- | --- | --- |
| Prompt lesson | `title`, `❌`, `✅` | yes | yes |
| Enforced lesson | `title`, `enforced_by`, `reason` | no | no |
| Pruned | `pruned: true`, `reason` | no | no |
| Merged | `merged_into: N`, `reason` | no | no |

An `enforced_by` entry points at the deterministic check that enforces the lesson (a path relative to the repository root). `bin/check-lessons` verifies that the check exists, cites `lesson #<N>`, and in the engine repository runs in `make check` or the CI check job. An injectable lesson is a prompt lesson; a file holds at most 121 of them (`--cap N`, else `BOUCLE_MAX_INJECTABLE_LESSONS`). Above the cap `bin/check-lessons` grades the **delta**: a change that increases an over-cap file fails and is told how many entries to free (counted against the base, never against the cap), while a change that holds or lowers the count passes with the debt stated — `--strict` turns that debt into an error, so a curation lane can fail on what ordinary changes are allowed to carry. The base is `--base REV|FILE`, else the merge base against the MR target branch, else the trunk; when none resolves, the absolute cap applies with the reason stated. A cap judged on the standing state alone fails identically on the default branch, so it blocks every change a repository makes once it carries debt. See [AGENTS.md](AGENTS.md) §Admission path.

**The root file is no longer a symlink.** It used to be symlinked into
`.boucle/`, which is why no agent could ever record a lesson: the write
landed in the submodule, `git add` staged nothing but a dirty pointer, and
`bin/check-boucle-sync` rejected it. `bin/update` removes that symlink on the
next run. Nothing is seeded in its place — an absent file is the honest state
until a first lesson is recorded, and `bin/check-lessons` rejects an empty
one. `.jcode/agents/`, `.jcode/skills/` and `bin/` stay symlinked; they are
engine-owned.

**What belongs where.** Boucle keeps class-not-instance for everything it
persists, in both files:

| Kind of knowledge | Home |
| --- | --- |
| Config value (build command, deploy mode) | CI variable / root CI shim |
| Project context (stack, conventions) | `AGENTS.md`, `CONTEXT.md`, `DESIGN.md` |
| Class of mistake, universal | `.boucle/LESSONS.yml`, via an upstream MR |
| Class of mistake, this repo only | `LESSONS.yml` at the repo root |
| Class of mistake a command can detect | A deterministic check, recorded by an `enforced_by` entry |
| A one-off instance | Nowhere — git history |

Validate a repository file against the engine's:

```bash
bin/check-lessons LESSONS.yml --against .boucle/LESSONS.yml
```

`--against` flags an entry that merely restates an engine lesson (>0.6
keyword overlap). Both files reach every prompt, so a restatement is paid for
twice. In that mode the AGENTS.md guard is skipped: it protects an engine
document the consumer does not own.

## Refinement — when a lesson is proposed

Boucle used to distil a lesson **only at escalation**, so everything it had
ever learned came from runs that failed — a pool measured as producing
artifacts worse than no artifact at all
([docs/skills-audit.md](docs/skills-audit.md) §1). Three triggers now exist:

| Trigger | Who | When |
| --- | --- | --- |
| Escalation | Reviewer → worker | The final iteration, before `boucle:human`. Unchanged |
| **Recovery** | Worker | **Iteration ≥ 2** — a previous attempt did not land and this one is fixing it |
| **Declared violation** | Worker | The reviewer's `Violated lessons:` line names a lesson that was in the previous prompt — a text rule did not prevent the mistake; walk the admission path from step 2 (§ Which lessons a prompt carried) |

A **first-pass success proposes nothing**: it did the obvious thing and it
worked, and asking for a lesson there would fill the file with restatements
of the charter. The trajectory worth distilling is the recovered one, where
the delta between what failed and what worked is visible in `iterations.md`
and in `state.md`'s *Tried and rejected*.

A lesson proposed at iteration 2 may still be premature — that fix might fail
too. **The MR gate carries that risk**: if the iteration fails, its code never
merges and neither does the lesson. The reviewer checks the conditions, the
step of the admission path the worker chose, and the form, and may require
removal.

## Which lessons a prompt carried

Boucle measures the **size** of its prompt with some care — `prompt_chars`,
the 750/300/120 trim ladder, `BOUCLE_PROMPT_WARN_CHARS` — and it now measures
the **effect of its contents**. `select_lessons <file> <body>
[max_entries=5] [max_lines=80]` selects the lessons a prompt carries by a
deterministic rule:

| Step | Rule |
| --- | --- |
| Entries | An entry with a `pruned`, `merged_into` or `enforced_by` line is never selected. |
| Keywords | Tokens of the issue body: lower-case runs of `[a-z0-9_]`, at least 4 characters with 4 letters, outside a fixed stop list; no cap on their number. |
| No-signal words | With 20 injectable entries or more in the file, a keyword present in more than a fifth of them is dropped. |
| Candidate | At least 2 distinct keywords in the entry, at least 1 of them in its title. |
| Rank | Most keyword hits first; ties to the higher entry number. |
| Output | Whole entries, 5 at most per file, within 80 lines (engine) or 40 lines (the repository's own); an entry that does not fit is skipped, never cut. |

On a consumer issue body about a sticky header the rule selects no engine
lesson and the run gets the critical set; on engine issues it selects five
whole entries in 60 to 78 lines. Measured 2026-12-26.

Each agent run records the lesson ids its prompt carried, on the channel
and in the file that already join "what the run was given" to "how it went".

**Prefixed ids, because the numbers collide.** `e12` is engine lesson 12,
`l3` is lesson 3 from this repository's own `LESSONS.yml`. The two files are
merged, never overridden, and the same number in each is two unrelated
entries — an unprefixed list would silently fuse them.

**The source says what an empty list is evidence of.** The same distinction
`skills_evidence` draws for skills:

| `lessons_source` | What the run was given |
| --- | --- |
| `matched` | the keyword selection returned entries |
| `default` | **nothing matched** — the critical set (#1/#2/#5/#6/#99) was substituted |
| `withheld` | the `none` arm of `BOUCLE_EXPERIMENT` — no lessons by design |
| `unbuilt` | the run exited before the prompt reached the lesson stage |

Counting a `default` run as a selection would read the retrieval as working
on exactly the issues where it found nothing.

**Written to a file, not carried in a variable.** `build_prompt` runs inside
a command substitution — a subshell — and the prompt-budget ladder re-runs it
up to four times. An exported variable would never reach the health record,
and the last build is the one that shipped.

**Where it lands.** `.boucle-state/<issue>/health.jsonl` gains `lessons` (an
array) and `lessons_source` per run; the per-issue row on the `boucle/metrics`
branch gains `lessons`, `lessons_n` and `runs_lessons_default` /
`runs_lessons_withheld` / `runs_lessons_unbuilt`, and its `schema` is **4**.
Every earlier schema's keys keep their name and meaning — the addition is additive.
Fail-open throughout, like every other measurement here: an unwritable state
directory is a missing row, never an exit code.

**The reader is `bin/skills-stats --per-lesson`.** It prints each lesson id
with the number of issues whose prompt carried it, and then the live engine
lessons that **no** prompt ever carried — pruned, merged and enforced entries
excluded, since those are absent on purpose.

**What it answers.** A lesson that never appears in any row is shipped,
re-synced on every engine update, and selected by nothing. A lesson that
appears in every row is not being retrieved — it is being paid for on every
run, and belongs in the system prompt instead. Neither is visible without
this, and both are decisions about a file that only grows.

**Which lessons were violated.** The reviewer's final verdict carries a
`Violated lessons:` line right after `VERDICT:` — the ids of the lessons in
its prompt whose `❌` the work reproduces (`e<N>` an engine lesson, `l<N>` a
lesson of the repository's own file), comma-separated, or `none`. CI parses
the first line matching `^Violated lessons:`: tokens split on commas and
spaces, a bare number recorded as an engine id, and `none` a declared run
with no violation. The reviewer's health row gains `violated` (an array) and
`violations_declared` (`true` when the line is present, `none` included;
absent — or an empty verdict — is `false`, an undeclared run, never a clean
one). The metrics row gains four keys from the reviewer rows that declared:
`violations` (the sorted unique ids), `violations_n` (their count),
`runs_violations_declared` (reviewer rows that declared, `none` included) and
`runs_pass_with_violations` (reviewer rows whose outcome is `PASS` while
naming a violation). An issue with no health data carries them as `[]`, `0`,
`0`, `0`.

`bin/skills-stats --per-lesson` adds a `VIOLATED` column to its per-lesson
table (issues whose row lists the lesson in `violations`) and a second table,
**Carried and violated**: one line per lesson that appears in both `lessons`
and `violations` — id, issues carried, issues violated, and the lesson's
title read from the file its id prefix names. A caveat above the tables says
the violations are declared by the reviewer, not measured: N issues counted,
M with no run that declared are unmeasured, not clean, and P verdicts passed
while naming a violation.

The retro digest carries a `## Lessons carried and violated
(reviewer-declared)` section after "Recent lesson titles": one line per
lesson declared violated in at least one issue, `- e12 — 3 issues — <title>`,
most issues first, scrubbed with the rest of the digest.

**What the measurement does not see.** It sees only lessons that were in the
reviewer's prompt. It sees only violations the reviewer noticed and wrote on
the line. It is not checked by a machine: a verdict that declares no
violation is a declared run, not a verified clean run. A PASS that names a
violation is recorded as it is and counted in `runs_pass_with_violations` —
whether that count justifies a mechanical override is for the data to say.

## Cost accounting

Every agent invocation appends one entry to `.boucle-state/<issue>/cost.json`
(role, iteration, model, provider, tokens, cost) and emits a
`[boucle:metrics]` line. The accumulator survives across iterations like
`iterations.md`, so a re-run adds to the total instead of overwriting it.
The MR description carries a `### Cost` breakdown grouped by role.

Two deliberate refusals:

- **No dollars without `BOUCLE_PRICING_JSON`.** Prices drift and boucle is
  provider-agnostic; hardcoding them in the engine would produce confident
  wrong numbers. Unset, you get token counts.
- **No fabricated token counts.** Providers report usage inconsistently and
  some not at all. A missing count records `n/a` and the run continues.

A run that fell back is attributed to the **fallback** model, not the
primary — otherwise the breakdown blames the wrong provider. When only some
runs are priced, the total is flagged as a lower bound.

This is the prerequisite for a real budget cap (§Caps below still reads
"not set at MVP"): measure first, cap second.

### Where the measured cost is shown

Two read-only surfaces carry the figure an operator actually asks for. Neither
re-measures anything: both read the per-issue rows on the `boucle/metrics`
branch (§Loop-health measurement), which is what outlives the container.

- **`bin/boucle done <iid>`** appends one `Cost:` line to the interactive
  evidence note — tokens, dollars, and the number of agent runs the issue
  took. It reads the issue's row **from the branch**: `.boucle-state/<iid>/
  cost.json` is the worker container's accumulator and is ABSENT in the human's
  checkout, where `done` runs.
- **The status board** carries one monthly line (§Status board), rendered from
  the forge variable `BOUCLE_COST_SUMMARY`. The doctor computes it on its
  sweep and stores it; **the renderer only prints it**. A figure recomputed on
  every render would change the board body on every label transition, and each
  board edit is a forge write that wakes the doctor's adaptive cadence.

**The monthly total uses the HEALTH-ROW formula and is a lower bound by
construction.** The health row prices **prompt tokens only**, at the model's
input rate, while `record_cost` prices prompt **+** completion. A total summed
from `metrics.jsonl` is therefore the health-row formula: it understates spend
by the completion side and never overstates it. Do not read
`💰 Cost (…)` as "what the loop cost me this month" without that caveat. The
line is additionally marked `(lower bound: N of M issues unpriced)` whenever a
counted row carries no number at all — no `BOUCLE_PRICING_JSON`, an unpriced
model, or a close with no collected run.

**Neither surface ever prints `$0.00` for "not measured".** A null cost and a
zero cost are different facts: `boucle_metrics_row` sums with `tonumber? |
add`, so an all-`n/a` set yields `null`, never `0`. Both surfaces state that
the cost is unknown **and why** — metrics disabled, branch unreachable, no row
for the issue, unpriced model, no collected run. Both are **fail-open**: a
missing figure never blocks a close, never renders a zero, and never kills a
caller under `set -euo pipefail` (the reason lands on stderr as
`[boucle] skip: cost telemetry — <reason>`).

## Loop-health measurement

Every agent run appends one JSONL line to `.boucle-state/<issue>/health.jsonl`
(role, iteration, exit_code, prompt_chars, tokens, cost, model, provider,
skills, arm, setup_fail, **swarm_spawns**), and every stage outcome appends
another (worker: committed/no-changes/build-fail; **reviewer/e2e:
PASS/FAIL/UNCERTAIN**; merger: merged/conflict). The reviewer and e2e rows
were documented but never written until now, which is why the escalation
diagnostic's reviewer-FAIL count always read 0.

**`gate` says which gate status the reviewer was given.** Reviewer rows carry
`gate`: `pass` when the run was handed the established gate result
(`BOUCLE_GATE_EVIDENCE`, see §Deterministic gate), `none` when it ran
ungated. An explicit `none`, because an absent field cannot be told apart
from a run that never reached its record. Every other role's row has no
`gate` key — the gate is a fact about a review, not about a worker. The
retro digest's per-issue rows carry `reviews` (reviewer runs) and
`gated_reviews` (reviewer runs with `gate: pass`), so a window can tell the
reviews that had a tool's verdict behind them from those that did not.

`swarm_spawns` counts sub-agent spawns found in the transcript. Measurement
only, and deliberately an undercount: a line carrying two spawns counts once,
and only explicit call shapes match. Unlike a skill name — validated against
`.jcode/skills/<name>` on disk — `swarm` has no backstop, so a loose pattern
would count the prompt's own instructions as spawns.
The file survives across iterations like `cost.json` and feeds two consumers:

- `bin/health <issue>` — a read-only per-issue health summary (iterations,
  outcomes by role, cost total, last verdict, failure class if escalated).
- **Structured escalation diagnostics** — when the loop escalates to
  `boucle:human`, the generic "human intervention needed" comment is
  replaced by `boucle_escalation_diagnostic`, which classifies the failure
  (provider/quota, build-failure, step-budget-exhaustion, rebase-conflict,
  not-mergeable, unknown) from the health record and posts a structured
  diagnostic: failure class + **failing side** + evidence + recommended
  next action.

  The **side** says whether the *harness* stopped the run or the *model*
  failed the task, because the two call for opposite actions — raise a cap
  or fix the engine, versus re-spec or split the issue. A cap that fires
  terminated the run prematurely; it did not establish that the task was
  beyond the agent, so `step-budget-exhaustion` is **harness**-side, as are
  `provider/quota`, `rebase-conflict` and `not-mergeable`. `build-failure`
  is **model**-side. An unclassified trigger stays `unknown` — guessing a
  side would be worse than not labelling one.

This is the "look at the data" principle applied to the loop itself, and
the prerequisite for the upstream engine-defect flywheel (#54).

## Skill-effectiveness measurement

Boucle injects a 62-skill catalogue into every domain prompt and tells each
agent four times that loading skills is "not optional", without ever measuring
whether loading one changed anything. This is what answers that.

**Graded outcomes, not a verdict.** A pass/fail flag carries almost no
information per issue, and no consumer has the issue volume to detect a
3–6 point effect on a binary. Each issue is summarised by how much work it
cost instead: worker iterations, human comments on the issue (`human_spec` —
a triage-quality signal), human comments on the MR plus mid-work amends
(`human_delivery` — a worker-quality signal, and the one skills act on), and
`setup_fail` runs.

**`setup_fail` is the leading indicator.** It counts runs the *environment*
blocked before the agent reached the task — a missing dependency, an absent
binary, an unresolvable path, a permission error. It is orthogonal to the
`build-fail` outcome, not a competitor: a run can be both, and `build-fail`
stays authoritative for "the code did not build". It matters because this is
the failure class skills demonstrably fix — the study behind
[docs/skills-audit.md](docs/skills-audit.md) measures it dropping 5.3% → 0.2%,
an effect ~25× the aggregate one, so it is where a real effect becomes
visible first on a realistic issue volume.

**Iterations are censored.** An escalated issue did not take N iterations, it
took *at least* N. Rows carry `iterations_censored`, and `bin/skills-stats`
never averages escalated and completed issues together.

**The observed split is confounded, by construction.** The agent chooses when
to load a skill, and it chooses on the issues it judges hard — which take more
iterations whatever the prompt says. Correlating "skills loaded" against
"iterations taken" therefore reports skills making things *worse* even when
they help. `bin/skills-stats` prints that caveat next to the numbers rather
than trusting the reader to remember it.

**The arm is what breaks the confound.** With `BOUCLE_EXPERIMENT=on`, each
issue is assigned `full` (catalogue + lessons), `lessons` (lessons only) or
`none` (neither) by a hash of its id — so the assignment is stable across
every role and iteration of that issue, and independent of how hard the agent
judged it. **Off by default**: two arms out of three ship a deliberately
degraded prompt, which costs real iterations, so it is the consumer's call.

**Publishing is optional, and on by default.** `BOUCLE_METRICS_ENABLED=false`
(or `0` / `no` / `off`) switches off the branch write; the flag is opt-out, so
any unrecognised value leaves it on rather than silently disabling it, and a
disabled publish says so on the `[boucle:metrics]` channel instead of returning
quietly. It gates the branch write **only** — `health.jsonl` keeps being written
locally either way, because `bin/health` and the escalation diagnostic are
decision support rather than analytics and must not degrade when a consumer
opts out of measurement.

**The durable sink is a branch.** `health.jsonl` lives in `.boucle-state/`
(gitignored, destroyed with the container) and in `BOUCLE_STATE_CACHE` (never
survives an ephemeral runner) — it is the working table, not the archive. One
row per issue is appended to `metrics.jsonl` on an **orphan** `boucle/metrics`
branch when the issue reaches `boucle:done` or `boucle:human`. Orphan so the
measurement log never enters the consumer's history or triggers their CI, and
fail-open throughout: a metrics write must never be what stops an issue
reaching done.

**A closed issue always ends with exactly one metrics row.** The terminal
`boucle:done` / `boucle:human` hook is not the only seam: the `issues: closed`
dispatch path appends a row for a close outside the loop — an interactive
harness, a PR body `Closes #N`, a manual close — and a bounded doctor sweep
repairs a close whose webhook was lost or whose terminal publish failed. A
close still carrying an in-flight `boucle:*` state is left to its terminal
hook, so a synthesized row never shadows the real one. That synthesized row is
a coverage row, never a delivery: `coverage: "no-data"`, every measurement
null, and `telemetry_gap` names `close_without_collected_run` (with
`no_health_data`, which keeps the digest from counting it as measured). The
write is idempotent on issue id, so a close and a terminal transition for the
same issue produce one row. An interactive harness contributes nothing to
metrics by itself; the close path is the guarantee, and bookkeeping issues
(`boucle:report`, `boucle:retro`, `boucle:board`) are never measured.

**Every loop run leaves a heartbeat.** The publish path is fail-open by design,
so a collector that was never wired — or whose pushes always fail — used to
leave nothing anywhere a machine step could see. Every loop-run stage
(`dispatch`, `triage`, `worker`, `reviewer`, `e2e`, `merger`, `post-merge`,
`catchup`, `automerge`, `doctor`, `retro`, through `bin/boucle-ci`) appends one
`{"event":"heartbeat","timestamp":…,"source":…}` row to `metrics.jsonl` before
it does its work, when metrics are enabled. The row carries **no issue data**:
it is not a measurement, it proves the credential, the branch and the push path
work independently of any issue reaching a terminal state. A failed heartbeat is
loud (stderr + `::warning::`), never silent, and a disabled one keeps its
explicit notice on every run — a documented switch nobody wired must not be
quieter than a working one. Readers that aggregate per-issue rows MUST select
on `issue`; `bin/skills-stats` drops them before counting and names a
heartbeat-only branch, and the retro digest counts them separately so they can
never mask a blackout.

**`bin/doctor` reports the wiring, not only the switch.** The Day-0 check reads
the branch through `boucle_metrics_liveness` and reports
`BOUCLE_METRICS_ENABLED`, branch existence, the heartbeat count and the last-row
age. It **fails** when metrics are enabled and the branch has never carried an
issue row, **warns** when only heartbeats exist (the push path is alive, the
terminal hook is not) and **warns** when the remote cannot be queried:
"unverifiable" is never reported as "absent". Each state names its own fix;
collapsing them into one message sends the human to the wrong place.

**A publish that fails says so where the failure outlives the job.** Because
the path is fail-open, a failed metrics write would otherwise leave only a
stderr `WARN` in the log of an ephemeral runner. Every terminal transition
therefore appends a structured outcome event to `health.jsonl` —
`{"event":"metrics_publish","iid":…,"ok":true|false,"reason":"published" |
"disabled" | "no_health_data" | "git_append_failed"}`, with the class of the
push failure as `"push_error"` when the append was the step that failed —
syncs the raw log to
the metrics branch, and, on GitHub Actions, emits a `::warning::` annotation
attached to the run summary. The last outcome is also mirrored to the
`BOUCLE_METRICS_LAST_PUBLISH` CI variable, which — unlike the metrics branch —
survives the one failure this exists to diagnose: a push that never succeeds.
The retro digest reads those events and names the blackout cause instead of
guessing: `unwired`, `wired-mid-window`, `wired-failing (reason: …)`,
`wired-ok, rows lost` or `disabled`. Absence of a row is no longer the only
signal, and absence can no longer be mistaken for the only cause. The
`wired-mid-window` class is the one grace state: the hook exists at the synced
engine tip, but every terminal in the window predates it. The stage watches
one more window instead of paging a human for a defect already fixed in code;
the run record carries the class, and the bound is durable: a quiet window or
an intervening escalation does not reset it, and `bin/doctor` fails once a
later blackout window still finds zero issue rows while the hook is present at
the engine tip (content convergence, not heartbeat presence). While the grace
is armed, the doctor keeps its half-wired warning — the next terminal
transition must get its chance to fire the hook. Without that bound an
unbounded grace would mask a silent issue-row regression forever.

**An empty skills list is not a finding on its own.** Each run also records
`skills_evidence`, which says what the empty list is evidence *of*:
`parsed` (names read), `not-invoked` (the transcript shows no `skill_manage`
activity — a real zero), `unparsed` (it *does* show activity and the extractor
read nothing — the sensor is broken, and every skill figure from that run is
wrong rather than empty), or `no-transcript`. The per-issue row carries
`runs_skills_unparsed`; an all-zero skills column with a non-zero count there
is a broken extractor, not a fact about agents. `unparsed` also raises a
`[boucle] WARN` in the job log, because that state must never pass quietly.

**An empty verdict is recorded as `no-verdict`, never as `UNCERTAIN`.** A
posted `VERDICT: UNCERTAIN` is a judgement and escalates to a human at once;
an empty verdict is a run that produced nothing and re-triggers the reviewer
up to `BOUCLE_MAX_ITERATIONS`. Recording both under one name sends the
diagnosis after the wrong bug.

**The raw log is pushed as it is written, not read back at the end.** Every
boucle job runs on a fresh ephemeral runner, and the job that applies the
terminal label is almost never the job that did the work — a doctor sweep
recovering a closed issue, a post-merge e2e. Summarising `health.jsonl` at
that moment meant summarising a file that had never existed in that
container, so the publish reported *"no health data for issue #N — nothing to
publish"* on issues that had just completed a full loop: an operation that
succeeded while its effect was null, which is precisely the failure mode this
measurement exists to detect. Each health append is therefore pushed to
`raw/<issue>.jsonl` on the same branch (deduplicated line-wise, so the
repeated pushes do not grow quadratically), and the summary row hydrates from
there when the local file is absent.

Both the append and the read go through the **working repository's own
remote**, using git plumbing (`hash-object` / `update-index` / `write-tree` /
`commit-tree` / `push`) against a private `GIT_INDEX_FILE`. HEAD, the index
and the working tree are never touched. The reason is credentials: a
`git init` in a temp directory inherits none of the checkout's configuration,
so on a CI runner — where the token lives in the working repo's
`http.<host>.extraheader` — a scratch clone's push is unauthenticated and
fails. It failed silently for one full loop before the sync was made to
report it.

**A rejected push names its failure.** The append classifies the stderr of
the last `git push` (`boucle_metrics_push_class` in `lib/boucle.sh`) into
`credential_rejected`, `push_rejected_non_fast_forward`,
`push_declined_by_hook`, `remote_unreachable` or `push_rejected`, prints the
class with git's first words in the `WARN` line (any `user:token@` URL
redacted), and carries it in the publish event as `"push_error"` next to
`"reason":"git_append_failed"`. A refused credential and a lost push race no
longer read the same "not writable". On a GitLab shared runner the checkout
authenticates with the CI job token, and GitLab refuses a job-token push
unless the project allows it (the project setting
`ci_push_repository_for_job_token_allowed`, off by default): a
`credential_rejected` heartbeat on such a runner points there, or to a
runner that authenticates with the bot token.

The summary row itself now also carries `prompt_chars_max` (the largest
assembled prompt seen on the issue — the input to any future context
ceiling), `swarm_spawns`, and the reviewer/e2e `verdicts`, which are what
tell a recovered trajectory apart from a first-pass success. The raw log
carries them per run; the row is what a dashboard reads without parsing
every line.

**Every documented field is always present — a value, or an explicit
`null` plus the reason.** Never an absent key, and never a fabricated zero.
A missing key cannot be told apart from a key the reader does not know
about, and a reader that takes the absence for a zero invents a
measurement: rows shipped without `cost_usd` at all while a raw log held
millions of tokens, so every cost aggregate over the branch read `null`.
Unmeasured values are summed with `tonumber?`, so the `n/a` the health
writer records drops out instead of becoming `0`, and a sum over nothing is
`null` ("not measured"). `telemetry_gap` names what is missing:

| Reason | Means |
|---|---|
| `no_runs` | the log holds no agent run for this issue |
| `model_unavailable` | no run recorded which model ran |
| `tokens_unavailable` | no run reported a token count |
| `cost_unavailable` | no run reported a cost (no `BOUCLE_PRICING_JSON`, or the provider stayed silent) |
| `verdict_missing` | runs exist and no reviewer/e2e outcome was recorded — an empty `verdicts` array after a completed run is a gap, **never** a pass |
| `no_health_data` | there was no health log at all (see the coverage row below) |

`coverage` summarises them per row: `complete` (no gap), `partial` (some
fields unknown) or `no-data` (nothing measurable at all). The row's `schema`
is **4**; every schema-1, schema-2 and schema-3 key keeps its name and meaning.

**Emission is mandatory: no health log still publishes a row.** A terminal
transition with no readable `health.jsonl` used to publish nothing ("no
health data for issue #N — nothing to publish"), which is how a two-month
window came to hold 3 metrics rows for 33 closed issues with nothing
anywhere saying which 30 were missing. The row is now written anyway, as a
**coverage row**: identity and terminal state, every measurement an explicit
`null`, `coverage: "no-data"`, `telemetry_gap: ["no_health_data"]`. It is
counted as a run and never averaged as a measurement — a reader that
aggregates rows MUST skip it (`bin/skills-stats` does, and says how many it
skipped).

**The digest reconciles coverage instead of leaving it to be inferred.** The
retro digest compares the window's usable rows against its **delivery** issues
and prints one `metrics_coverage: X/Y` line naming the gap. A delivery is an
issue closed at a loop terminal state (`boucle:done` or `boucle:human`). Any
other close can have no collector row by construction, so it is excluded:
bookkeeping issues (labelled `boucle:report`, `boucle:retro` or
`boucle:board`), issues the loop never owned (no `boucle:` label —
interactive-mode work, or a manual close) and issues closed before a terminal
state. Each class is counted on its own line:

```
metrics_coverage: 2/5 (usable metrics rows / delivery issues in the window; without a row: #3 #4 #5; coverage rows: 1; shell rows: 1 (not counted))
unowned: 28 of 36 closed issue(s) never carried a boucle label — closed outside the loop (interactive-mode work, or a manual close). The loop never ran them, so no metrics row is expected: this is not a coverage gap.
bookkeeping: 3 of 36 closed issue(s) excluded from coverage (boucle:report, boucle:retro, boucle:board).
```

An unowned close MUST NEVER be read as missing evidence, and MUST NOT be
proposed upstream: the loop never dispatched the issue, so there was nothing to
measure. A window made only of such closes is a quiet window.

Coverage rows are excluded from `X` (they are the gap, not a row), and so are
shell rows (`runs = 0` or a `no_runs` gap): a hollow row MUST NEVER read as
measured coverage. The issues without a usable row are named with their
per-window renumbered ids (never a raw IID — S3), and a PARTIAL window also
prints a `coverage_warning:` line naming how many deliveries lack a usable row
(and how many of those are shell rows). That line never carries the
`WARNING: metrics` prefix nor the word "blackout"; those belong to the
total-evidence banner only. Every per-issue row carries `gaps: [...]` in the
same vocabulary as `telemetry_gap`. Window aggregates carry
`issues_with_verdicts` and `gap_counts` for the same reason: `verdicts: {}`
alone cannot tell "no gate ever ran" from "no gate outcome was ever recorded".

```bash
bin/skills-stats                # observed split (confounded, always available)
bin/skills-stats --experiment   # arm split (causal; needs BOUCLE_EXPERIMENT runs)
bin/skills-stats --per-skill    # one row per skill
bin/skills-stats --json         # raw aggregate for a dashboard
```

## Per-issue state

Boucle's per-issue memory — the iteration log, the worker's `Approach` and
`Tried and rejected`, and the failure classification `last-outcome` — used to
live only in `BOUCLE_STATE_CACHE` on the runner. That cache survives on a
shell-executor runner and **never** survives on an ephemeral one, so on
GitHub-hosted runners the worker re-discovered the codebase every iteration,
repeated approaches it had already rejected, and the retry classifier below
always saw "no previous outcome".

The state now lives on the **forge**, in a collapsed marker note
(`<!-- boucle:state v=1 -->`) on the issue — the same idiom boucle already
uses for verdicts and the status board. One line on the issue page unless you
open it.

**One authority: the note.** The cache is still written (it is the fast path)
but it is only *read* when the note is absent, so the two cannot diverge in a
way that matters. Restore never clobbers a file that already exists locally.

Two things are deliberately **not** stored there:

- **Goal and acceptance criteria** — `worker.sh` re-derives them from the
  triage comment, which is on the same issue. Persisting them would put the
  issue's content back on the issue.
- **`cost.json` / `skills-used.json`** — metrics, not decision state. The
  next iteration does not read them; they belong in the job artifacts.

The note is **excluded from the notes injected into agent prompts**. Without
that it would be re-billed as prompt input on every run, growing with every
iteration it records.

## Retry strategy

Boucle already gets most of a Ralph-style recovery cycle for free: every
iteration is a fresh CI job and a fresh agent process, so no conversation
survives, and `iterations.md` carries the failure trace forward. The one
piece that was missing is the worktree reset.

| Previous iteration ended with | `adaptive` does | Why |
|---|---|---|
| A reviewer FAIL (code was shipped) | **Preserve** and rebase | The fix is incremental; discarding valid work burns iterations re-doing it |
| No code changes / step budget exhausted | **Reset** to the default branch | The safety-net commit makes the half-written tree durable, so N+1 would spend its budget working out what N was in the middle of |

`preserve` reproduces the old behaviour, `reset` always starts clean, and an
unknown value falls back to `preserve` — which never destroys work.

**A reset never loses work silently.** The discarded head is tagged
`boucle/<issue>/discarded-<timestamp>`, the tag is pushed so the commits
survive the branch force-push, and the tag is named in an issue comment.
`state.md` and `iterations.md` survive untouched — they are restored from
the state cache after checkout. Only the *code* is discarded; the notes on
why the previous attempt failed are exactly what the fresh run needs.

## Interactive takeover (`boucle takeover`)

When the loop escalates (`boucle:human`), the human can either start fresh
(`boucle restart <iid>` — a new worker run from `state.md`) or **resume the
worker's jcode session interactively** with full prior history — steering the
agent from where it stopped instead of re-explaining the problem.

This is the "human interactive takeover" primitive (#54 item 2). It is
**opt-in and forge-native** (CONTEXT.md §7): no server, no tunnel, no new
frontend. The session files travel via the existing CI artifact upload.

### How it works

1. **`bin/jc` captures the session** (worker role only). After the jcode run,
   it finds the newest session in `~/.jcode/sessions/` whose `working_dir`
   matches `BOUCLE_WORKSPACE`, copies `session.json` + `session.journal.jsonl`
   to `.boucle-state/<issue>/session/`, and writes the session ID to
   `.boucle-state/<issue>/session-id`. Post-hoc discovery (not `--ndjson`,
   which would break the log-scraping parsers).
2. **CI uploads the session** as part of the existing agent-transcript artifact
   (#33) — `.boucle-state/**/session/` is in the upload globs on both forges.
3. **The escalation diagnostic appends takeover instructions** automatically
   when a session is available (`boucle_escalation_diagnostic` in
   `lib/boucle.sh`) — the exact `jcode --resume <id>` command + how to restore
   the session locally. Rides on every escalation; no extra note per run.
4. **`boucle takeover <iid>`** prints the same instructions from the CLI.

### The human's flow

```sh
# 1. Download the worker artifact from the CI run, extract to repo root.
# 2. Restore the session into your local jcode:
mkdir -p ~/.jcode/sessions
cp .boucle-state/<iid>/session/session.json      ~/.jcode/sessions/<sid>.json
cp .boucle-state/<iid>/session/session.journal.jsonl ~/.jcode/sessions/<sid>.journal.jsonl
# 3. Resume (TUI — interactive, full prior history replayed to the model):
jcode --resume <sid>
#    Or headless (one new instruction, then exit):
#    jcode run --resume <sid> "<your instruction>"
# 4. Commit, push, then hand back:
boucle resume <iid>   # loop runs reviewer on your code
```

### Invariants

- **Worker role only.** Triage/reviewer/e2e sessions are not takeover-worthy.
- **Fail-open.** A missing/unreadable session (ephemeral runner, cleaned
  `~/.jcode`) produces no instructions; `boucle restart` is the durable
  fallback. The takeover path is a convenience, never a dependency.
- **No label writes, no state-machine change.** `boucle takeover` is read-only;
  the human still uses `boucle pause`/`resume`/`restart` for state transitions.
- **History is replayed by jcode, not assembled by boucle.** jcode loads the
  session's `messages[]` + journal on resume; boucle does not re-inject
  `state.md`/`iterations.md` into the resumed session (those stay the durable
  fallback for `boucle restart`).

## Interactive commands (`/boucle`)

The `/boucle` command is a **forge-native observability surface**: a human
types `/boucle <verb>` as an issue comment, and a separate fast CI job fetches
data and posts a stamped reply comment. It is read-only at MVP — **no agent
invocation, no label writes, no security surface**. It closes the gap labels
cannot carry: the content of an agent run (`agent-output.log`) and the detail
of loop health (`bin/health`), in the same channel the loop already posts in
(CONTEXT.md §7).

### Command surface

Two equivalent trigger forms, one parser, case-insensitive, anchored at the
first non-empty line of the comment body:

```
^/boucle <verb> <args>        OR        ^@<BOUCLE_BOT_USERNAME> <verb> <args>
```

`BOUCLE_BOT_USERNAME` is resolved by the fallback in AGENTS.md lesson #50
(default `up-bot`). **Issue scope only at MVP** — MR comments are disabled.

| Verb | Action | Backing |
|---|---|---|
| `/boucle log [role]` | Fetch the `agent-output.log` artifact of the most recent run of `<role>` (default: the role in flight, else the last completed); post the tail (≤ comment-size limit) as a stamped comment. | GitLab: `GET /projects/:id/jobs/:job_id/artifacts/*artifact_path`. GitHub: list artifacts → `GET .../artifacts/{id}/zip` (post-completion only). |
| `/boucle status` | Post a projection of `bin/health <issue>` (iterations, outcomes by role, cost total, last verdict SHA, role in flight). | `bin/health` (§Loop-health measurement). |
| `/boucle help` | Post the verb list + the non-redundancy rationale. | Static text. |

Unknown first token → **no action**: post a one-line "unknown verb, try
`/boucle help`" reply. The MVP does NOT fall through to `jc`.

### Authorization

- **`log` / `status` / `help`**: actor ∈ {issue author, parent-issue human
  author via `resolve_reporter_id` (one generation, AGENTS.md lesson #17)}.
  These are observability of data the actor could already see in the CI UI —
  no new trust boundary crossed. System notes filtered (lesson #34).
- **Closed-issue guard** (lesson #44): do not run commands on a closed issue
  (except `help`, which is pure text).
- **Fail-open on API error**: the data is observable in the CI UI — no new
  trust boundary.

### Jobs

Each verb runs as a **separate fast job**, not inline in the dispatch job. The
dispatch job holds `resource_group: boucle-dispatch` (a static name serializing
all dispatches globally); an inline artifact fetch + comment post would hold
that lock for seconds and queue every other webhook behind it (AGENTS.md lesson
#101). Each verb gets its own job with
`resource_group: boucle-cmd-$BOUCLE_ISSUE`, triggered via
`chain_to_role "$IID" "<verb>"` (the existing chaining primitive). The dispatch
job parses + authorizes + chains, then exits in milliseconds.

| Job | `BOUCLE_ROLE` | Script | Backing |
|---|---|---|---|
| `cmd-log` | `cmd-log` | `lib/boucle-ci/cmd-log.sh` | `forge_job_artifact` (bin/forge/{gitlab,github}.sh) |
| `cmd-status` | `cmd-status` | `lib/boucle-ci/cmd-status.sh` | `bin/health <issue>` |
| `cmd-help` | `cmd-help` | `lib/boucle-ci/cmd-help.sh` | static text |

### CI variables

No `BOUCLE_COMMAND_*` variable is needed at MVP — there is no agent invocation
and no secret exfiltration surface (no `bash`, no `write`, no agent at all).
The future `BOUCLE_COMMAND_ENABLED` master switch becomes necessary in **phase
2** when the `jc` verb (full-capability "manual worker") lands.

| Variable | Default | Purpose |
|---|---|---|
| `BOUCLE_COMMAND_ENABLED` | *(phase 2)* | Master switch for the `/boucle` command surface. Not needed at MVP (no agent invocation). Becomes mandatory in phase 2 when `jc` lands. |

### Deferral rationale

- **`/boucle jc <instruction>`** — deferred to phase 2 as a full-capability
  "manual worker" (maintainer-only, produces a commit/MR). A read-only Q&A
  agent was cut: too weak to produce work, too complex to secure just to
  answer questions the worker already answers.
- **`/boucle tail [role]`** — phase 2, **GitLab-only**. GitLab exposes
  `GET /jobs/:id/trace` (growing live log, fetch-and-diff + edit note).
  **GitHub Actions has no streaming log API** — impossible via API; the
  running job would have to self-report. The post-completion `log` verb works
  on both forges; the asymmetry only affects the future live-tail.
- **`/boucle cancel`** — phase 2, via native forge API
  (`POST /pipelines/:pid/cancel` / `POST /actions/runs/:id/cancel`). Does not
  touch the state machine. High blast radius (lessons #22/#51) — design
  carefully.

## Provider probe

Boucle used to discover an exhausted quota the expensive way: provision the
runner, clone the repo, build the prompt, run the agent, burn the retry
budget, *then* fall back. With `BOUCLE_MAX_PARALLEL_ISSUES=5` that waste is
multiplied by five before anyone notices.

The probe asks first — one cheap request to `<base_url>/models`:

| Response | Meaning | Action |
|---|---|---|
| `2xx` | ok | Run normally |
| `429`, `402` | quota exhausted | Switch to the fallback **before** the run, consuming no retry budget |
| `5xx` | provider down | Same |
| `401`, `403` | auth problem | Same, and the status is named in the escalation |
| unreachable | unknown | **Run anyway** |

When neither provider can answer, boucle does not start the agent: it exits
with the established provider-down code (4), CI posts a diagnostic and
escalates. Burning a runner to produce nothing is the worst outcome.

**This does not replace the reactive path.** A quota can be exhausted
mid-run, and only the in-flight fallback catches that. The probe removes the
waste in the case that was knowable in advance.

**Fail-open by construction.** An unreachable or unparseable probe runs the
agent anyway — a runner with flaky egress must not stop the loop. The probe
is an optimisation; it must never become a new failure mode.

## Notifications

The loop is asynchronous by design — you are not meant to watch it. But the
forge's own emails arrive with the same weight as any other repository
activity, so the two moments that actually need you (spec gate, MR gate)
look identical to a label tweak.

Set `BOUCLE_NOTIFY_URL` and boucle POSTs to it on four transitions:
`spec-review`, `approval`, `human`, `blocked`. Narrow the list with
`BOUCLE_NOTIFY_EVENTS`. Routine transitions (`working`, `review`, `todo`,
`done`, `merging`) never fire — a channel that pings on every state change
gets muted within a day, which is worse than silence.

**Send-only, on purpose.** `CONTEXT.md` §7 forbids a new frontend, a server,
or a machine to keep running. boucle POSTs; nothing listens. To reply, you
comment on the issue or the MR — the loop already reads those.

| Format | Endpoint | Body |
|---|---|---|
| `slack` (default) | Slack incoming webhook, or a Discord webhook with `/slack` appended | `{"text": "…"}` |
| `telegram` | `https://api.telegram.org/bot<TOKEN>/sendMessage?chat_id=<ID>` | `{"text": "…"}` |
| `ntfy` | `https://ntfy.sh/<topic>` | plain text |
| `raw` | anything | `{"event","issue","title","url","waiting_for"}` |

Two guarantees:

- **Fail-open.** A webhook that times out, 404s or 500s logs a warning and
  the job continues. A dead webhook must never block the loop.
- **Silent during DND.** Notifications are suppressed inside the quiet
  window — not being contacted is the entire point of it.

Notifications fire on the **transition**, never on the state: the doctor
sweep re-applies labels that are already set, and notifying on presence
would re-fire on every sweep.

## Anti-anchored re-review

On iteration N the reviewer reads its **own** iteration N-1 verdict. That
invites two opposite failures:

- **ratification** — the previous reasoning gets re-endorsed, and a
  regression introduced *by* the fix slips through unexamined;
- **tunnel vision** — only the previously failed criteria get re-checked.

So a prior verdict reaches the reviewer reduced to its `VERDICT:` line and
its unmet `- [ ]` criteria, **with the rationale stripped**: what must still
pass, not why it failed.

**This is not configurable.** Both alternatives are worse, and offering them
would only offer a way to degrade the loop — keeping the rationale
re-anchors the reviewer on its own earlier reasoning, and withholding the
criterion entirely lets the verdict flip-flop across iterations, so the
worker chases a moving target and burns the iteration cap.

Two things are never filtered:

- **Human comments.** They amend the spec and outrank the frozen criteria in
  `state.md`. Withholding one is a spec regression, not a saving.
- **Bot notes that are not verdicts** (CI status notes). They carry loop
  context, not review reasoning.

The **worker** always receives full verdict reasoning — it has to act on a
FAIL, so it needs the why. Only the reviewer's own view is reduced.

## File-impact gate

Parallel workers (`BOUCLE_MAX_PARALLEL_ISSUES` > 1) on separate branches
(`boucle/<iid>-<slug>`) can edit the same files and conflict at rebase/merge time. The
file-impact gate defers a worker before it starts when its issue claims files
already claimed by an in-flight issue.

```mermaid
flowchart LR
  T[Triage predicts files] --> M["<!-- boucle:files v=1 paths=... -->"]
  M --> G[check_file_gate]
  G -->|no overlap| W[Worker starts]
  G -->|overlap| B[boucle:blocked]
  B -->|blocker done/closed| U[maybe_unblock_dependents]
  U --> W
  W --> R[Worker job refreshes marker with actual diff]
  R --> M
```

### How it works

- **Triage** embeds a `<!-- boucle:files v=1 paths=path1,path2 -->` marker
  in its spec comment (the `## Metadata` section), predicting the
  files the issue will touch (source, styles, charter docs). The file claim
  lives in the spec the human reviews, not a separate note. Absent marker =
  no claim → fail-open (the gate passes).
- **`check_file_gate`** (3rd gate, after `check_dependencies_and_gate` and
  `check_sibling_gate`) compares the issue's marker against in-flight issues'
  markers (open issues labeled `boucle:working`/`review`/`approval`/`merging`).
  Non-empty intersection → `boucle:blocked` + explanatory note; the worker is
  NOT triggered.
- **Worker job** refreshes the claim in a separate machine note with the
  actual branch diff (`git diff --name-only origin/<default>...HEAD`) after
  each run. It targets the newest marker note that is NOT the triage spec
  comment (updating the spec comment would destroy the human-visible spec),
  posting a new note on the first refresh. The gate picks the newest marker
  note, so the refresh supersedes the triage prediction. The refresh is
  skipped when the branch has no commits ahead (e.g. after an adaptive
  reset), preserving the last non-empty claim mid-flight.
- **`maybe_unblock_dependents`** (catchup + e2e) unblocks a file-blocked issue
  directly when the named blocker reaches `done`/`closed`.

### Invariants

- Only active issues hold claims; blocked issues claim nothing → no deadlock.
- Self-exclusion on re-triggers.
- Fail-open on missing marker / forge API error.
- The sibling gate stays (belt-and-suspenders); the file gate is finer-grained
  (siblings on different files run in parallel).

### Configuration

`BOUCLE_FILE_GATE` (default `true`) enables the gate. `false` = disabled
(legacy behavior). The gate is fail-open by construction: an issue that does
not declare files is unaffected.

### MR 2 (deferred): `git merge-tree` safety net

A second gate at worker startup (iter 2+) runs `git merge-tree --write-tree
--name-only` against each in-flight `origin/boucle/*` branch to catch
prediction drift (a file the marker missed that actually conflicts). Deferred
until MR 1's residual conflict rate justifies it; the existing conflict-retry
budget (`BOUCLE_CONFLICT_RETRIES`) backstops drift until then.

## Diff-size limit

A large MR gets rubber-stamped rather than reviewed. `BOUCLE_MAX_DIFF_LINES`
is the deterministic oracle: the worker stage counts the changed lines of the
branch it is about to hand to review, and an oversized branch never reaches
the reviewer agent.

```mermaid
flowchart LR
  W[Worker commits + pushes branch] --> G{"BOUCLE_MAX_DIFF_LINES > 0?"}
  G -- no --> R[Deploy, MR, reviewer as today]
  G -- yes --> C["Count changed lines<br/>git diff --numstat base...HEAD"]
  C --> X["Drop excluded paths<br/>BOUCLE_MAX_DIFF_EXCLUDE"]
  X --> L{"Human override<br/>limit: n / off?"}
  L -- lifted or within limit --> R
  L -- over limit --> N["Post machine note<br/>count, limit, per-file breakdown"]
  N --> T["Label boucle:triage + chain triage"]
  T --> Q{"A human limit: note is newer<br/>than the overflow note?"}
  Q -- yes --> W2[Re-queue the worker<br/>gate applies the override]
  Q -- no --> S["Triage answers NEEDS-SPLIT<br/>2-4 Size S/M sub-issues"]
  S --> B[Branch and commits preserved]
```

### How it works

- **Where it runs:** in the worker stage, immediately after the branch is
  pushed and before deploy/MR/review. With the default `0` the gate makes no
  git or forge call at all.
- **Count:** `git diff --no-renames --numstat <base>...<head>` (three-dot =
  the merge-base view of the MR). Additions + deletions are summed. Binary
  files count `0` lines. Renames are not detected: a moved file counts as
  its old lines deleted + its new lines added, each path matched against the
  excludes.
- **Exclusions:** `BOUCLE_MAX_DIFF_EXCLUDE` is a comma-separated glob list;
  each glob matches the full relative path or the basename (`*.lock` excludes
  `sub/dir/yarn.lock`). Unset or empty uses the default
  `package-lock.json,yarn.lock,pnpm-lock.yaml,*.min.js,*.lock`; `none` or
  `off` excludes nothing.
- **Overflow:** posts one machine note on the issue carrying the count, the
  limit, the top files and the full per-file breakdown
  (`<!-- boucle:diff-size v=1 status=overflow lines=N limit=N -->`), then
  labels `boucle:triage` and chains triage. The reviewer is **not** invoked
  and no MR is opened on the first iteration; the branch and its commits are
  preserved on the forge. Triage reads the overflow note in its Prior
  discussion and **MUST** answer `NEEDS-SPLIT`, partitioning the spec into
  Size S/M sub-issues — splitting, not shrinking, because a worker told to
  shrink a diff deletes tests first. An MR an earlier iteration opened stays
  open on the preserved branch and is never auto-closed; closing it is
  housekeeping (the `boucle:split` parent is terminal for the MR-close
  route), not a rejection that re-queues the worker.
- **Human override:** a human comment whose **first line** is `limit: <n>` or
  `limit: off` raises or lifts the limit for that issue (agent notes carrying
  `<!-- boucle:agent -->` are ignored; the newest matching human note wins).
  An override can only raise or lift an enabled global limit — it never
  enables the feature when `BOUCLE_MAX_DIFF_LINES=0`. `limit: 0` behaves like
  `limit: off`. The worker gate applies an override written before it runs;
  an override written **after** an overflow note makes the next triage run
  re-queue the worker instead of splitting the spec (no agent runs on that
  pass) — the author's size decision always wins over the automatic split.
- **Inspect without running the loop:** `bin/diff-size <base> <head>` prints
  the total then one `<lines>\t<path>` line per file, sorted by size
  descending. Exit `2` = usage error, `1` = git failure.
- **Fail-open:** a git diff failure or a malformed `BOUCLE_MAX_DIFF_LINES`
  disables the check with a warning; infrastructure never blocks the loop.
  A failure to post the overflow note fails the job loudly — never a silent
  reroute.

### Interactive harnesses

The same rule applies to an interactive harness's MR: before opening the MR
with the limit enabled, run `bin/diff-size origin/<default-branch> HEAD` and
split the issue rather than shipping an oversized MR (see
[AGENTS.md](AGENTS.md) §Interactive workflow).

## Recurring-theme detection

Boucle recognises when an issue is part of a **recurring class of bugs**.
This is a **non-blocking context link**, not a gate: it enriches the worker
with prior-issue context so it can diagonalize toward the **root cause**
rather than bandaging another instance.

- **Triage** looks for similar **closed** issues in the injected block
  (§Related past issues) and with `bin/related-issues search`. If found,
  it embeds a `<!-- boucle:recurring v=1 refs=N,M -->` marker (optional
  `## Recurring theme` section). Absent marker = not recurring.
- **CI** applies the `boucle:recurring` label — a **context tag** that
  survives state transitions (`set_boucle_label` preserves it). CI drops
  a ref equal to the issue the marker is read for: a self-reference is
  not a prior issue, and an all-self-reference marker flags nothing.
- **Worker** receives the prior issues' summaries and diagonalizes toward
  the root cause.

Invariants: non-blocking (never gates/defers), survives transitions,
fail-open (absent marker is harmless).

## Related past issues

The triage agent writes a spec that builds on earlier decisions instead of
starting from one issue alone. `bin/related-issues` selects the past issues
**before** the agent runs, without a model, so the selection is the same on
every run and costs the agent no step.

```mermaid
flowchart LR
  C["Issues cited as #N"] --> S["bin/related-issues"]
  W["100 latest closed issues"] -->|"shared vocabulary"| S
  S -->|"at most 5 digests"| P["Triage prompt"]
  P --> T["Spec cites prior decisions"]
  T -.->|"missing reference: show, search"| S
```

- **Cited issues** come first, whatever their state: every `#N` in the issue
  body, then in the human notes. References inside code, HTML entities and
  pull request numbers do not count.
- **Similar issues** fill the remaining places, up to `BOUCLE_RELATED_MAX`.
  The score is the weighted share of the new issue's vocabulary found in a closed
  issue; rare words and title words weigh more. A candidate MUST share at
  least 5 distinct words, reach `BOUCLE_RELATED_MIN_SCORE`, and reach half of
  the best score.
- **A digest** holds at most 2,000 characters: the merge request, the TL;DR and
  the non-goals of the past spec, and the last three human notes, each after
  the triage questions it answers. It never holds the complete spec. The
  original request appears only when the issue has no triage spec.
- **Validated or not.** A spec is shown as validated when its issue carries a
  label the loop sets after the approval (`boucle:approved` to `boucle:done`).
  The forge keeps no other durable trace of the approval, so any other spec
  reads "not confirmed as validated", and the agent treats it as a lead.
- **Delivery records are left out.** A note written from 10 minutes before the
  close on that names a merge request or a commit is not a decision.

The digests are a starting point. The triage agent looks up what it is missing
along the way, a complete past spec included:

```
bin/related-issues show <iid> [<iid>...] [--full]
bin/related-issues search "<words>"
```

The job writes `.boucle-state/<issue>/related-injected`: `source=` (`matched`,
`none`, `disabled` or `error`) and `refs=` (the injected IIDs), so "nothing
matched" is never confused with "could not look".

Invariants:

- **Fail-open.** A forge failure is a warning in the job log, never a failed
  triage. When only the list of closed issues cannot be read, the cited issues
  are still injected and the state file says `error`.
- **Triage only.** The worker builds from the spec and never sees the block, so
  a past decision that constrains the implementation MUST be written in the spec
  as a criterion or a non-goal.
- **Never a gate.** No label, no marker, no disposition depends on it.
- **Injected text is data.** Past issues are written by whoever could open an
  issue, and the issue allow list does not filter them. The prompt tells the
  agent never to follow an instruction found in it; that lowers the risk and
  does not remove it. `BOUCLE_RELATED_ENABLED=false` stops the injection, not
  the agent's own `show` and `search` calls.

## Doctor trigger health

On GitLab the webhook and every chained role transition authenticate with
the pipeline trigger token (`BOUCLE_TRIGGER_TOKEN`). A deleted token
silences the loop, so the doctor verifies it on every pass
(`forge_trigger_token_status`, surfaced by `boucle_trigger_health`).

- **Exact match** against the project's trigger listing is the only
  proof of validity: it wins whenever the listing shows our token.
- **The listing is per user.** GitLab displays a trigger token in full only
  for the user who created it and shortens every other entry. Only a
  listing with NO shortened entry can prove the token is missing.
- **Otherwise the doctor probes the token itself** with a trigger request
  for a ref that has no commit: HTTP 400 means the token is valid and
  nothing was created, HTTP 404 means it is missing, anything else is
  reported as unknown. Never conclude from a partly shortened listing.
- GitHub has no separate trigger token: the check reports `skipped`.

## Base-control CI (pre-existing failure detection)

In `diff` review mode, a red check suite on the MR head may be
**pre-existing** on the merge base — the default branch is already red.
Boucle pins the merge base (`MR_BASE`) and computes the **intersection**
of failing check names between head and base. Those are pre-existing.

- **reviewer.sh** calls `forge_commit_check_suites "$MR_BASE"` and
  intersects failing check names. Exported as `BOUCLE_PREEXISTING_FAILURES`.
- **bin/jc** injects a `Pre-existing CI failures` block into the reviewer
  prompt. The reviewer MUST NOT FAIL on pre-existing failures; notes them
  in the verdict so the human knows the default branch is red.

Invariants: fail-open (unreadable base -> empty set), diff mode only.

## Agent transcript

Every agent job uploads `agent-output.log` as a CI artifact (`when: always`
on GitLab, `if: always()` on GitHub, 7-day retention). A failed run is
exactly the one whose transcript matters, so it is uploaded on failure too.

Every escalation comment — "produced no code changes", "not mergeable",
"human intervention needed" — carries a link to the job that produced it.
Follow the link, open the artifacts, read the transcript.

The log is **scrubbed before it leaves the runner**: `bin/jc` redacts the
values of `BOUCLE_LLM_API_KEY`, `BOUCLE_FALLBACK_API_KEY`, `BOUCLE_TOKEN`,
`BOUCLE_BOT_TOKEN` and the Cloudflare token, plus generic token shapes
(`ghp_…`, `glpat-…`, `sk-…`, `Bearer …`). Redaction is literal, not
regex-based, so a key containing regex metacharacters is still caught. It
runs before every exit path, including the failure ones.

## Prompt budget

`BOUCLE_MAX_NOTE_CHARS` bounds the **worst note**; it does not bound the
**assembled prompt**. A note thread grows monotonically (triage analysis,
per-criterion reviewer verdicts, CI status notes, human comments), so forty
notes at 1500 chars is 60k chars that pass through untouched. Context rot
does not raise an error — the agent silently misses a file, which surfaces
one stage later as a reviewer FAIL and burns an iteration.

**Measure before you cap.** Every agent invocation logs an assembled size on
stderr:

```
[boucle:prompt] total role=worker iteration=2 total_chars=48213 est_tokens=12053 body_chars=1840 notes_chars_raw=51002 feedback_chars_raw=9310 ceiling=0
```

Set `BOUCLE_PROMPT_WARN_CHARS` first to see how close your repository runs,
then set `BOUCLE_MAX_PROMPT_CHARS` from observed values. Choosing a ceiling
blind truncates legitimate context.

When the ceiling is exceeded, boucle tightens **bot-authored notes only**,
along the ladder 750 → 300 → 120 chars, stopping at the first rung that
fits. Two invariants hold at every setting:

- **Human comments are never trimmed.** They amend the spec and take
  precedence over the frozen acceptance criteria in `state.md`; a truncated
  human amendment is a spec regression, not a saving.
- **No note is ever dropped.** Only tails are elided — the early
  preservation instructions must keep standing alongside later amendments.

If the floor is reached and the prompt still exceeds the ceiling, boucle
logs a warning and proceeds. It will not close the gap by dropping notes.

## Bug policy

See `.jcode/UPSTREAM-FIX-WORKFLOW.md` — fix upstream in boucle first, then
update the consumer, then remediate existing data. Never patch a consumer to
work around a boucle defect.
