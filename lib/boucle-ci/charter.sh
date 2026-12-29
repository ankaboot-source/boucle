#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2154
# lib/boucle-ci/charter.sh — charter bootstrap (#453).
#
# Every role reads the consumer's charter docs: the triage needs the project's
# constraints before proposing scope, the worker needs the design tokens before
# touching UI, the reviewer needs a charter to check conformance against. A
# consumer that has neither CONTEXT.md nor DESIGN.md therefore gets silently
# degraded work — nothing fails, the loop just knows less.
#
# A DESIGN.md gets one weak signal today (bin/doctor --audit prints an advisory
# nobody reads, and it collapses "missing" and "incomplete" into it); CONTEXT.md
# gets none. This pass turns the gap into a dispatched issue the loop then
# implements, and the human reviews it at the normal spec and MR gates.
#
# Opt in with BOUCLE_CHARTER_BOOTSTRAP=true. Each missing doc becomes ONE issue
# per project, ever: the body's trailing `<!-- boucle:charter v=1 doc=<name> -->`
# marker is the dedup SOURCE OF TRUTH, looked up on the forge in ANY state
# (open or closed) before creating. A lookup that FAILS creates nothing (fail
# closed: a duplicate issue is noise on the human's board, and worse than a
# late one).
#
# Detection is deliberately conservative:
#   - CONTEXT.md: any file at the path is the consumer's, so only an ABSENT
#     file is a bootstrap case.
#   - DESIGN.md: bin/check-design-charter decides, and its exit codes are the
#     contract — 0 present, 1 present but INCOMPLETE (not a bootstrap case:
#     generating over a consumer's partial charter would overwrite their work),
#     2 missing/unreadable (the only bootstrap case).
#
# Fail-open throughout: the pass NEVER fails a doctor pass. The sweep runs
# BEFORE the adaptive-cadence early return (see doctor.sh), because a new
# charter artefact moves no issue label and can never wake the sweep by board
# fingerprint.
#
# Environment:
#   BOUCLE_CHARTER_BOOTSTRAP — false (default); true/1/yes/on enables
#   BOUCLE_WORKSPACE         — checkout root the charter docs are read from
#   BOUCLE_HOME              — engine dir (bin/check-design-charter lives here)
#   BOUCLE_BOT_ID            — bot identity to assign the offer to (numeric on
#                              GitLab, login on GitHub — bin/forge/common.sh)

# _charter_lc <text> — lowercase (env switches are compared case-insensitively).
_charter_lc() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

# _charter_marker <doc> — the exact marker line for one charter doc. The
# literal is shared by the body composer and the lookup, so the two can never
# drift: test/charter-bootstrap.bats pins the shape.
_charter_marker() {
  printf '<!-- boucle:charter v=1 doc=%s -->\n' "$1"
}

# _charter_title <doc> — the issue title for one missing doc.
_charter_title() {
  local doc="$1"
  case "$doc" in
    CONTEXT.md) printf 'docs: write the missing project context charter (CONTEXT.md)\n' ;;
    DESIGN.md) printf 'docs: write the missing design charter (DESIGN.md)\n' ;;
    *)
      echo "[boucle] skip: charter ($doc) — no title is defined for this doc" >&2
      return 1
      ;;
  esac
}

# _charter_state <doc> — print `present`, `incomplete` or `missing` for one
# charter doc at the workspace root. Exit status is the contract: 0 means the
# state was decided, non-zero means it could NOT be (no usable detector), and
# the caller then creates nothing — an unreadable state must never be read as
# "missing", or the pass would offer to generate over a file that exists.
_charter_state() {
  local doc="$1" ws path checker rc=0
  ws="${BOUCLE_WORKSPACE:-.}"
  path="$ws/$doc"
  case "$doc" in
    CONTEXT.md)
      # `-e`, not `-f`: anything at that path is the consumer's artefact.
      if [ -e "$path" ]; then
        printf 'present\n'
      else
        printf 'missing\n'
      fi
      return 0
      ;;
    DESIGN.md)
      checker="${BOUCLE_HOME:-}/bin/check-design-charter"
      if [ -z "${BOUCLE_HOME:-}" ] || [ ! -x "$checker" ]; then
        echo "[boucle] skip: charter (DESIGN.md) — bin/check-design-charter is unavailable, so missing and incomplete cannot be told apart" >&2
        return 1
      fi
      "$checker" "$path" > /dev/null 2>&1 || rc=$?
      case "$rc" in
        0) printf 'present\n' ;;
        1) printf 'incomplete\n' ;;
        2) printf 'missing\n' ;;
        *)
          echo "[boucle] skip: charter (DESIGN.md) — bin/check-design-charter exited $rc, which is none of PASS (0), incomplete (1) or missing (2)" >&2
          return 1
          ;;
      esac
      return 0
      ;;
    *)
      echo "[boucle] skip: charter ($doc) — no detector is defined for this doc" >&2
      return 1
      ;;
  esac
}

