---
name: boucle
description: |
  The boucle protocol — the labels, markers, state machine and handoff rules a
  boucle loop speaks. Use when interacting with a boucle loop on any consumer
  repository: reading or writing boucle:* labels, emitting or parsing
  <!-- boucle:* --> markers, posting a SHA-anchored verdict, driving an issue
  through triage/worker/reviewer/e2e, or answering "what is this loop waiting
  on". Runtime-agnostic and forge-agnostic (GitLab and GitHub).
---

# SKILL.md — Boucle protocol

> **Source of truth for the boucle protocol.** This file is the behavioral
> contract: the labels, markers, state machine, and handoff rules that boucle
> speaks. It is runtime-agnostic (does not reference jcode internals) and
> forge-agnostic (covers GitLab + GitHub). A local harness (opencode, jcode,
> pi, or any agent runtime that reads markdown) loads this skill to "speak
> boucle" — interact with a boucle loop on any consumer repo correctly.
>
> **Projection at install:** the engine ships `.jcode/skills/boucle/SKILL.md`
> as a relative symlink to `../../../SKILL.md` so a harness loads the protocol
> from the conventional skills directory. `bin/update` syncs this file into
> `ENGINE_DIR` too (`.boucle/SKILL.md` in a consumer), which is where that
> relative target resolves once the engine is nested. The source is this file;
> the symlink is the projection.
>
> **Engine-owned at the consumer root:** `bin/update` also projects a copy of
> this file to the consumer repo root. Line 1 of that copy is a
> `<!-- boucle:propagated v=1 engine=<version> sha256=<hex> -->` marker: it
> records the sha256 of the engine body it came from and states that the copy
> is ENGINE-OWNED. Edit the protocol HERE, upstream in
> `ankaboot-source/boucle` — a local edit is detected against the recorded
> sha256, backed up to `<file>.boucle-local-<hash>`, warned about, and named
> in the auto-update commit before the engine copy is written back.
> `ARCHITECTURE.md` is NEVER projected: at a consumer root that name is the
> consumer's own project document. Opt in with
> `BOUCLE_CONSUMER_ROOT_DOCS="SKILL.md ARCHITECTURE.md"` only if the engine
> really owns that path.
>
> **Enforcement:** `bin/check-doc-sync` validates that the labels and markers
> in the engine code match this file. A label or marker in code that is absent
> here fails CI red — this file is the spec, not a description.
>
> **Relationship to other charters:**
> - `AGENTS.md` — contribution conventions + mandatory principles. `LESSONS.yml` — lessons (incident
>   catalog). Lessons that state a current protocol invariant cross-reference
>   this file (`See SKILL.md §<id>`); the normative text lives here.
> - `ARCHITECTURE.md` — engine implementation (code structure, forge adapters,
>   CI stages). The *how*, not the *what*.
> - `CONTEXT.md` — identity, audience, philosophy, constraints. The *why*.
> - `README.md` — overview, getting started. The *entry*.

---

## 1. Invariants

The protocol rests on ten invariants. Every agent (CI or local harness) and
every human interacting with boucle MUST honor them. The LESSONS.yml lessons are
incident catalogs that instantiate these invariants; the normative statement
lives here.

### I1 — Forge-native