# _charter_scan_list <json-list> <doc> — print the first IID whose body carries
# the EXACT marker line for <doc>, or nothing. Both listing shapes are accepted:
# the normalized one ({iid,description}, forge_issue_list_closed_recent) and the
# raw forge one ({number,body}, GitHub's forge_issue_list_all). Matching is
# whole-line and anchored: a marker quoted inside prose is not a marker, and a
# doc named CONTEXT.md never matches CONTEXT.md.bak.
_charter_scan_list() {
  local json="$1" doc="$2" marker rows=""
  marker=$(_charter_marker "$doc")
  rows=$(printf '%s' "$json" | jq -r --arg m "$marker" '
    if type == "array" then
      .[] | select(type == "object")
      | select(has("pull_request") | not)
      | select((.description // .body // "") | tostring
          | split("\n")
          | map(sub("[[:space:]]+$"; ""))
          | any(. == $m))
      | (.iid // .number // empty) | tostring
    else empty end' 2> /dev/null) || rows=""
  [ -n "$rows" ] || return 0
  printf '%s\n' "$rows" | head -n 1
}

# _charter_issue_lookup <doc> — IID of the charter-bootstrap issue whose body
# carries the marker for <doc>, in ANY state, or nothing when there is none.
#
# The EXIT STATUS is the contract, exactly as the welcome-issue lookup documents
# it (bin/forge/common.sh §Contract: welcome-issue lookup): 0 means the search
# completed — empty stdout then means "none exists" — and non-zero means the
# search itself could not answer. A caller MUST NOT read a failure as "none
# exists".
#
# Neither forge exposes a marker search for this contract yet, so the search is
# assembled from the two generic listings. The closed one is asked FIRST on
# purpose: it is the only listing whose contract is honest on both backends
# (non-zero exit on a failed search), so it doubles as the positive control for
# the open listing, which answers `[]` on failure on GitLab (with a
# `[boucle] skip:` line on stderr, the documented "array or why" contract of a
# forge list helper) and silently on GitHub.
_charter_issue_lookup() {
  local doc="$1" errf="" open="" closed="" rc=0 hit=""

  declare -F forge_issue_list_all > /dev/null 2>&1 || return 1
  declare -F forge_issue_list_closed_recent > /dev/null 2>&1 || return 1
  errf=$(mktemp 2> /dev/null) || return 1

  closed=$(forge_issue_list_closed_recent 2> "$errf") || rc=1
  if [ "$rc" -eq 0 ]; then
    open=$(forge_issue_list_all opened 2> "$errf") || rc=1
  fi
  if [ "$rc" -eq 0 ] && grep -q '^\[boucle\] skip:' "$errf" 2> /dev/null; then
    # A list helper that could not answer says why on stderr and still prints
    # an array; the skip line is the only way to tell the two apart.
    rc=1
  fi
  rm -f "$errf" 2> /dev/null || true
  # A listing that is not a JSON array did not answer, whatever its exit
  # status: a throttle page, an error body or an empty reply MUST NOT be read
  # as "no marker exists", or the pass would create a duplicate.
  if [ "$rc" -eq 0 ]; then
    printf '%s' "$closed" | jq -e 'type == "array"' > /dev/null 2>&1 || rc=1
  fi
  if [ "$rc" -eq 0 ]; then
    printf '%s' "$open" | jq -e 'type == "array"' > /dev/null 2>&1 || rc=1
  fi
  [ "$rc" -eq 0 ] || return 1

  hit=$(_charter_scan_list "$open" "$doc")
  if [ -z "$hit" ]; then
    hit=$(_charter_scan_list "$closed" "$doc")
  fi
  [ -z "$hit" ] || printf '%s\n' "$hit"
  return 0
}

# _charter_body <doc> — the issue body for one missing doc: what the file must
# contain (the engine's own section list, or the sections the design-charter
# checker enforces), then the dedup marker last.
_charter_body() {
  local doc="$1" body="" marker
  marker=$(_charter_marker "$doc")
  case "$doc" in
    CONTEXT.md)
      body=$(
        cat << 'EOF'
This project has no `CONTEXT.md`. The loop reads that file at the repository
root on every run — the triage for the constraints a proposal must respect,
the worker for the stack and its conventions, the reviewer for the charter it
checks conformance against. Without it every role knows less than it should,
and nothing fails: the work is just quietly worse.

## What the file must contain

Create `CONTEXT.md` at the repository root with these sections, in this order,
mirroring the engine's own. Keep it factual and short — it is prompt input on
every run, not marketing.

1. **Identity** — what the project is, in one paragraph, and its canonical
   name.
2. **Features** — one bullet per shipped behaviour, stating what the user
   gets, not which file implements it.
3. **Target audience** — who it serves, and who it does not.
4. **Tech stack** — a table: layer / technology, including the CI system, the
   test runner and the deployment target.
5. **Philosophy** — the non-negotiable principles a contribution must respect.
6. **Governance** — who decides on evolution, who may contribute, how review
   works.
7. **Technical constraints** — what the project refuses to add, and why.

## Constraints

- Derive every statement from the repository: the stack from the manifests and
  the CI files, the features from the README and the merged changes, the
  constraints from the configuration. Mark anything that cannot be established
  as unknown — never invent it.
- English, explicit and imperative tone, Mermaid for any diagram.
- Do not touch any other file.
- In the MR description, state which files each section was derived from.

The human reviews the spec and the MR as usual.
EOF
      )
      ;;
    DESIGN.md)
      body=$(
        cat << 'EOF'
This project has no `DESIGN.md`. The worker reads that file before any UI work
and it overrides generic design recommendations; `bin/check-design-charter`
validates it. Without it, UI work is judged against nothing — and the loop's
design guidance defaults to generic advice instead of this project's system.

## What the file must contain

Start from `.jcode/DESIGN-template.md` (the engine's template, shipped with
this install) and fill it in for this project. `bin/check-design-charter
DESIGN.md` MUST exit 0 before the MR is opened.

Required sections — the checker fails without them:

- `## 1. Product context`
- `## 2. Design tokens`
- `## 3. Motion`
- `## 4. Components`

Recommended sections — the checker warns when they are missing:

- `## 5. Content & tone`
- `## 6. Iconography`
- `## 7. Visual foundations`

The Colors table MUST define one row per token: `--surface-base`,
`--surface-raised`, `--text-primary`, `--text-secondary`, `--accent`,
`--border`, `--destructive`.

The charter MUST cite both contrast rules (`4.5:1` for body text, `3:1` for
large text and UI boundaries), MUST leave no `<...>` placeholder, and MUST NOT
give every token the same value — that is what the template looks like
unfilled.

## Constraints

- Derive the values from what already ships: the CSS custom properties, the
  component library, the fonts and spacing in use. Where the project has no
  design system yet, propose one and say so — the charter is the reference
  every later UI change is judged against, so it must be a decision, not a
  copy of the template.
- Do not touch any other file.
- Run `bin/check-design-charter DESIGN.md` before finishing and paste its
  output in the MR description.

The human reviews the spec and the MR as usual.
EOF
      )
      ;;
    *)
      echo "[boucle] skip: charter ($doc) — no body is defined for this doc" >&2
      return 1
      ;;
  esac
  [ -n "$body" ] || return 1
  printf '%s\n\n%s' "$body" "$marker"
}

# _charter_bootstrap_one <doc> — one doc's pass: detect, dedup on the forge
# marker, then create + assign + chain. Never exits non-zero.
_charter_bootstrap_one() {
  local doc="$1" state existing iid body assignee

  state=$(_charter_state "$doc") || return 0
  case "$state" in
    present)
      echo "charter: $doc is present — nothing to bootstrap"
      return 0
      ;;
    incomplete)
      # NOT a bootstrap case: an incomplete charter is the consumer's to
      # finish, and generating over it would overwrite their work.
      echo "charter: $doc is present but incomplete — left to the project (bin/check-design-charter exits 1), nothing created"
      return 0
      ;;
    missing) ;;
    *)
      echo "charter: WARN — could not read the state of $doc ('$state') — nothing created" >&2
      return 0
      ;;
  esac

  # An existing marker means the offer was already made, in ANY state: the
  # issue may be open, in flight, or closed by a human who declined. Never
  # re-offer it.
  if ! existing=$(_charter_issue_lookup "$doc"); then
    echo "charter: WARN — could not look up an existing $doc bootstrap issue — creating nothing this pass (a duplicate issue is worse than a late one)" >&2
    return 0
  fi
  if [ -n "$existing" ]; then
    echo "charter: $doc already has bootstrap issue #$existing — not re-offering"
    return 0
  fi

  body=$(_charter_body "$doc") || {
    echo "charter: WARN — no issue body is defined for $doc — nothing created" >&2
    return 0
  }
  # `boucle:triage` + `boucle::status::bot` is the split's label set
  # (triage.sh): the issue enters the loop at triage, and the bot label makes
  # the dispatch bookkeeping agree with the assignee below.
  iid=$(forge_issue_create "$(_charter_title "$doc")" "$body" "boucle:triage,boucle::status::bot" 2> /dev/null || echo "")
  if [ -z "$iid" ]; then
    echo "charter: WARN — could not create the $doc bootstrap issue" >&2
    return 0
  fi

  # BOUCLE_BOT_ID already follows the forge convention (numeric on GitLab,
  # login on GitHub — bin/forge/common.sh), which is why the e2e follow-up
  # assigns with it verbatim (e2e.sh). No per-forge branch here.
  assignee="${BOUCLE_BOT_ID:-}"
  if [ -n "$assignee" ]; then
    if ! forge_issue_assign "$iid" "$assignee"; then
      echo "charter: WARN — $doc bootstrap issue #$iid created but could not be assigned to the bot ($assignee)" >&2
    fi
  else
    echo "charter: WARN — $doc bootstrap issue #$iid created unassigned: BOUCLE_BOT_ID is not set; triage assigns it when it picks the issue up" >&2
  fi

  # Chain the dispatch explicitly. A bot-created issue carries boucle:triage,
  # but dispatch's anti-loop guard ignores an issue the bot created itself, so
  # the offer would sit unworked: the split (triage.sh) and the e2e follow-up
  # (e2e.sh) chain the same way. An empty role is a triage launch.
  if ! chain_to_role "$iid" ""; then
    echo "charter: WARN — $doc bootstrap issue #$iid created and labelled but the chained trigger failed — triage picks it up on the next sweep" >&2
  fi

  echo "charter: $doc bootstrap issue #$iid created, labelled boucle:triage, assigned and chained"
  return 0
}