Boucle lives in the forge. NEVER introduce a new frontend, a server, or a
computer to keep running. The forge is the UI; labels are the state; comments
are the channel. (CONTEXT.md §7, LESSONS.yml lesson #55.)

### I2 — Label-driven state machine

Labels are the source of truth. No external database, no separate state API.
The state machine is driven by `boucle:*` labels (detail axis) + `boucle::status::*`
labels (gross axis: `bot`/`human`/`done`). A label change IS the state
transition. (CONTEXT.md §7.)

### I3 — Async by design

The human is not in front of the screen. Work happens asynchronously, driven
by labels and comments. The loop does not wait for a human reply — it progresses
to the next gate and parks at a human-readable state (`boucle:spec-review`,
`boucle:approval`, `boucle:human`). (CONTEXT.md §1.)

### I4 — Post-early

Post the comment or verdict FIRST, then refine. An incomplete draft posted is
ALWAYS better than a refinement never posted. Step-budget waste (the agent
exhausts its budget without posting) is bug #1. (LESSONS.yml lesson #1, #2, #5.)

**"Post early" means minimal but meaningful, not an empty placeholder.** A
draft MUST contain at least the content the human needs to act on it — for
triage, a rough `## Analysis` section (2-3 sentences restating the issue) and
a `## Metadata` section carrying a `Disposition`. An empty placeholder ("DRAFT — first-pass triage,
refining next.") is noise the human cannot act on: no analysis, no questions,
no criteria. The agent MUST read the issue body (already in its prompt as
`$BOUCLE_ISSUE_BODY`) before posting — "post early" does NOT mean "post
before reading the issue". (LESSONS.yml lesson #99.)

### I5 — Idempotence

All `bin/*` scripts and label writes MUST be idempotent. Re-running a script
produces no additional side effects. A label PUT that does not change the label
set is skipped (the forge records a Resource Label Event on every PUT, even a
no-op — CONTEXT.md §8). (LESSONS.yml lesson #4.)

### I6 — SHA-anchored verdicts

Reviewer and e2e verdicts MUST include the commit SHA as bare hex: no quotes, no
whitespace, no angle brackets. Exact format:
`<!-- boucle:verdict v=1 role=reviewer sha=abc123def456 -->`. The CI parser
FAILS if the format is not respected. (LESSONS.yml lesson #6, #41, #47.)

### I7 — Marker-based self-recognition

Boucle recognizes its own writes by an invisible stamp
(`<!-- boucle:agent -->`), NEVER by the actor's identity. A comment posted
without the stamp is treated as a human reply and routed. This is mono-user-safe
(when bot and human share an account, the marker discriminates; the actor does
not). Every comment a harness posts MUST carry the stamp, or dispatch will treat
it as a human reply and re-route. (LESSONS.yml lesson #55.)

The same marker discriminates note authorship in prompts: CI MUST tag every
note injected into an agent prompt `[<author> — boucle]` when its body carries
the stamp, `[<author> — human]` otherwise, and agents MUST classify authorship
by that tag — NEVER by the posting account (in mono-user mode the account is
shared, so identity discriminates nothing; a human amendment posted under the
bot's account is still a binding amendment, lesson #111). (LESSONS.yml lesson
#111.)

### I8 — Doc-as-code

A doc that describes a system that no longer exists is a bug. Charter docs are
maintained as part of each work cycle: triage identifies impacted docs, worker
updates them in the same MR, reviewer verifies conformance, e2e verifies
production match. `bin/check-doc-sync` enforces code ↔ SKILL.md sync in CI.
(AGENTS.md "Documentation self-maintenance".)

### I9 — Upstream-first

Fix upstream (in boucle) FIRST, then update the consumer, then remediate
existing data. NEVER patch a consumer to work around a boucle defect. NEVER
introduce a local workaround that won't be reported upstream. (CONTEXT.md §7,
`.jcode/UPSTREAM-FIX-WORKFLOW.md`.)

### I10 — Serial merge

Merges are serialized via `resource_group: boucle-merge`. Each rebase is
against a `master`/`main` that includes previously-merged MRs. NEVER
parallelize merges — a concurrent rebase against a stale branch produces
conflicts and race conditions. (CONTEXT.md §7, LESSONS.yml lesson #8.)

---

## 2. State machine

The state machine is two-axis: a **detail** label (`boucle:<state>`) that
answers "what is the loop doing?" and a **gross** label
(`boucle::status::<owner>`) that answers "whose side is this on?". In
mono-user mode (`BOUCLE_MONO_USER=true`) the gross axis is dropped (one actor
owns both sides — the question is meaningless).

### 2.1 Detail labels

| Label | Meaning | Owner (gross) |
|---|---|---|
| `boucle:triage` | Awaiting triage analysis | bot |
| `boucle:needs-info` | Triage needs more info from the reporter | human |
| `boucle:spec-review` | Spec validated by triage, awaiting human spec approval | human |
| `boucle:approved` | Human approved the spec (GitHub: label added by author) | bot |
| `boucle:todo` | Spec approved, queued for the worker | bot |
| `boucle:working` | Worker is running | bot |
| `boucle:review` | Worker shipped, awaiting reviewer verdict | bot |
| `boucle:approval` | Reviewer PASSed, MR ready, awaiting human MR approval | human |
| `boucle:merging` | Merger is running (rebase + merge) | bot |
| `boucle:done` | Loop complete (merged + e2e PASS) | done |
| `boucle:human` | Escalated to a human (iteration cap, unclear criteria, destructive change, etc.) | human |
| `boucle:blocked` | Waiting on a dependency (sub-issue not closed) | bot |
| `boucle:split` | Parent issue split into sub-issues, waiting for them | bot |
| `boucle:dnd` | Transient flag: spec gate auto-validated during DND window | (rides along) |
| `boucle:autonomous` | Transient flag: spec gate skipped per-issue opt-in | (rides along) |
| `boucle:recurring` | Context tag: issue is part of a recurring bug class (non-blocking, survives transitions) | (rides along) |
| `boucle:board` | The status-board issue (never dispatched) | — |
| `boucle:scheduled` | Issue created by a schedule (cron template) | — |
| `boucle:retro` | The retro's local per-run report issue (never dispatched) | — |
| `boucle:report` | Upstream retro proposal — anonymized case or plan, created on `BOUCLE_UPSTREAM_REPO` (never dispatched) | — |

**Removed (dead labels, pruned from `bin/setup`):** `boucle:spec-approved`.
MR approval uses the native forge Approve button (GitLab) or the
`boucle:approved` label (GitHub — no native Approve button on issues).
Spec approval uses a canonical emoji reaction (👍 ❤️ 🎉 🚀) on
`boucle:spec-review`, the `boucle:approved` label, or the magic word
`approved` — a text reply amends the spec and re-triggers triage, it
does NOT approve.

### 2.2 Gross labels

| Label | Meaning |
|---|---|
| `boucle::status::bot` | The loop owns the next action (issue assigned to bot) |
| `boucle::status::human` | A human owns the next action (issue assigned to human reporter) |
| `boucle::status::done` | Terminal (loop complete) |

### 2.3 State diagram

```mermaid
stateDiagram-v2
    [*] --> triage: boucle:triage added / bot assigned
    triage --> needs_info: triage needs more info
    triage --> spec_review: triage validated spec (Size S)
    triage --> todo: triage validated spec (auto / DND / autonomous)
    triage --> human: Size L / unclear criteria / destructive
    triage --> split: issue too big, split into sub-issues
    needs_info --> triage: human replied (note on needs-info)
    spec_review --> todo: human approved spec (👍 ❤️ 🎉 🚀 emoji)
    spec_review --> triage: human replied with amendment (re-triage)
    spec_review --> human: human rejected / no response
    todo --> working: worker started
    working --> review: worker shipped code
    working --> todo: worker no-changes / build-fail (retry, iter < max)
    working --> human: worker iteration cap / API down (exit 4)
    working --> triage: diff over BOUCLE_MAX_DIFF_LINES (re-split, opt-in)
    review --> approval: reviewer PASS
    review --> todo: reviewer FAIL (retry, iter < max)
    review --> human: reviewer FAIL (iter cap) / UNCERTAIN / no verdict
    review --> todo: human comment on the issue (amend)
    approval --> merging: human approved MR (native Approve button)
    approval --> review: MR updated (push to boucle/<iid>-<slug>)
    approval --> human: MR closed without merge
    approval --> todo: human comment on the issue / bot re-assigned (take back)
    merging --> done: merge succeeded + e2e PASS
    merging --> human: merge conflict / not mergeable
    done --> [*]
    human --> triage: human re-assigns bot (BOT_JUST_ASSIGNED)
    human --> triage: human comment, no prior worker work
    human --> todo: human comment on prior worker work
    human --> [*]: human closes issue
    split --> triage: all sub-issues closed (parent re-queued)
    blocked --> todo: dependency closed (unblock)
```

**Entry is opt-in.** An issue opened with no `boucle:` label does NOT enter
the state machine: it has no boucle state at all, and the loop never touches
it. A human hands it over by adding `boucle:triage` or by assigning the bot
(`BOT_JUST_ASSIGNED`) — the two edges out of `[*]` above. Issues boucle opens
for itself (schedules, triage sub-issues, the e2e follow-up) pass
`boucle:triage` at creation, so they enter through the same edge as anything
a human hands over. Setting `BOUCLE_ENTRY_MODE=auto` restores the legacy
behaviour, where the `issue opened` webhook alone was enough — appropriate
only for a tracker that exists for boucle and nothing else.

### 2.4 Transition table

The transition table is derived from the handoff primitives in §4. Every
transition is effected by `set_boucle_label <iid> <detail> <gross>` (lib/boucle.sh:626),
which preserves non-boucle labels, writes the detail+gross pair idempotently,
reassigns the issue (bot on `boucle::status::bot`, human reporter on
`boucle::status::human`), and fires the outbound notification on the
transition (never on the state).

---

## 3. Marker reference

Boucle communicates via invisible HTML-comment markers stamped on issue/MR
comments and via structural sections in comment bodies. The markers are
machine-readable; the structural sections are detected by pattern. A local
harness MUST use the markers correctly or dispatch will misroute its writes.

### 3.1 Self-recognition marker

| Marker | Format | Written by | Parsed by | Purpose |
|---|---|---|---|---|
| `<!-- boucle:agent -->` | bare HTML comment | `stamp_agent_marker` (bin/forge/common.sh:81) on every `forge_issue_note` / `forge_mr_note` | `has_agent_marker` (bin/forge/common.sh:92) in dispatch.sh:99-103 | Distinguishes boucle's own writes from human replies. The primary anti-loop guard (invariant I7). A harness posting a comment MUST carry this stamp or dispatch treats it as a human reply and re-routes. |

### 3.2 Triage markers

| Marker | Format | Written by | Parsed by | Purpose |
|---|---|---|---|---|
| `<!-- boucle:triage v=1 -->` | `v=1` (no attrs) | triage agent (final comment); draft promoted by triage.sh:178 (`sed s/draft role=triage/triage v=1/`) | triage.sh:163 (awk), collapse-duplicate-notes:71-72 (jq structural filter) | Marks a final triage comment. CI parser acts on it (sets disposition label, assigns, pauses). |
| `<!-- boucle:draft role=triage -->` | `role=triage` | triage agent (first-pass draft) | collapse-duplicate-notes:73 (filter), triage.sh:178 (promotion source) | Marks a draft triage comment. CI parser does NOT act on drafts; log-scraping fallback promotes to final when the agent exhausts its steps. |
| `<!-- boucle:obligations v=1 -->` | `v=1` | triage.sh:213 | (informational — marks the obligations section of a triage comment) | Marks the obligations block in a triage comment (what the human must do next). |
| `<!-- boucle:needs-info v=1 reason=no-key -->` | `v=1 reason=no-key` | triage.sh:92 (no-LLM-key gate) | triage.sh:55 (jq filter, idempotency check) | Marks a needs-info comment posted when the LLM API key is missing. Used for idempotency: triage checks if a no-key needs-info was already posted before re-posting. |
| `<!-- boucle:needs-info v=1 reason=profile -->` | `v=1 reason=profile` | lib/boucle-ci/triage.sh (first-issue profile determination, #186) | lib/boucle-ci/triage.sh (jq filter, idempotency check) | Marks the first-issue project-profile determination comment (detected `infra` on an auto/unset install). The human confirms by 👍/👎 reaction or a `profile: site\|infra` reply; no agent run is burned while it waits. |
| `<!-- boucle:profile-applied v=1 profile=infra -->` | `v=1 profile=infra\|site` | lib/boucle-ci/triage.sh (profile apply path, #186) | lib/boucle-ci/triage.sh (jq filter, idempotency check) | Marks the first-issue profile determination as applied (infra preset set, or site recorded). Once present, triage never re-posts a determination for the issue. |
| `<!-- boucle:diagram-missing v=1 kinds=<kinds> -->` | `v=1 kinds=<closed-set>` | gates.sh:169 (spec-completeness gate) | gates.sh (re-trigger triage) | Marks a spec that declares structural impacts (Size M/L) but is missing the required `## Diagram` section. CI re-triggers triage to add only the missing diagram. |
| `<!-- boucle:preview-missing v=1 kinds=<kinds> -->` | `v=1 kinds=<closed-set>` | gates.sh:227 (spec-completeness gate) | gates.sh (re-trigger triage) | Marks a spec that declares visual impacts (Size M/L) but is missing the required `preview.html` / `RENDER_REQUEST`. CI re-triggers triage to add only the missing preview. |
| `<!-- boucle:diagram-invalid v=1 rounds=<n> -->` | `v=1 rounds=<n>` or `v=1 state=exhausted rounds=<n>` | gates.sh (check_diagram_syntax_gate) | gates.sh (retry-bound count) | Marks a spec whose Mermaid diagram the parser rejects — the forge would render it as an error box. CI re-triggers triage to fix ONLY the diagram. After `BOUCLE_DIAGRAM_SYNTAX_MAX_RETRIES` rounds the marker carries `state=exhausted` and the spec goes to the human as-is instead of looping. |

### 3.3 Verdict markers (reviewer / e2e)

| Marker | Format | Written by | Parsed by | Purpose |
|---|---|---|---|---|
| `<!-- boucle:verdict v=1 role=reviewer sha=<hex> -->` | `v=1 role=reviewer sha=<short-sha>` | reviewer agent (final verdict); draft promoted by reviewer.sh:381 | reviewer.sh:357 (SHA-anchored), :362 (SHA-unanchored fallback) | Marks a final reviewer verdict. SHA MUST be bare hex (no quotes/whitespace/angle brackets) — invariant I6. |
| `<!-- boucle:verdict v=1 role=e2e sha=<hex> -->` | `v=1 role=e2e sha=<short-sha>` | e2e agent (final verdict); draft promoted by e2e.sh:192 | e2e.sh:179 | Marks a final e2e verdict. Same SHA contract. |
| `<!-- boucle:gate v=1 status=pass\|fail\|timeout exit=N sha=<hex> -->` | `v=1 status=pass\|fail\|timeout exit=<N> sha=<short-sha>` | reviewer stage (`boucle_review_gate` in lib/boucle-ci/reviewer.sh, on the issue) | worker job (`boucle_gate_feedback`, `boucle_gate_blocked_count` in lib/boucle-ci/reviewer.sh) | Deterministic gate outcome (`BOUCLE_GATE_COMMAND`) anchored to the MR head. `pass` = established fact in the reviewer prompt (`BOUCLE_GATE_EVIDENCE`); `fail`/`timeout` = the reviewer never ran, the body carries the last 4 KB of output and feeds the worker prompt (`BOUCLE_GATE_FEEDBACK`), and each block consumes an iteration. |
| `<!-- boucle:page-check v=1 status=pass\|fail\|advisory\|unavailable sha=<hex> exit=N new=N pre-existing=N informational=N -->` | `v=1 status=<s> sha=<full-sha> exit=<N> new=<n> pre-existing=<n> informational=<n>` | reviewer stage (`boucle_review_page_check` in lib/boucle-ci/reviewer.sh, on the issue) | worker job (`boucle_page_check_feedback`, `boucle_page_check_blocked_count` in lib/boucle-ci/reviewer.sh) | Default page-check battery outcome (`bin/page-check`: axe-core accessibility + internal link integrity) anchored to the MR head. `pass`/`advisory`/`unavailable` = established fact in the reviewer prompt (`BOUCLE_PAGE_CHECK_EVIDENCE`); `fail` = the reviewer never ran, the body carries the `PAGE: new` lines and feeds the worker prompt (`BOUCLE_PAGE_CHECK_FEEDBACK`), and each block consumes an iteration. Deliberately NOT `boucle:gate`: a shared marker would double-count the gate's iteration cap and hide its feedback. |
| `<!-- boucle:draft role=reviewer -->` | `role=reviewer` | reviewer agent (first-pass draft) | collapse-duplicate-notes:79, reviewer.sh:381 (promotion source) | Draft reviewer verdict. Parser does NOT act; log-scraping promotes on step exhaustion. |
| `<!-- boucle:draft role=e2e -->` | `role=e2e` | e2e agent (first-pass draft) | collapse-duplicate-notes:86, e2e.sh:187 (promotion source) | Draft e2e verdict. Same as above. |

### 3.4 Dependency / hierarchy markers

| Marker | Format | Written by | Parsed by | Purpose |
|---|---|---|---|---|
| `<!-- boucle:depends-on iids=N,M -->` | `iids=<comma-separated-IIDs>` | triage.sh:755 (on each dependent sub-issue) | bin/lib/depends-on.sh:38 (grep), dispatch.sh:427 (gate check) | Declares sub-issue dependencies. Dispatch gates the worker until all dep IIDs are closed. |
| `<!-- boucle:split-parent iids=N,M -->` | `iids=<comma-separated-IIDs>` | triage (split operation) | catchup.sh:66, doctor.sh:746, e2e.sh:75, triage.sh:518,520 (idempotency guard) | Marks the parent issue of a split with its sub-issue IIDs. Used to cascade closure and detect duplicate splits. |
| `<!-- boucle:blocked v=1 iids=N,M -->` | `v=1 iids=<comma-separated-IIDs>` | dispatch.sh:461, boucle.sh:1136 | (informational — marks the blocked note) | Posted on a sub-issue blocked by open siblings. The label `boucle:blocked` is the state; this marker is the note's machine-readable header. |
| `<!-- boucle:sibling-blocked v=1 sib=N -->` | `v=1 sib=<active-sibling-IID>` | dispatch.sh:508, .gitlab-ci.yml:997 | catchup.sh:86,94, e2e.sh:95,102 (jq parse) | Posted when a sibling sub-issue is still active (working/review/approval). The issue starts automatically once the sibling reaches done/closed — sibling issues share the same domain and run one at a time to avoid merge conflicts. |
| `<!-- boucle:unblocked v=1 by=N -->` | `v=1 by=<closed-dep-IID>` | catchup.sh:100, e2e.sh:109 | (informational — marks the unblock note) | Posted when a dependency closes and the worker starts. |
| `<!-- boucle:e2e-origin v=1 iid=N -->` | `v=1 iid=<origin-IID>` | e2e.sh (in the FAIL arm's follow-up body) | boucle.sh:705 (parse, to resolve the original issue from a follow-up) | Carries the original issue IID on a follow-up issue created by e2e FAIL, so the loop can cascade back. |
| `<!-- boucle:e2e-fail v=1 iid=N followup=M -->` | `v=1 iid=<origin-IID> followup=<followup-IID>` | e2e.sh (in the FAIL arm's link note) | (informational — links origin to follow-up) | Posted on the **original** issue when e2e FAILs, naming the follow-up that continues the work, immediately before the original is closed. NOT posted on the follow-up. |
| `<!-- boucle:e2e-escalation v=1 iid=N verdict=X -->` | `v=1 iid=<IID> verdict=<uncertain\|empty>` | e2e.sh (UNCERTAIN and no-verdict arms) | (informational — structured escalation) | Posted when e2e escalates to human due to UNCERTAIN verdict or no verdict (step exhaustion). Records the verdict reason. A FAIL verdict never produces this marker — it is not an escalation. |
| `<!-- boucle:sub-issue v=1 -->` | `v=1` | triage (split operation) | triage.sh:566 (skip in parent-body parsing) | Marks a sub-issue body. Used to avoid parsing sub-issue content as parent-issue content. |
| `<!-- boucle:recurring v=1 refs=N,M -->` | `v=1 refs=<comma-separated-IIDs>` | triage agent (optional `## Recurring theme` section) | triage.sh (parse + label), worker.sh (inject refs as context) | Recurring-theme declaration: flags the issue as part of a recurring class and cites prior closed issues. CI applies `boucle:recurring` (context tag surviving transitions). Worker receives prior-issue summaries to find the root cause. Non-blocking: never gates. |
| `<!-- boucle:impacts v=1 kinds=... -->` | `v=1 kinds=<comma-separated-kinds>` | triage agent (`## Metadata` section in the spec comment) | triage.sh (parse_impacts_marker), gates.sh (check_diagram_gate, check_preview_gate) | Structural/visual impact declaration (LESSONS.yml lesson #104): the triage declares which impacts this issue has from a closed set (architecture, data-model, process, state-machine, data-flow, deployment, ui, ux, design, none). CI cross-checks: a structural kind without a `<!-- boucle:diagram v=1 -->` marker → gate fails → triage re-triggered; a visual kind (ui/ux/design) without a `preview.html` + `RENDER_REQUEST` → gate fails → triage re-triggered. Drives the deterministic diagram/preview gate. |
| `<!-- boucle:diagram v=1 types=... -->` | `v=1 types=<comma-separated-Mermaid-block-types>` | triage agent (`## Diagram` section in the spec comment) | triage.sh (parse_diagram_marker), gates.sh (check_diagram_gate) | Diagram declaration: lists the Mermaid block types used in the `## Diagram` section (e.g. `erDiagram,flowchart`). CI cross-checks this marker against the `Impacts` field of `## Metadata`: a structural impact declared there without a `<!-- boucle:diagram v=1 -->` marker → gate fails → triage re-triggered. The Mermaid theme block (boucle.dev light/transparent) is defined in `templates/diagram-theme.md` — the static source of truth. |
| `<!-- boucle:diagram-missing v=1 kinds=... -->` | `v=1 kinds=<comma-separated-kinds>` | gates.sh:169 (check_diagram_gate) | (informational — re-trigger note) | Posted when a spec declares structural impacts (`## Metadata`) but lacks the required `## Diagram` section. Triage is re-triggered to add ONLY the missing diagram — it must re-read its previous spec in the Prior discussion, not re-analyze from scratch. |
| `<!-- boucle:preview-missing v=1 kinds=... -->` | `v=1 kinds=<comma-separated-kinds>` | gates.sh:227 (check_preview_gate) | (informational — re-trigger note) | Posted when a spec declares visual impacts (`## Metadata`) but lacks the required `preview.html` / `RENDER_REQUEST`. Triage is re-triggered to add ONLY the missing preview — it must re-read its previous spec in the Prior discussion, not re-analyze from scratch. |
| `<!-- boucle:diagram-invalid v=1 rounds=... -->` | `v=1 rounds=<n>` (+ `state=exhausted` once the bound is spent) | gates.sh (check_diagram_syntax_gate) | gates.sh (counts its own markers for the retry bound) | Diagram SYNTAX verdict (LESSONS.yml lesson #109). `bin/check-mermaid` runs every ```mermaid fence in the spec through a Mermaid parser that gives the forge's own verdict (`merman-cli parse`, parity-tested against mermaid.js 12.x); a parse error means the forge renders an error box instead of a diagram, so the gate blocks spec-review and re-triggers triage with the parser's own message. Fail-open when the parser is unavailable (no merman-cli, no network) — infrastructure never blocks the loop. |

### 3.5 Operational markers

| Marker | Format | Written by | Parsed by | Purpose |
|---|---|---|---|---|
| `<!-- boucle:board v=1 -->` | `v=1` | boucle.sh:268 (status board body) | (informational — identifies the board issue) | Marks the status-board issue body. Dispatch skips `boucle:board`-labelled issues; this marker is the body's stamp. |
| `<!-- boucle:catchup v=1 iid=N state=X target=Y -->` | `v=1 iid=<IID> state=<from> target=<to>` | catchup.sh (audit note on direct merge) | (informational — audit trail) | Posted when an MR is merged directly (not via the approval flow). `state` and `target` are bare detail words (`approval`, `done`) — no `boucle:` prefix. Records the state at merge time for audit. The `target` field is the terminal state the loop WOULD have applied pre-e2e-on-direct-merge; the actual terminal state is decided by the e2e verdict (PASS→done, FAIL/UNCERTAIN→human). An unrecognised detail state fails the catchup job non-zero instead of writing a note. |
| `<!-- boucle:front-impact v=1 result=none -->` | `v=1 result=none` | worker job (`boucle_front_impact_preview_line`, at the end of the MR description's `Preview: none` line); `bin/boucle front-impact` prints the same line for a harness | reviewer stage (`boucle_mr_has_no_front_impact`; `bin/jc` reads the exported `BOUCLE_FRONT_IMPACT_NONE`) | The worker published no preview because the change has no front impact (#386). In screenshot mode only this marker tells a capture skipped on purpose from a missing one: the reviewer grades the MR diff. |
| `<!-- boucle:commit sha=<hex> -->` | `sha=<short-sha>` | worker.sh:421-422 (in MR description + build marker) | (preview freshness assertion — worker.sh) | Anchors the MR/build to a commit SHA for preview freshness check (invariant I6-adjacent). |
| `<!-- boucle:diagnostic v=1 iid=N class=X trigger=Y -->` | `v=1 iid=<IID> class=<failure-class> trigger=<trigger>` | boucle.sh:475 (escalation diagnostic) | (informational — structured escalation) | Replaces the generic "human intervention needed" note with a structured diagnostic (failure class + evidence + recommended action). |
| `<!-- boucle:schedule id=<name> -->` | `id=<schedule-name>` | boucle.sh:201 (on scheduled issues) | boucle.sh (dedup — last firing marker) | Marks a scheduled issue with its template name. Used to prevent duplicate firings across sweeps. |
| `<!-- boucle:state v=1 -->` | `v=1` | boucle.sh:436 (`boucle_state_save`, on worker exit) | boucle.sh:462 (`boucle_state_restore`, on a cold state cache) | Per-issue loop state (iteration log, approach, tried-and-rejected, `last-outcome`) persisted on the issue so it survives an ephemeral runner, where `BOUCLE_STATE_CACHE` does not. Collapsed, and excluded from the notes injected into agent prompts (bin/jc) so it is never re-billed as prompt input. |
| `<!-- boucle:conflict-retry N -->` | `N=<retry-count>` | boucle.sh:1099 (on re-trigger after rebase conflict) | boucle.sh:1085 (jq parse, count retries) | Posted on each re-trigger after a rebase conflict. Bounded retry count — after N retries, the conflict is handed to the worker agent for resolution. |
| `<!-- boucle:post-merge-retry v=1 n=<n> -->` | `v=1 n=<attempt-count>` | `lib/boucle-ci/doctor.sh` (post-merge re-chain in the merging scan, #474) on every issue the doctor re-chains to post-merge | `lib/boucle-ci/doctor.sh` (the `merging` scan: the note is UPDATED in place; the last n counts the attempts) | The doctor's post-merge re-chain attempt counter. One marker note per issue, updated in place; when `n` reaches `BOUCLE_POST_MERGE_MAX_RETRIES` (default 3; `0` disables the cap) the doctor escalates to `boucle:human` with a `deploy-failure` diagnostic instead of re-chaining forever. The counter lives in the note, never in a count of note wording (the marker note is updated, so the wording lives once). |
| `<!-- boucle:file-blocked v=1 on=N paths=... -->` | `v=1 on=<active-issue> paths=<overlap>` | gates.sh:106 (check_file_gate — defer on file overlap) | gates.sh:192 (unblock path, last marker) | The file-impact gate (LESSONS.yml lesson #62): posted when a worker would edit files claimed by an in-flight sibling issue. The unblock path fires when the named blocker closes. |
| `<!-- boucle:files v=1 paths=... -->` | `v=1 paths=<impacted-files>` | triage agent (embedded in the spec comment's `## Metadata` section); worker job (lib/boucle-ci/worker.sh, refresh in a separate note after the branch diff) | worker job (jq, find last marker note excluding the spec comment) | File-impact declaration (LESSONS.yml lesson #62): the triage predicts the impacted files inside its spec comment, the worker refreshes the claim in a separate machine note with the actual branch diff. Consumed by `check_file_gate` to defer parallel workers on overlap. |
| `<!-- boucle:diff-size v=1 status=overflow lines=N limit=N -->` | `v=1 status=overflow lines=<count> limit=<limit>` | lib/diff-size.sh (`boucle_diff_size_gate` overflow note, #345) | `bin/jc` (raw `BOUCLE_ISSUE_NOTES` overflow banner) + triage agent (`Prior discussion`) | Marks a diff-size overflow note: the worker branch changed more lines than `BOUCLE_MAX_DIFF_LINES` (after `BOUCLE_MAX_DIFF_EXCLUDE`), so the reviewer was NOT invoked. The note carries the count, limit, top files and per-file breakdown; the issue is routed back to triage, which MUST answer `NEEDS-SPLIT` and partition the spec into Size S/M sub-issues — unless a human `limit:` note is newer than the overflow note, in which case triage re-queues the worker without splitting. The branch and its commits are preserved. A human comment whose first line is `limit: <n>` or `limit: off` overrides the limit for that issue. |
| `<!-- boucle:evidence-pack v=1 -->` | `v=1` | bin/build-evidence-pack (header first line of the evidence pack) | — | Marks the auto-generated evidence pack (charter doc snapshot + diff brief) attached to escalations. |
| `<!-- boucle:allow-list v=1 user=<username> -->` | `v=1 user=<author-username>` | boucle.sh (check_allow_list_gate — rejection note) | — | Posted on an issue whose resolved human reporter is not in `BOUCLE_ALLOWED_USERS`. The issue is not accepted by the loop (no role triggered). Fail-open when the variable is unset (legacy). |
| `<!-- boucle:interactive v=1 -->` | `v=1` | bin/boucle (cmd_pause, cmd_resume, cmd_restart — interactive harness) | — | Marks a comment posted by the interactive harness (`boucle pause`/`resume`/`restart`). Distinguishes a voluntary human takeover from a `boucle:human` escalation. Informational — dispatch does not act on it. |
| `<!-- boucle:approval-request v=1 -->` | `v=1` (no attrs) | reviewer agent (posted on the PR via `forge_mr_note` when `boucle_mono_user` is true) | doctor (jq: `select(.body \| contains("boucle:approval-request"))`, then `forge_note_reactions` polls for a canonical approval emoji) | Mono-user PR approval gate: GitHub blocks self-review, so the reviewer posts this note on the PR and the human reacts 👍 to approve. The doctor's `doctor_mr_approval_emoji` polls the note's reactions and triggers the merger when a non-bot user reacted with a canonical approval emoji (👍 ❤️ 🚀 🎉). Replaces the old `VERDICT: PASS` auto-merge (no human signal). |
| `<!-- boucle:approval-notice v=1 mr=<iid> -->` | `v=1 mr=<MR-IID>` | reviewer PASS branch (`lib/boucle-ci/reviewer.sh`, via `forge_issue_note` on the ISSUE) | reviewer PASS branch itself (`forge_issue_notes` + `contains(marker)`, to avoid posting the notice twice) | The MR `<iid>` awaits the human's approval. Posted on the ISSUE — not only as a suffix on the MR verdict note — so the author sees the approval request where they follow the loop's conversation. The MR iid is the idempotence key: a reviewer re-run for the same MR does not duplicate the notice, while a PASS for a different MR posts anew. Deliberately distinct from `boucle:approval-request` (the mono-user emoji-poll marker on the MR note). |
| `<!-- boucle:opt-out v=1 -->` | `v=1` (no attrs) | dispatch.sh:929 (human label-removal webhook, #124) | dispatch.sh:926 (idempotency — marker already present), doctor.sh:499 (unlabeled scan skip) | Posted when a human removes the `boucle:*` labels (GitLab `.changes.labels.previous` / GitHub `unlabeled` event): the explicit "leave the loop" signal. Idempotent — later events no-op against it. The doctor's unlabeled scan skips tombstones so the issue is never re-appropriated; re-adding `boucle:triage` or assigning the bot re-enters the loop normally. |
| `<!-- boucle:onboard v=1 user=<login> -->` | `v=1 user=<login>` | lib/boucle-ci/onboarding.sh (welcome issue body, #339) | The onboarding pass, via `forge_onboard_issue_lookup` (any state): the marker is the dedup **source of truth**, `BOUCLE_ONBOARDED` is only a cache | Marks the single welcome issue created for a new project member (human, active, access level ≥ Developer). The issue MUST carry NO `boucle:` label: an unlabelled issue stays outside the loop (`BOUCLE_ENTRY_MODE=label`), so the newcomer's replies never trigger triage or the worker. Emitted by the doctor's member poll — neither forge has a member webhook. |
| `<!-- boucle:charter v=1 doc=<name> -->` | `v=1 doc=<charter-doc>` (`CONTEXT.md`, `DESIGN.md`) | `lib/boucle-ci/charter.sh` (charter-bootstrap issue body, #453) | The charter pass itself, via `_charter_issue_lookup` (open AND closed listings, any state): the marker is the dedup **source of truth** — one offer per missing doc per project, ever; a failed lookup creates nothing | Marks the issue offering to generate ONE missing consumer charter doc. Gated by `BOUCLE_CHARTER_BOOTSTRAP` (off by default: zero forge calls). The issue DOES carry `boucle:triage` + `boucle::status::bot`, is assigned to the bot and chained explicitly (`chain_to_role <iid> ""`) — a bot-created issue is ignored by dispatch's anti-loop guard, so an un-chained offer would never be worked. Only a MISSING doc qualifies: `bin/check-design-charter` exit 1 (present but incomplete) is the consumer's own work and is never generated over. |
| `<!-- boucle:propagated v=1 engine=<version> sha256=<hex> -->` | `v=1 engine=<version> sha256=<64-hex>` | `propagation_write` (bin/lib/root-doc-propagation.sh) on a consumer-root `SKILL.md` | `propagation_marker_read` / `root_doc_drift_state` (bin/update, bin/doctor) | First line of a projected engine-owned doc. Records the sha256 of the engine body so `bin/update` detects local edits and backs them up instead of overwriting silently; the same line states that the file is engine-owned and must be edited upstream. |
| `<!-- boucle:ops-snapshot v=1 -->` | `v=1` | `lib/boucle-ci/ops-observe.sh` (agent-free ops collector, #204) on the issue | `lib/boucle-ci/ops-observe.sh` (idempotency: one note per issue, updated in place) | Marks the collapsed Fleet snapshot note (one row per inventory host: status, cause, OS, kernel, updates, reboot, failed units, containers, fingerprint). Posted by the credential-holding `ops-observe` job; triage/reviewer consume the same Markdown as read-only evidence. Agent jobs hold no host credential. |
| `<!-- boucle:plan v=1 sha=<hex> env=<group> -->` | `v=1 sha=<commit-sha> env=<inventory-group>` | `lib/boucle-ci/ops-plan.sh` (agent-free real-host dry-run on merge, #193) on every issue merged since the last release | `lib/boucle-ci/ops-plan.sh` (idempotency: one plan note per issue, updated in place) | Marks the "Next release plan" note: `ansible-playbook --check --diff` of the default-branch HEAD against the real hosts of `env`, per host changed/ok/failed counts, the collapsed diff, and the issues the next release ships. `sha` is the planned commit — `ops-apply`'s release gate refuses a release whose commit has no plan. NOTHING is changed by a plan. |
| `<!-- boucle:ops-rollback-done v=1 host=<hostname> -->` | `v=1 host=<hostname>` | `lib/boucle-ci/ops-safety.sh` (`boucle_ci_ops_rollback`, #194) on the escalation issue | `lib/boucle-ci/ops-safety.sh` (`ops_rollback_is_done`: the doctor's poll and the job's own re-check) | Marks the rollback RESULT note. It is the dedup key: whatever the outcome (rolled back / smoke still failing / command failed), the offer is spent — the doctor stops polling it and a second run is refused. |
| `<!-- boucle:ops-rollback-ref v=1 host=<hostname> ref=<release-ref> -->` | `v=1 host=<hostname> ref=<release-ref>` | `lib/boucle-ci/ops-safety.sh` (ops-apply smoke-failure escalation, #194) | (informational — never a trigger: `ops_rollback_pending` selects the `ops-rollback` marker only) | The rollback REFERENCE for a host that declares no `ops_rollback_cmd`: the pre-change digests and the instruction to restore the snapshot instead. It deliberately carries no trigger marker — an offer boucle could not honour would be worse than none. |
| `<!-- boucle:ops-rollout v=1 -->` | `v=1` | `lib/boucle-ci/ops-safety.sh` (`ops_rollout_report_post`, #194) on every issue the release ships | `lib/boucle-ci/ops-safety.sh` (idempotency: one rollout note per issue, updated in place) | Marks the per-release rollout report: per host the wave, tier, snapshot reference and outcome (applied / skipped / refused), plus the image digests recorded before each change. One note per issue, updated in place, so an issue always shows the latest release that shipped it. The job artifact `ops-rollout.md` is the authoritative record. |
| `<!-- boucle:ops-rollback v=1 host=<host> ref=<ref> -->` | `v=1 host=<hostname> ref=<release-ref>` | `lib/boucle-ci/ops-safety.sh` (ops-apply smoke-failure escalation, #194) on the escalation issue | `lib/boucle-ci/ops-safety.sh` (`ops_rollback_approved`: the LAST offer note on the issue, then its 👍 reactions; the `ops-rollback` stage re-reads `host` from it) | Marks the gated rollback OFFER for one changed host. **Nothing is rolled back without a human 👍 on this note**: the credential-holding job re-verifies the reaction itself (a doctor poll is a trigger, never the authorization) and refuses any host the offer does not name. Carries the image digests recorded BEFORE the change, so the rollback is a re-pin and not a guess. |
| `<!-- boucle:ops-plan-refused v=1 -->` | `v=1` | `lib/boucle-ci/ops-plan.sh` (`ops_plan_escalate`, #474) on the ONE dedicated plan-refusal issue it creates | `lib/boucle-ci/ops-plan.sh` (`ops_plan_escalate`: finds the open refusal issue by this marker before creating one) | Marks the dedicated `ops-plan` refusal issue. `ops-plan` runs on EVERY push to the default branch, so a deterministic refusal (unpinned `known_hosts`, missing playbook, no `ansible-playbook`) would otherwise open one issue per push: the marker makes the escalation idempotent — an existing open issue receives a note instead. The refusal is an infrastructure fact, so it is NEVER attributed to the issues merged since the last release tag; the body names them instead. Carries `boucle:human`: the next release tag stays refused until a plan exists for the commit it points at. |
| `<!-- boucle:ops-readiness v=1 -->` | `v=1` | `lib/boucle-ci/ops-readiness.sh` (ops collector, #204) on the issue | `lib/boucle-ci/ops-readiness.sh` (idempotency: one note per issue, updated in place) | Marks the human-facing readiness note ("Before boucle can manage this fleet"): only the missing prerequisites, each with the exact copy-paste command (observe identity, firewall, host-key re-pin, inventory/known_hosts, apply identity). Rewritten to the dated "Prerequisites met…" line once every host observes OK; never created when there is nothing to report. |
| `<!-- boucle:ops-posture v=1 -->` | `v=1` | `lib/boucle-ci/ops-posture.sh` (`ops_posture_report_issue`, patch-status gate, #475) on the posture report issue | `lib/boucle-ci/ops-posture.sh` (idempotency: one report issue, updated in place — find-then-create on the marker) | Marks the patch-status REPORT issue (opt-in via `BOUCLE_OPS_MAX_SECURITY_UPDATES`): per-host findings (security updates at/above the threshold, reboot pending too long, failed units, container versions behind the watch hook). The issue carries NO `boucle:*` label — it is a report for a human, and the fix is a rollout that ships with the next release tag, never a loop dispatch. Updated in place on every sweep; never a new issue per run. |

### 3.6 Markers NOT in code (do not emit)

| Marker | Status | Note |
|---|---|---|
| *(none currently)* | — | Keep this table empty — a marker that is documented here but emitted by code FAILs `bin/check-doc-sync`. |

### 3.7 Structural signals (not HTML comments)

| Signal | Format | Parsed by | Purpose |
|---|---|---|---|
| `## TL;DR` + `## Metadata` | two section headers in the same comment | collapse-duplicate-notes:71-72, triage.sh (PRE_RUN_TRIAGE_ID / COMMENT filters) | Structural final-comment detection for triage. A draft only has `## Metadata`; a final has both `## TL;DR` and `## Metadata`. Defense-in-depth: even if the agent uses the wrong marker, the parser won't act on a draft that lacks `## TL;DR`. Specs posted before the section merge carry a standalone `## Disposition` instead of `## Metadata` — the filters accept either. |
| `## Parent issue\n#N` | section header + issue reference | boucle.sh:699,768,774 (awk) | Resolves the parent IID from a sub-issue body. Used by `resolve_reporter_id`, `fetch-issue-attachments`, `maybe_close_parent`. |
| `## Depends on` | section header | bin/lib/depends-on.sh:57,61 (awk fallback) | Fallback parsing of dependencies when the `<!-- boucle:depends-on -->` marker is absent. Mirrors the `## Parent issue` pattern. |
| `## Approach` | section header in `state.md` | worker.sh:482 (sed extraction), :551 (MR description) | The worker's implementation approach, extracted from `state.md` into the MR description. The reviewer reads it to verify doc conformance. |
| `VERDICT: PASS\|FAIL\|UNCERTAIN` | line-anchored (`^VERDICT:`) | reviewer.sh:299,320,358,363; e2e.sh (same pattern) | The verdict line. MUST be start-of-line anchored in greps (LESSONS.yml lesson #41) — an unanchored grep matches shell traces containing the substring. |
| `Violated lessons: <ids \| none>` | line-anchored (`^Violated lessons:`), right after the `VERDICT:` line | reviewer agent; reviewer.sh (parse, reviewer outcome row) | The lessons in the reviewer's prompt whose ❌ the work reproduces, as `e<N>` or `l<N>` ids. Written on every verdict; `none` is a declared run, an absent line an undeclared one. Recorded on the reviewer's health row (`violated`, `violations_declared`) and in the metrics row (`violations`, `violations_n`, `runs_violations_declared`, `runs_pass_with_violations`). |
| `BOT_JUST_ASSIGNED` | assignee-change detection | dispatch.sh:504-539 | The unconditional "re-queue after boucle:human" mechanism (§4.1). Detected from `.changes.assignees` on the `issue update` webhook, not from a comment. A human comment also re-queues, but only to triage when no worker work exists on the issue. |
| Emoji `thumbsup` `heart` `rocket` `tada` | emoji award on a Note | dispatch.sh (`BOUCLE_SPEC_APPROVAL_EMOJIS="thumbsup heart rocket tada"`) | Spec approval + needs-info re-trigger. Valid on an issue at `boucle:spec-review` (approve spec) or `boucle:needs-info` (re-trigger after action). MR approval is the native Approve button, NOT an emoji. |
| Emoji `eyes` (👀) | emoji award on an **Issue** | written by triage.sh (`ack_issue_taken`, `BOUCLE_ACK_EMOJI="eyes"`); discarded by dispatch.sh | **Bot → human** acknowledgement: triage has picked the issue up. The only signal boucle writes as a reaction; deliberately outside the spec-approval set so it can never read as approval. Carries no routing meaning in either direction — dispatch skips issue-level 👀 events (§4.8). |

---

## 4. Handoff protocol

The handoff protocol defines how a human (via the forge UI or a local harness)
interacts with the loop. Every handoff is a webhook event routed by dispatch.
The primitives below are extracted from `lib/boucle-ci/dispatch.sh` — they are
the real mechanisms, not invented verbs.

### 4.1 Re-queue after `boucle:human` — bot reassignment, or a comment

Two re-queue paths exist, and they are **not** equivalent.

**Re-assigning the bot** is the unconditional one. When a human assigns the
bot to an issue (any idle state: `boucle:human`, `boucle:needs-info` without
reply, unlabeled, `boucle:todo`, `boucle:spec-review`), the `issue update`
webhook fires with an assignee change. Dispatch detects `BOT_JUST_ASSIGNED`
(dispatch.sh:504-539) and routes to triage from any idle state — EXCEPT
`boucle:approval`, where the implementation and the MR already exist: there
the assignment is
a take-it-back and re-triggers the **worker** (§4.6b), never triage. This
is the explicit "reopen and resume" signal.

**A plain note on an issue at `boucle:human` is routed by whether a worker
run ever left a durable trace** — `dispatch_human_note_work_exists` in
dispatch.sh, which checks, in order, an MR on `boucle/<iid>[-slug]` in any
state, a remote branch `boucle/<iid>[-slug]`, and a note carrying
`<!-- boucle:state v=1 -->`:

- **A trace exists** → the comment is feedback on an implementation. The
  worker re-runs with the full note thread injected (`BOUCLE_ISSUE_NOTES`).
- **No trace** → no spec was ever approved and nothing was implemented. The
  comment re-triggers **triage**, which re-reads the notes and posts an
  updated spec at `boucle:spec-review` for another approval round. An issue
  reaches `boucle:human` pre-implementation all the time: triage escalates
  there on its own (size L, `NEEDS-SPLIT` without parseable sub-issues,
  unreadable or incomplete spec, model failure), and an author can park an
  unapproved spec there by swapping `boucle:spec-review` for `boucle:human`.
  The worker MUST NOT run from a comment alone in that case — it would
  implement without an approved spec. There is no durable "spec approved"
  marker (the approval label is stripped by the next transition), so the
  absence of a worker trace routes to triage: **evidence never defaults to
  the worker.**
- A bot-authored note (carrying `<!-- boucle:agent -->`) or a note from the
  bot account is skipped before either routing.

**A local harness that wants to re-queue a `boucle:human` issue it intends
to have the worker re-implement MUST re-assign the bot, not post a comment.**
(LESSONS.yml lesson #11, #44.)

### 4.2 Spec approval — emoji only; a reply amends

To approve a spec (issue at `boucle:spec-review`), the human awards a
**`thumbsup` `heart` `rocket` or `tada` emoji** on the triage/spec-review
note (dispatch.sh, gated by `BOUCLE_SPEC_APPROVAL_EMOJIS="thumbsup heart
rocket tada"`). The emoji triggers `chain_to_role worker`. An emoji by the
bot account is skipped — only human emoji count.

A **text reply is NOT an approval** — it is a correction/amendment. A reply
re-triggers **triage** (`chain_to_role triage`), which re-reads the human's
notes and posts an **updated spec** back at `boucle:spec-review` for another
approval round. The triage validation message says so explicitly: *“A reply
never approves the spec.”* A bot-authored note (carrying
`<!-- boucle:agent -->`) is skipped before routing.

The doctor's orphaned-`boucle:spec-review` recovery mirrors this contract:
an emoji re-triggers the worker; a reply re-triggers triage.

The same emoji set re-triggers triage from `boucle:needs-info` (e.g. after
the user adds an API key following a no-key or quota-exhausted help message).

### 4.3 MR approval — native forge button

To approve an MR (issue at `boucle:approval`), the human clicks the forge-native
**Approve** button on the MR. This fires the `merge_request approved` webhook
(dispatch.sh:167-185) → `chain_to_role merger`. A 👍 emoji on the MR does NOT
trigger the merger (emoji approval is spec-only).

**Native-approval race** (reviewer.sh:487-497): if the human approves the MR
*before* the reviewer finishes (issue still at `boucle:review`), the `approved`
webhook is silently dropped (dispatch requires `boucle:approval`/`human`). The
reviewer's PASS branch checks `forge_mr_approvals` and triggers the merger
directly to recover.

### 4.3b MR events require loop ownership (#350)

Every MR arm (`update`, `reopen`, `unapproved`, `close`, `merge`) first checks
`dispatch_issue_owned_by_loop`: the issue must carry a `boucle:` label OR have
the bot assigned. The branch prefix `boucle/<iid>-<slug>` is a naming
convention, NOT an opt-in: an interactive (harness-owned) issue that uses it
gets a stated skip, never a reviewer/worker/catchup. The closed-issue guard
runs first and keeps its own diagnosis. The opt-out tombstone removes the
labels, so a tombstoned issue reads as not owned here too.

### 4.4 Push to `boucle/<iid>-<slug>` — re-review

A push to the worker branch (`boucle/<iid>-<slug>`) fires `merge_request update`
(dispatch.sh:187-205). For an issue owned by the loop (§4.3b): if the issue was
at `boucle:approval`, it reverts to `boucle:review` and re-runs the reviewer
(the approval is invalidated by the push). Otherwise it re-runs the reviewer
on the updated MR. For an issue the loop does not own, the webhook is a
legitimate no-op.

### 4.5 MR close — label-dependent

Closing the MR (not merging) fires `merge_request close` (dispatch.sh:207-258):
- `boucle:done` / `boucle:human` / `boucle:split` → no-op (terminal). A split
  parent has no work left: the stale MR a diff-size overflow leaves on its
  preserved branch is housekeeping to close, never a rejection to redo.
- `boucle:approval` → escalate to `boucle:human` (user decision).
- any other (`boucle:todo`/`working`/`review`/`merging`) → revert to
  `boucle:todo` + `chain_to_role worker` (fresh start).

### 4.5b MR events on GitHub — vocabulary translation

§4.3–4.5 describe the MR webhooks in the **GitLab** vocabulary, which is what
the router's `case` arms match: `open`, `update`, `close`, `reopen`,
`approved`, `unapproved`, `merge`. GitHub sends different words, and its
payload puts the MR under `.pull_request` rather than `.object_attributes`.
Both are normalized in dispatch before routing — `dispatch_github_mr_action`
for the verb, a two-shape jq filter for the branch and IID:

| GitHub event + action | GitLab action | Routes to |
|---|---|---|
| `pull_request` `synchronize` | `update` | reviewer (§4.4) |
| `pull_request` `closed`, `.pull_request.merged == true` | `merge` | catchup |
| `pull_request` `closed`, not merged | `close` | §4.5 |
| `pull_request` `opened` / `reopened` | `open` / `reopen` | §4.4 |
| `pull_request_review` `submitted`, state `approved` | `approved` | merger (§4.3) |
| `pull_request_review` `dismissed` | `unapproved` | reviewer |
| any other review (commented, changes requested) | *(none)* | stays a note (§4.6) |
| `ready_for_review`, `review_requested`, `edited` | *(none)* | skip |

A merge arrives as a close on GitHub; only `.pull_request.merged` tells the two
apart, and that bit decides catchup versus a worker re-run. `synchronize` must
also be in the workflow's `pull_request` trigger types — without it GitHub
never delivers the event, and a PR is checked once at open and never again on
later pushes.

### 4.5c Direct merge — catchup reconciles the label

A human MAY merge a `boucle/<iid>-<slug>` MR directly, bypassing the approval
circuit. The `catchup` job then reads the issue's detail label, records the
observed state in a `<!-- boucle:catchup -->` audit note, sets
`boucle:merging`, and chains to post-merge → e2e. The e2e verdict applies the
terminal label and closes the issue:

- `boucle:approval` → the direct merge is trusted; the audit note records
  target `done`, and e2e's PASS finalises `boucle:done`. The job exits 0.
- `boucle:triage`, `boucle:needs-info`, `boucle:spec-review`,
  `boucle:todo`, `boucle:working`, `boucle:review` → the bot did not validate
  completion; the audit note records target `human`, and e2e's
  FAIL/UNCERTAIN finalises `boucle:human`. The job exits 0.
- `boucle:done`, `boucle:human`, `boucle:split`, `boucle:blocked`,
  `boucle:merging` → terminal or in-progress; skip, because a duplicate run
  must NOT re-chain. Exit 0.
- No `boucle:` detail label → the issue is outside the loop; skip. Exit 0.

Catchup logs the observed detail state (or `<none>`) BEFORE it routes. An
unrecognised detail state exits non-zero with
`catchup: issue #N has unrecognised detail label '<value>'` — never an
unbound-variable crash and never a silent fall-through.

### 4.6 Comment on MR — worker re-run with feedback

A human comment on the MR (dispatch.sh:331-359) reverts the issue to
`boucle:todo` and re-runs the worker with `BOUCLE_ITERATION=verdicts+1` and the
MR notes injected as `BOUCLE_REVIEWER_FEEDBACK`. This is the feedback channel
that feeds human amendments forward (LESSONS.yml lesson #16, #53).

On GitHub the equivalent event is an `issue_comment` on a **pull request**:
the payload carries `.issue.number` (the PR number) with `.issue.pull_request`
non-null. dispatch must detect this via `dispatch_is_github_pr_comment`
(dispatch.sh:38-49) and route it to the same MR-note handler, resolving the
PR's source branch via `forge_mr_get` (it is not in the payload). Without
this, the PR's (empty) labels would trip the dispatch ABORT gate and human PR
feedback could never re-trigger the worker.

A note on the MR of a **closed issue** is a no-op: the closed-issue guard
runs before the approval gate and any label write, so the dispatch neither
relabels the closed issue nor chains the worker/merger (the worker refuses to
run on a closed issue). It posts one explanatory note on the MR telling the
human to reopen the issue to resume work. Without this guard a human comment
on a closed issue's MR relabelled it to `boucle:todo` and chained a no-op
worker, leaving the human with silence (observed on a consumer, 2026-12).

### 4.6b Comment on the issue at `boucle:review` / `boucle:approval` — worker re-run

A human note on the **issue** (not the MR) while it sits at `boucle:review`
or `boucle:approval` is feedback, a change request or a question. Dispatch
rewrites the label to `boucle:todo` and re-triggers the worker with the note
thread — exactly like `boucle:human` and the in-flight amend at
`boucle:working`: the existing branch and MR are reused, no new
implementation starts. Only a text note triggers work; an emoji award or
label churn does not. Re-assigning the bot at `boucle:approval` is the same
signal (a take-it-back), routed to the worker rather than triage (§4.1).
Consumer #432: both signals were silent no-ops before this branch existed.

### 4.7 Closed-issue guard

Any webhook (note/emoji/update) on a **closed issue** is a no-op
(dispatch.sh:385-411) — EXCEPT bot assignment, which is the explicit
"reopen and resume" signal (dispatch.sh:404-412). This covers **MR notes**
too (§4.6): a human comment on the MR of a closed issue neither relabels it
nor chains a role. A local harness MUST NOT re-trigger a closed issue by any
other means. (LESSONS.yml lesson #44.)

### 4.8 Anti-loop filters (apply to ALL events)

| Filter | Condition | Action |
|---|---|---|
| boucle's own comment | note body has `<!-- boucle:agent -->` marker | skip (I7) |
| boucle's own 👀 ack | emoji event, `awardable_type == Issue`, name canonicalizes to `eyes` | skip |
| bot-originated event | `ACTOR == BOUCLE_BOT_USERNAME` and action ≠ `merge` | skip |
| system note | `object_attributes.system == true` | skip (AGENTS.md #34) |
| non-boucle branch | source_branch does not start with `boucle/<iid>` | skip |

The 👀 filter is not redundant with the bot-identity filter: in mono-user
mode there is no bot account, so `ACTOR` is the human on *every* event —
including boucle's own reaction. Where emoji events reach dispatch at all
(`bin/setup` writes `emoji_events=false`, but a pre-existing hook may have
it on), triage's own acknowledgement would otherwise land on an issue still
labelled `boucle:triage` — a label that routes to triage unconditionally —
and the loop would re-triage itself.

A local harness posting a comment MUST let the stamp be applied (via
`forge_issue_note` / `forge_mr_note` or by including `<!-- boucle:agent -->`
manually) or its comment will be treated as a human reply and re-route the
loop. (I7.)

### 4.9 Cross-role chaining

Every role transition funnels through `chain_to_role <iid> <role> [var=value]`
(lib/boucle.sh:1030) → `forge_trigger_role` (bin/forge/gitlab.sh:503 /
github.sh:514), which fires a pipeline trigger with `BOUCLE_ISSUE` +
`BOUCLE_ROLE` + extra vars. A local harness does NOT call `chain_to_role`
directly — it sets the label and lets dispatch route on the next webhook, OR
it re-assigns the bot (§4.1) to re-trigger triage.

---

## 5. Forge abstraction contract

The engine speaks to the forge through a thin seam (`bin/forge/<forge>.sh` +
`bin/forge/common.sh`). A local harness interacting with boucle SHOULD use the
same primitives (or their forge-native equivalents) so its writes are
indistinguishable from the engine's.

| Primitive | Signature | Effect |
|---|---|---|
| `forge_issue_note <iid> <msg>` | post a comment on an issue (stamped `<!-- boucle:agent -->`) | |
| `forge_mr_note <mr_iid> <msg>` | post a comment on an MR (stamped) | |
| `forge_issue_labels_get <iid>` | read current labels (comma-separated) | |
| `forge_issue_labels_set <iid> <labels>` | write labels (replaces boucle: set, preserves non-boucle) | |
| `forge_issue_assign <iid> <user_id>` | assign the issue | |
| `forge_mr_diff <mr_iid>` | fetch MR diff | |
| `forge_mr_approvals <mr_iid>` | check native approval state | |
| `forge_mr_check_suites <mr_iid>` | fetch CI check suites | |
| `forge_trigger_role <iid> <role> [vars]` | trigger a role pipeline | |
| `set_boucle_label <iid> <detail> <gross>` | write detail+gross labels idempotently + reassign + notify | |

**Marker stamping is mandatory.** Every comment posted via `forge_issue_note`
or `forge_mr_note` carries `<!-- boucle:agent -->`. A harness that posts via the
raw forge API MUST add the marker manually, or dispatch will treat the comment
as a human reply (I7).

---

## 6. Branch contract

The worker branch is `boucle/<iid>-<slug>` (e.g. `boucle/42-fix-nav-link`).
`boucle_branch_name` (lib/boucle.sh) derives the slug deterministically from
the issue title: ASCII-only (accented Latin letters are folded to their ASCII
base, e.g. `é`→`e`, `ç`→`c`, `œ`→`oe`, `ß`→`ss`), lowercase, kebab-case, max
40 chars, truncated at a word boundary when possible. The pipeline runs under
`LC_ALL=C`, so the same title yields the same slug whatever locale the runner
exports — a locale-dependent name once forked a second branch and a second MR
for one issue. The name MUST stay deterministic — same issue → same branch
across iterations. When the title is empty, the fetch fails, or it has no
transliterable ASCII letter, the name falls back to the legacy bare
`boucle/<iid>`.

When an OPEN MR already exists for the issue, the worker reuses that MR's
`source_branch` instead of the computed name: `source_branch` is authoritative
(it carries every prior iteration, whatever the slug), it is fetched and
checked out from `origin`, and the retry strategies (reset/preserve/rebase)
apply to it in every runner state. This prevents a title edit (or a legacy
slug) from forking a second branch and a second MR. The reused branch MUST
carry the issue's `boucle/<iid>` protocol key — the same prefix-match rule as
the lookup — so a textual near-match (`boucle/4320-…` for issue 432) never
captures the checkout.

`boucle/<iid>` remains the **protocol key**: every MR lookup
(`forge_mr_lookup_by_branch`) prefix-matches on it, so an issue-title edit
that changes the slug can never break a lookup (LESSONS.yml #70, #71).

The lifecycle:
- **Worker** (CI, `lib/boucle-ci/worker.sh`) creates the branch from
  `master`/`main`, runs the agent, pushes, opens an MR targeting
  `master`/`main`. The agent does NOT create the branch.
- **Reviewer** reviews the MR diff / deployed preview.
- **Merger** rebases the MR onto `master`/`main` (serially, via
  `resource_group: boucle-merge`) and merges.
- **Catchup** reconciles a direct (human) merge: it records the observed
  detail state in a `<!-- boucle:catchup -->` audit note, sets
  `boucle:merging`, and chains to post-merge → e2e, which applies the
  terminal label and closes the issue. An unrecognised detail state fails
  the job loudly (see §4.5c).

A local harness taking over an issue at `boucle:human` SHOULD work on the
existing worker branch — `bin/boucle pause` prints its exact name — (not a
new branch) to preserve the worker's commits. If the branch is stale, rebase
onto `master`/`main` before pushing. If the branch is absent, create it from
`master`/`main` under the name `bin/boucle pause` prints.

**Never push to `master`/`main` directly** — the merger owns that transition.
A harness that pushes to `master`/`main` bypasses the serial-merge guard (I10)
and may produce conflicts with in-flight MRs.

---

## 7. Known gaps

- **Dogfood suspended.** The engine repo no longer dogfoods on a consumer
  (the origin site was split out). Dogfooding will resume via a dedicated test
  consumer once the engine/consumer separation is stable. Until then, the
  lessons in `LESSONS.yml` catalog the forward-looking operating principles; new classes of bugs are
  discovered on real consumers. (CONTEXT.md §1.)
- **Lesson numbering drift.** AGENTS.md has duplicate lesson numbers (#17,
  #22, #23, #24, #27, #28, #29, #41, #42, #47 appear twice). The doc's own rule
  says "never renumber — a pruned entry leaves a gap, not a shift", but
  collisions are not gaps. A curation pass will resolve this; until then,
  reference lessons by their unique first sentence, not by number alone.

---

## 8. Interactive mode

A local harness (opencode, jcode, or any agent CLI that reads markdown) can
take over a boucle issue, work on it interactively, and hand it back to the
loop. This section documents the commands, the protocol, and the conventions
the harness MUST respect.

### 8.0 The forge-native `/boucle` command

The `/boucle` command is a **user-facing capability** typed as an issue
comment — a forge-native observability surface, distinct from the local
`bin/boucle` harness below. It is read-only at MVP: **no agent invocation, no
label writes, no MR scope**. It gives the human the one thing labels cannot
carry: the content of an agent run and the detail of loop health, in the same
channel the loop already posts in (I1, CONTEXT.md §7).

**When to use it** — you want to see what the agent did without leaving the
issue; you want a quick health projection of the loop.

**Trigger phrases** (case-insensitive, anchored at the first non-empty line):

| Trigger | Verb | Returns |
|---|---|---|
| `/boucle log [role]` | `log` | Tail of `agent-output.log` of the most recent run of `<role>` (default: the role in flight, else the last completed) |
| `/boucle status` | `status` | `bin/health` projection (iterations, outcomes by role, cost total, last verdict SHA, role in flight) |
| `/boucle help` | `help` | the verb list + the non-redundancy rationale |
| `@<BOUCLE_BOT_USERNAME> log` | `log` | same as `/boucle log` (equivalent trigger form) |

**What it does NOT do** — no label changes (labels are control/state; `/boucle`
is observability — never duplicate label control, I2), no agent invocation at
MVP, no MR scope (issue comments only at MVP).

**Authorization** — `log`/`status`/`help`: actor ∈ {issue author, parent-issue
human author via `resolve_reporter_id`, one generation}. These are
observability of data the actor could already see in the CI UI — no new trust
boundary. The future `jc` verb is **maintainer-only**. System notes filtered
(lesson #34); closed-issue guard applies (except `help`, lesson #44).

**Forge asymmetries** — GitHub `log` is **post-completion only** (GitHub
Actions has no streaming log API); the future `tail` live-log verb is
**GitLab-only**. The post-completion `log` works on both forges.

**Non-redundancy note** — use labels for control; use `/boucle` for
observability. NEVER use `/boucle` to write a label, and NEVER use a label to
carry what `/boucle` observes.

### Commands

The `bin/boucle` wrapper exposes ten verbs. Forge identity (project,
host, forge type) is auto-detected from the `origin` git remote when CI
vars are absent — see §Forge auth below.

| Command | Action |
|---|---|
| `bin/boucle help` | Show usage with one-line description per command and examples. Also triggered by `-h`, `--help`, or no argument. |
| `bin/boucle list [state]` | List open boucle issues from the forge, grouped by boucle state. Optional filter: `list working`, `list human`, `list review`… Alias: `ls`. |
| `bin/boucle status <iid>` | Synthetic view: title, forge label, assignee, MR status, iteration count, `state.md` content, last 3 iterations. Works even without local `.boucle-state/<iid>/`. |
| `bin/boucle check <iid>` | Pre-work gate check: file-gate (overlap with in-flight issues), dependency gate, sibling gate. Consultation only — informs, does not block. |
| `bin/boucle log <iid>` | Prints `.boucle-state/<iid>/agent-output.log` (last run trace: tool calls, file reads, git operations). |
| `bin/boucle pause <iid>` | Human takes over. Sets `boucle:human`, saves previous state, posts a comment. |
| `bin/boucle resume <iid>` | Loop resumes. If the worker branch (`boucle/<iid>-<slug>`) has commits ahead → `boucle:review` (reviewer + merger). Otherwise restores the previous label. |
| `bin/boucle restart <iid>` | Loop takes the issue from scratch (`boucle:todo`). Does not restore previous state. |
| `bin/boucle done <iid>` | Interactive-mode housekeeping. Closes an issue that carries **no** `boucle:*` label and is not bot-assigned (the harness owns it) once its work has landed: posts one stamped evidence note, deletes only the `boucle/<iid>` / `boucle/<iid>-*` branches, closes the issue and reads the state back, then cascades (parent close, dependent unblock). Refuses an issue the loop owns, and refuses to close without evidence of landed work (a merged MR on a `boucle/<iid>`-prefixed branch, or a commit on the default branch whose subject carries `(#<iid>)`). On an already-closed issue it reads the evidence note to tell two states apart (#467): the note exists — an earlier `done` did the housekeeping, no-op; no note — the forge closed the issue itself at merge, so the note is posted and the branches are deleted, and only the close is skipped. Shared primitive: dispatch calls it on the MR merge webhook for unowned issues, and the doctor's unlabelled scan calls it as a backstop (#357). |
| `bin/boucle front-impact [branch]` | The deterministic front-impact verdict for the current branch (#386, LOOP.md §Front-impact gate): the rule the worker applies before publishing a preview, so a harness never decides by itself whether a change touches the front. Exit `1`: no front impact — prints the `Preview: none` line to paste in the MR description. Exit `0`: prints why the MR must carry a preview URL or an embedded screenshot. Reads `BOUCLE_PROFILE`, `BOUCLE_FRONT_PATHS` and `BOUCLE_NONFRONT_PATHS` from the environment, then the project's CI variables, then the root `.gitlab-ci.yml`. |

### Posting comments

Always use `bin/forge-note` (not raw `glab`/`gh` note commands) so the
`<!-- boucle:agent -->` marker is applied. Without the marker, dispatch
treats the comment as a human reply and re-routes the loop (I7).

```
bin/forge-note issue <iid> --message "comment body"
bin/forge-note issue <iid> --message-file /path/to/message.md
bin/forge-note issue <iid> --message-stdin < file
bin/forge-note mr <mr_iid> --message "comment body"
```

### Read-only inspection

```
bin/health <iid>        # per-issue health summary (iterations, outcomes, cost, verdict)
bin/doctor --audit      # read-only board audit (~20 checks)
```

### Excluded commands (CI-context only)

These `bin/*` commands require CI env vars and are NOT available locally.
Use the local alternatives:

| Excluded | Role | Local alternative |
|---|---|---|
| `bin/describe-images` | Describe images via vision model | The agent CLI reads the image directly with its `Read` tool (opencode supports vision) |
| `bin/fetch-issue-attachments` | Download issue uploads | `glab api projects/:id/issues/<iid>/notes` then `glab api .../uploads/:secret/:filename` (or `gh api ...`) |
| `bin/fetch-mr-attachments` | Download MR uploads | `glab api projects/:id/merge_requests/<iid>/notes` + download |
| `bin/build-evidence-pack` | Extract charter docs + diff brief | The agent CLI reads `AGENTS.md`, `CONTEXT.md`, `LOOP.md`, `SKILL.md` directly with `Read` |
| `bin/render-preview` | Render preview HTML → PNG | The agent CLI uses its own browser tool, or one Moli invocation: `moli fetch --lazy --resource --viewport 390x844 --wait done --dump screenshot_full <url> > shot.png` |
| `bin/collapse-duplicate-notes` | Dedupe bot notes | Not needed in interactive mode (the human controls what they post) |

### Forge auth in local mode

Set these env vars before running `bin/boucle` or `bin/forge-note`:

```bash
export BOUCLE_BOT_TOKEN="glpat-..."   # or GH_TOKEN for GitHub
export BOUCLE_FORGE_HOST="gitlab.com" # or github.com
export BOUCLE_PROJECT_PATH="org/repo" # project path
export BOUCLE_FORGE="gitlab"          # or "github"
```

The agent CLI can also use `glab`/`gh` directly for forge operations (list
MRs, view issues, etc.) — `bin/forge-note` is just a wrapper that applies the
`<!-- boucle:agent -->` stamp.

### Message templates

The `templates/` directory at the repo root contains one `.md` file per
boucle message type, with `{{placeholders}}`. These are the single source
of truth for the format. To produce a boucle-valid message:

1. Read the template (e.g. `templates/triage.md`).
2. Fill the placeholders with the actual content.
3. Post via `bin/forge-note issue <iid> --message-file <path>`.

| Template | Purpose |
|---|---|
| `templates/triage.md` | Triage comment (marker + unfolded TL;DR, Diagram, Questions and optional Creative proposals and Consequences; then a collapsed "Detailed spec" `<details>` block holding Analysis and one `## Criteria` section — acceptance, must-haves, non-goals; and one collapsed `## Metadata` section: impacts, impacted files, size, validation, disposition) |
| `templates/verdict-reviewer.md` | Reviewer verdict (marker + VERDICT: + Violated lessons:) |
| `templates/verdict-e2e.md` | E2e verdict (marker + VERDICT:) |
| `templates/state.md` | state.md seed (Goal, Approach, Tried and rejected, Awaiting human) |
| `templates/iterations.md` | iterations.md seed |
| `templates/interactive-pause.md` | Comment posted by `boucle pause` |
| `templates/interactive-resume.md` | Comment posted by `boucle resume` |

### Protocol

```
# 1. Check the issue state
boucle status <iid>

# 2. Take over
boucle pause <iid>
boucle check <iid>

# 3. Work in the agent CLI on the worker branch boucle/<iid>-<slug>
#    (read state.md, fill templates/, commit, push)

# 4. If new spec/conception was done:
#    fill templates/triage.md, post via bin/forge-note

# 5. Hand back to the loop
boucle resume <iid>   # if code pushed → review+merge
boucle restart <iid>  # if starting from scratch
```

### Critical rules

1. **Work on the worker branch `boucle/<iid>-<slug>`** (the name
   `boucle pause` prints), never push to `master`/`main` — the merger
   owns that transition (I10).
2. **Always use `bin/forge-note`** for comments — the `<!-- boucle:agent -->`
   stamp prevents dispatch from treating your comment as a human reply (I7).
3. **Run `boucle check`** before coding to avoid file-gate conflicts with
   in-flight issues.
4. **Use `templates/`** for any boucle-format message (triage, verdict,
   state.md) — do not improvise the format.
5. **Read `state.md` and `iterations.md`** before starting work — they
   contain the goal, acceptance criteria, and what previous iterations
   tried.
6. **Update `state.md`** (Approach section) and **append to
   `iterations.md`** after working — the loop's reviewer reads them.
7. **All code, templates, and CLI output are in English** — this matches
   the boucle convention (charter docs, agent prompts, CI scripts are all
   in English).
8. **Close an interactive-mode issue with `boucle done <iid>`** — never
   with a raw forge call, and never "later". An issue without a
   `boucle:*` label is outside the loop: catchup skips it and the
   doctor's label-driven recovery never sees it. The engine closes it
   automatically when its `boucle/<iid>*` MR merges (dispatch, same
   evidence gate, no loop chain) and the doctor's unlabelled scan
   backstops a missed webhook; the harness still runs `done` when it can
   observe the merge. `done` refuses to close without evidence that the
   work landed, so a failing run means the work is not merged — fix that,
   do not bypass it. **Run it even when the forge already closed the
   issue** (a closing keyword in the MR description closes it at merge):
   `done` tells that state apart from its own earlier run by the evidence
   note, posts the note and deletes the branches, and skips only the close
   (#467).

---

## 9. Failure mode framework

The invariants (§1) are the rules; this section names the *patterns* those
rules prevent. The LESSONS.yml lessons are incident catalogs that instantiate
these patterns — the framework gives them a shared vocabulary so a new failure
can be classified against a known class, not rediscovered from scratch.

The patterns below are adapted from the Multi-Agent Systems Architect body of
knowledge (distilled pipeline-design patterns that independently converge on
boucle's hard-won lessons). The mapping is boucle-specific: each pattern names
the detection signal, the recovery path, and the lessons that instantiate it.

### 9.1 Failure taxonomy

Every agent run in the loop can fail in one of seven modes. Each mode has a
detection signal and a recovery path already encoded in the engine.

| Failure mode | Description | Boucle detection | Boucle recovery | Lessons |
|---|---|---|---|---|
| **Hard** | Agent crashes, times out, or the provider is down | Empty agent log / no activity traces (`is_api_down`, exit 4) | Fallback provider → human escalation | #29, #30, #32 |
| **Silent** | Agent produces output but it is wrong, hallucinated, or a placeholder | Reviewer verdict FAIL; log-scraping fallback finds no verdict | Re-trigger worker with feedback; escalate on iteration cap | #1, #2, #5, #46 |
| **Partial** | Agent exhausts step budget mid-draft (comment/verdict not posted) | No posted note with final marker; draft marker found in stdout | Log-scraping fallback promotes draft to final | #1, #27, #45, #47 |
| **Contradiction** | Reviewer PASSes but human amendments are unaddressed | Reviewer grades against frozen criteria, ignores amendments | Feed amendments forward; reviewer MUST verify each amendment | #16, #53 |
| **Cascade** | One role's bad output poisons downstream (stale preview, orphaned commit) | Preview SHA mismatch; empty MR (`commits_status`) | Re-trigger worker from preserved state; NEVER `reset --hard` a committed branch | #21, #22, #51 |
| **Loop** | Rebase-conflict re-trigger never converges; doctor re-triggers a stuck issue | `<!-- boucle:conflict-retry N -->` count; iteration cap | Bounded retry → hand conflict to agent → escalate | #43, #61, #63 |
| **Context** | Agent ignores instructions (context overload, lost state across iterations) | `state.md` re-seeded; `iterations.md` absent | Persist `.boucle-state/` to `$BOUCLE_STATE_CACHE`; restore at startup | #28 |

A new incident that does not fit one of these seven modes is a new class of
failure — the worker MUST add a lesson AND a taxonomy entry. A new incident
that does fit a known mode is an instance, not a new class — the worker adds a
lesson cross-referencing the mode, not a new taxonomy entry.

### 9.2 Circuit breaker

The fallback-provider logic (lesson #30) is a circuit breaker. The states:

| State | Boucle behavior | Transition |
|---|---|---|
| **CLOSED** (normal) | Primary provider runs the agent. Track failure via `is_api_down` / `is_quota_exhausted`. | ≥1 failure (empty log, quota error) → **OPEN** |
| **OPEN** (failing) | Do not call the primary. If `BOUCLE_FALLBACK_PROVIDER` is set, try the fallback model. If fallback also fails → human escalation. | Fallback succeeds → **HALF-OPEN**; fallback fails → human |
| **HALF-OPEN** (testing recovery) | Fallback run completed. Next run attempts the primary again. | Primary succeeds → **CLOSED**; primary fails → **OPEN** |

The exit-4 path (`bin/jc` exits 4 on empty log / no activity) is the trip
mechanism. The diagnostic comment posted on the issue names the model and
tells the human to check API status — this is the "always produce something"
rule (§I4) applied to the failure path itself.

### 9.3 Fallback chain

Every role in the loop has a fallback chain. The system MUST always produce
*something* — a structured degraded response beats a silent failure (§I4).

| Priority | Agent | Condition | Boucle implementation |
|---|---|---|---|
| 1 (primary) | Full-capability model (e.g. deepseek-v4.1-flash) | Default | `AGENT` env var per role |
| 2 (fallback) | Fallback model on exit-4 | Primary down / quota exhausted | `BOUCLE_FALLBACK_PROVIDER` + `BOUCLE_FALLBACK_MODEL_<ROLE>` (lesson #30) |
| 3 (degraded) | Log-scraping fallback (post from stdout) | Agent exhausted steps before posting | `bin/jc` scrapes `agent-output.log` for drafted verdict/triage (lessons #27, #47) |
| 4 (human) | Human escalation | All automated paths fail | `boucle:human` + diagnostic comment (lesson #59) |

### 9.4 HITL gate calibration

`boucle:human` is the HITL gate. The calibration problem applies directly:

- **Over-escalation** → the human rubber-stamps → the gate is theater. Caused
  by: iteration cap too low, reviewer too strict, doctor too aggressive.
- **Under-escalation** → the human never sees edge cases → false confidence.
  Caused by: reviewer PASSing unaddressed amendments (lesson #53), doctor not
  scanning `boucle:merging` (lesson #68).

Gate placement in boucle is label-driven, not code-driven:

| Gate | Label | Criterion | Type |
|---|---|---|---|
| Spec review | `boucle:spec-review` | Triage validated spec (Size S) | Blocking approval (human replies/emoji) |
| MR approval | `boucle:approval` | Reviewer PASSed | Blocking approval (native Approve button) |
| Escalation | `boucle:human` | Iteration cap / UNCERTAIN / destructive | Blocking review (human acts) |
| DND skip | `boucle:dnd` (transient) | DND window active | Auto-skip with trace (lesson #47) |
| Autonomous skip | `boucle:autonomous` (transient) | Per-issue opt-in | Auto-skip with trace (lesson #47) |

### 9.5 Observability contract

The engine's observability is `agent-output.log` + the marker/verdict system.
The minimum per-run record:

| Field | Boucle source | How to access |
|---|---|---|
| trace_id | `BOUCLE_ISSUE` + `BOUCLE_ROLE` + pipeline ID | CI variables |
| agent_id | `$AGENT` (model name) | env var |
| latency | job duration | CI job timing |
| input/output tokens | agent stdout (if logged) | `agent-output.log` |
| output | posted comment / verdict | forge API |
| confidence | verdict (PASS / FAIL / UNCERTAIN) | `VERDICT:` line |
| status | success / failure / partial / escalated | exit code + label transition |
| errors | agent stderr + `bin/jc` diagnostics | `agent-output.log` |

The root-cause analysis protocol maps to the doctor's audit: identify blast
radius (which issue/MR), trace backward (which role produced the bad output),
isolate the failure (agent vs upstream vs inter-role contract), classify
(prompt ambiguity / context overload / model limitation / schema mismatch /
missing info), fix + regression test.

### 9.6 Context budget

The loop's context management is `state.md` + `iterations.md` persisted to
`$BOUCLE_STATE_CACHE` (lesson #28). This is the "structured state object"
pattern: each role reads only its required fields (goal, approach, tried,
awaiting) and writes only its output fields. The checkpoint is the
`iterations.md` append — a compressed record of what was tried, so the next
iteration does not re-discover it.

---

## See also

- [AGENTS.md](AGENTS.md) — contribution conventions + lessons learned (incident catalog)
- [ARCHITECTURE.md](ARCHITECTURE.md) — engine implementation (code structure, forge adapters, CI stages)
- [CONTEXT.md](CONTEXT.md) — identity, audience, philosophy, constraints
- [README.md](README.md) — overview, getting started
- [.jcode/UPSTREAM-FIX-WORKFLOW.md](.jcode/UPSTREAM-FIX-WORKFLOW.md) — upstream fix workflow