# boucle_charter_bootstrap_run — the doctor-time charter bootstrap pass. Never
# exits non-zero: every failure is a WARN and the next pass retries.
boucle_charter_bootstrap_run() {
  local enabled doc
  enabled=$(_charter_lc "${BOUCLE_CHARTER_BOOTSTRAP:-false}")
  case "$enabled" in
    true | 1 | yes | on) ;;
    *)
      echo "charter: off (BOUCLE_CHARTER_BOOTSTRAP unset or not true)"
      return 0
      ;;
  esac

  # The forge artifact is the dedup authority and the issue has to be created
  # on the forge: without those primitives the pass cannot tell "never offered"
  # from "already offered", and it would either flood the board or silently do
  # nothing. Refuse to act rather than guess.
  if ! declare -F forge_issue_create > /dev/null 2>&1; then
    echo "charter: WARN — forge_issue_create is unavailable — skipping this pass" >&2
    return 0
  fi
  if ! declare -F forge_issue_list_all > /dev/null 2>&1 \
    || ! declare -F forge_issue_list_closed_recent > /dev/null 2>&1; then
    echo "charter: WARN — the forge issue listings are unavailable, so the dedup marker cannot be looked up — skipping this pass (a duplicate issue is worse than a late one)" >&2
    return 0
  fi
  if ! declare -F chain_to_role > /dev/null 2>&1; then
    echo "charter: WARN — chain_to_role is unavailable — a bootstrapped issue would hit dispatch's bot-created-issue guard unworked — skipping this pass" >&2
    return 0
  fi

  # One doc at a time, each in its OWN subshell: a failure while offering one
  # charter MUST NOT keep the other from being offered.
  for doc in CONTEXT.md DESIGN.md; do
    (_charter_bootstrap_one "$doc") || true
  done

  return 0
}
