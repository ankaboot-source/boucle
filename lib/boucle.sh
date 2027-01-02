#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2154,SC2250
# lib/boucle.sh — shared helpers for the boucle CI loop.
#
# This is the single source of truth for all shell helpers that were
# previously copy-pasted into each .gitlab-ci.yml job's script block.
# Sourced by the default.before_script (one line: source lib/boucle.sh).
#
# All forge API calls go through the forge_* abstraction layer
# (bin/forge/common.sh + bin/forge/${BOUCLE_FORGE}.sh). This file
# contains NO glab/gh/curl calls — only forge_* calls and pure shell
# logic. To support a new forge, implement bin/forge/<forge>.sh.
#
# Conventions:
#   - All forge_* functions are best-effort (set +e, 2>/dev/null, || true)
#     so transient API errors never kill the loop.
#   - Functions are idempotent: set_boucle_label skips no-op writes
#     (delegated to forge_issue_labels_set).
#   - Project identity uses BOUCLE_* env vars (not CI_* or GITHUB_*).

# ── Ensure the forge backend is loaded ───────────────────────────────────
# The CI before_script sources bin/forge/common.sh before this file,
# but guard in case it didn't (e.g. local dev, tests).
type forge_init &> /dev/null && {
  type forge_issue_get &> /dev/null || forge_init
} || true

# ── Freeride catalog + helpers (single source of truth: lib/freeride.sh) ──
# Sourced here so triage's no-key guard (has_llm_config) resolves the SAME
# catalog the agent runtime (bin/jc) uses. Fail-open: an install without the
# file keeps working, minus the freeride-aware helpers.
# shellcheck source=/dev/null
. "$(dirname "${BASH_SOURCE[0]}")/freeride.sh" 2> /dev/null || true

# ── First-issue profile detection + decision (#186) ─────────────────────
# Sourced here so the triage stage (and any stage that sources lib/boucle.sh)
# can call detect_project_profile / profile_decision / apply_profile_preset.
# Fail-open: an install without the file keeps working, minus the profile
# determination path.
# shellcheck source=/dev/null
. "$(dirname "${BASH_SOURCE[0]}")/profile.sh" 2> /dev/null || true

# ── Mechanical diff-size limit (#345) ────────────────────────────────────
# Sourced here so the worker stage (and bin/diff-size, which sources the
# file directly) share the same counting and exclusion helpers. Fail-open:
# an install without the file leaves BOUCLE_MAX_DIFF_LINES inert.
# shellcheck source=/dev/null
. "$(dirname "${BASH_SOURCE[0]}")/diff-size.sh" 2> /dev/null || true

# ── Escalation context ──────────────────────────────────────────────────

# job_link — markdown pointer to the CI job behind the current run.
#
# Every escalation comment boucle posts ("agent likely exhausted its step
# budget", "produced no code changes", "not mergeable") states that the loop
# stopped without saying WHY. The agent transcript is uploaded as a job
# artifact (#33); this is the link that makes it reachable.
#
# Prints nothing when the forge exposes no job URL, so callers can append it
# unconditionally without emitting a dangling "(job: )".
job_link() {
  local url="${BOUCLE_JOB_URL:-}"
  [ -n "$url" ] || return 0
  printf '\n\n[🔍 Job log & agent transcript](%s) — the `agent-output.log` artifact shows what the agent actually did.' "$url"
}

# ── Payload-derived values (#305) ───────────────────────────────────────
# A webhook payload, a forge list response and a human's branch/label naming
# are input the pipeline does not control. `set -u` is the correct policy;
# treating "the field is always there" as an invariant is the defect: a
# variant shape then dies with `VAR: unbound variable`, a hard job kill with
# no terminal, no skip reason and no metrics row.

# require_json_field <payload-file> <jq-path> [default]
#
# Read ONE value from a payload or forge response and never crash on its
# shape:
#   - field present and non-empty → echo it, return 0
#   - field absent/empty, default given → echo the default, log the
#     substitution on stderr, return 0
#   - field absent/empty, no default → echo nothing, return 1. The caller
#     records the reason with `boucle_skip` (or handles an explicit
#     fallback); a missing payload field is never an unbound expansion.
#   - payload missing/unreadable/malformed → same as absent: jq's exit code
#     is swallowed here, never a hard kill.
#
# <jq-path> is a jq filter path (`.merge_request.source_branch`); a fallback
# chain (`.a // .b`) is allowed because the caller's code pins it.
#
#   branch=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" \
#     '.merge_request.source_branch') \
#     || boucle_skip "note on MR has no source_branch"
require_json_field() {
  local file="${1-}" path="${2-}" default="${3-}" value="" has_default=0
  if [ "$#" -ge 3 ]; then
    has_default=1
  fi
  if [ -n "$file" ] && [ -f "$file" ] && [ -r "$file" ] && [ -n "$path" ]; then
    value=$(jq -r "$path" "$file" 2> /dev/null) || value=""
    # jq prints JSON null for an absent path; false and 0 are real values
    # the payload may carry (a boolean flag, a count) and MUST survive.
    if [ "$value" = "null" ]; then
      value=""
    fi
  fi
  if [ -n "$value" ]; then
    printf '%s\n' "$value"
    return 0
  fi
  if [ "$has_default" -eq 1 ]; then
    printf '[boucle] default: %s absent from %s; using %s\n' \
      "$path" "$file" "${default:-<empty>}" >&2
    printf '%s\n' "$default"
    return 0
  fi
  return 1
}

# boucle_skip <reason> — end a webhook-driven job as a COMPLETED skip.
#
# A payload-shape variation is not an engine crash: print the machine-
# readable marker operators and retro collection grep for, then exit 0.
# When the dispatch stage's anti-accumulation trap is loaded, route through
# dispatch_noop — which prints the marker itself (#372) — so the skip is
# recorded as a legitimate no-op; every other stage just prints and exits 0.
boucle_skip() {
  if declare -F dispatch_noop > /dev/null 2>&1; then
    dispatch_noop "${1:-unspecified}"
  fi
  printf '[boucle] skip: %s\n' "${1:-unspecified}"
  exit 0
}

# boucle_normalize_label <label> — canonical detail state of a boucle label.
#
# Strips surrounding whitespace, the `boucle:` namespace and an accidental
# doubled colon (`boucle::todo`). Gross-axis labels (`boucle::status::*`)
# normalize to `status::*` and never match a detail-state vocabulary. A
# non-boucle label is returned unchanged; callers decide whether to accept
# it (catchup requires the boucle namespace before matching a detail state).
boucle_normalize_label() {
  local label="${1-}"
  label="${label#"${label%%[![:space:]]*}"}"
  label="${label%"${label##*[![:space:]]}"}"
  case "$label" in
    boucle:*) label="${label#boucle:}" ;;
  esac
  label="${label#:}"
  # `boucle: todo` (a separator typo) is the same detail label as
  # `boucle:todo`; trim the inner whitespace as well as the outer.
  label="${label#"${label%%[![:space:]]*}"}"
  label="${label%"${label##*[![:space:]]}"}"
  printf '%s\n' "$label"
}

# boucle_branch_issue_iid <branch> — canonical issue IID of a loop branch.
#
# Accepts `boucle/<iid>-<slug>` (the loop's own form) and the ref-qualified
# `refs/heads/boucle/...` some forge APIs return. Echoes the numeric IID and
# returns 0; a branch outside the loop returns 1, so callers can skip with a
# reason instead of matching an unset variable.
boucle_branch_issue_iid() {
  local branch="${1-}" candidate
  case "$branch" in
    refs/heads/*) branch="${branch#refs/heads/}" ;;
  esac
  case "$branch" in
    boucle/*) candidate="${branch#boucle/}" ;;
    *) return 1 ;;
  esac
  candidate="${candidate%%[!0-9]*}"
  [ -n "$candidate" ] || return 1
  printf '%s\n' "$candidate"
}

# ── Scheduled maintenance issues (#39) ──────────────────────────────────

# Boucle has exactly one entry point: a human creates an issue. Its only
# scheduled job is inward-facing — the doctor heals state, it never produces
# work. So recurring product maintenance (dependency bumps, accessibility
# audits, dead-link sweeps) is work the loop is well suited for but can
# never start on its own.
#
# Opt-in (BOUCLE_SCHEDULES_ENABLED, default false): a repository that writes
# no template sees no behaviour change.

# boucle_cron_field_matches <field> <value>
# Supports "*", a number, a list "a,b,c", a range "a-b" and a step "*/n" —
# the subset a maintenance schedule actually needs.
boucle_cron_field_matches() {
  local field="$1" value="$2" part
  [ "$field" = "*" ] && return 0
  case "$field" in
    '*/'*)
      local step="${field#*/}"
      case "$step" in
        '' | *[!0-9]*) return 1 ;;
      esac
      [ "$step" -eq 0 ] && return 1
      [ $((value % step)) -eq 0 ] && return 0
      return 1
      ;;
  esac
  # Same globbing hazard as above when a field reaches the list branch.
  local restore_glob=0
  case "$-" in
    *f*) ;;
    *) restore_glob=1 ;;
  esac
  set -f
  local IFS=','
  for part in $field; do
    case "$part" in
      *-*)
        local lo="${part%%-*}" hi="${part##*-}"
        case "$lo$hi" in
          '' | *[!0-9]*) continue ;;
        esac
        if [ "$value" -ge "$lo" ] && [ "$value" -le "$hi" ]; then
          [ "$restore_glob" -eq 1 ] && set +f
          return 0
        fi
        ;;
      *)
        if [ "$part" = "$value" ]; then
          [ "$restore_glob" -eq 1 ] && set +f
          return 0
        fi
        ;;
    esac
  done
  [ "$restore_glob" -eq 1 ] && set +f
  return 1
}

# boucle_cron_due <cron> — does this 5-field expression match now?
#
# Granularity is HOURLY on purpose: the doctor sweeps every few minutes, so
# minute-level precision would fire a template several times inside its own
# minute. The minute field is parsed and ignored; the caller enforces the
# once-per-window rule with the last-fire check.
boucle_cron_due() {
  local cron="$1"
  # Globbing MUST be off while splitting: an unquoted "*" field expands to
  # the working directory's file list, and every expression silently stops
  # having five fields.
  local restore_glob=0
  case "$-" in
    *f*) ;;
    *) restore_glob=1 ;;
  esac
  set -f
  local -a fields
  # shellcheck disable=SC2206
  fields=($cron)
  [ "$restore_glob" -eq 1 ] && set +f
  [ "${#fields[@]}" -eq 5 ] || return 1
  local hour dom mon dow
  hour=$(date -u +%-H)
  dom=$(date -u +%-d)
  mon=$(date -u +%-m)
  dow=$(date -u +%w)
  boucle_cron_field_matches "${fields[1]}" "$hour" || return 1
  boucle_cron_field_matches "${fields[2]}" "$dom" || return 1
  boucle_cron_field_matches "${fields[3]}" "$mon" || return 1
  boucle_cron_field_matches "${fields[4]}" "$dow" || return 1
  return 0
}

# boucle_schedule_frontmatter <file> <key> — read one YAML frontmatter key.
boucle_schedule_frontmatter() {
  awk -v key="$2" '
    NR == 1 && $0 == "---" { inside = 1; next }
    inside && $0 == "---" { exit }
    inside {
      idx = index($0, ":")
      if (idx == 0) next
      k = substr($0, 1, idx - 1)
      v = substr($0, idx + 1)
      gsub(/^[ \t]+|[ \t]+$/, "", k)
      gsub(/^[ \t]+|[ \t]+$/, "", v)
      gsub(/^"|"$/, "", v)
      if (k == key) { print v; exit }
    }
  ' "$1" 2> /dev/null || true
}

# boucle_schedule_body <file> — everything after the frontmatter.
boucle_schedule_body() {
  awk '
    NR == 1 && $0 == "---" { inside = 1; next }
    inside && $0 == "---" { inside = 0; started = 1; next }
    started || (NR == 1 && $0 != "---") { print }
  ' "$1" 2> /dev/null || true
}

# boucle_schedules_run — create issues for every template whose cron is due.
#
# Deduplication is FORGE-persisted, not cache-persisted: the last firing is
# read from the most recent issue carrying the template's marker. A fresh
# runner therefore cannot re-fire a template it already fired.
boucle_schedules_run() {
  [ "${BOUCLE_SCHEDULES_ENABLED:-false}" = "true" ] || return 0
  # Two directories, checked in order, both supported (#475):
  #
  #   1. `.boucle-schedules/` — TRACKED in the consumer repository, so the
  #      templates reach an ephemeral runner through the checkout. This is
  #      where bin/setup installs, and the only path that works on a
  #      GitHub-hosted runner.
  #   2. `.boucle-state/schedules` — the original location, kept working.
  #      `.boucle-state/` is gitignored (bin/setup writes that rule), so a
  #      template there exists only on a runner whose filesystem persists.
  #
  # NEVER `.boucle/schedules`: `.boucle/` is the ENGINE submodule on a
  # consumer (`git submodule add … .boucle`), so a template written there is
  # clobbered by the next `git submodule update` and any commit touching it
  # is rejected by bin/check-boucle-sync.
  local dir="${BOUCLE_WORKSPACE:-.}/.boucle-schedules"
  [ -d "$dir" ] || dir="${BOUCLE_WORKSPACE:-.}/.boucle-state/schedules"
  [ -d "$dir" ] || return 0

  # A cron must never starve human-created work.
  local max_parallel="${BOUCLE_MAX_PARALLEL_ISSUES:-0}"
  case "$max_parallel" in
    '' | *[!0-9]*) max_parallel=0 ;;
  esac
  if [ "$max_parallel" -gt 0 ]; then
    local in_flight
    in_flight=$(forge_issue_count_by_label "boucle:working" opened 2> /dev/null || echo 0)
    case "$in_flight" in
      '' | *[!0-9]*) in_flight=0 ;;
    esac
    if [ "$in_flight" -ge "$max_parallel" ]; then
      echo "  → schedules skipped: $in_flight issue(s) in flight, cap is $max_parallel"
      return 0
    fi
  fi

  local existing
  existing=$(forge_issue_list_by_label "boucle:scheduled" all 2> /dev/null || echo "[]")

  local file name cron title labels enabled body marker
  for file in "$dir"/*.md; do
    [ -f "$file" ] || continue
    name=$(basename "$file" .md)
    marker="<!-- boucle:schedule id=$name -->"

    enabled=$(boucle_schedule_frontmatter "$file" enabled)
    if [ "$enabled" = "false" ]; then
      continue
    fi
    cron=$(boucle_schedule_frontmatter "$file" cron)
    title=$(boucle_schedule_frontmatter "$file" title)
    labels=$(boucle_schedule_frontmatter "$file" labels)
    if [ -z "$cron" ] || [ -z "$title" ]; then
      # A malformed template is skipped, never fatal: one bad file must not
      # stop the others or fail the job (CONTEXT.md §7 fail-open).
      echo "  → schedule '$name' skipped: missing cron or title"
      continue
    fi

    boucle_cron_due "$cron" || continue

    # Never a second issue while a previous one is still open.
    local open_count
    open_count=$(echo "$existing" | jq -r --arg m "$marker" \
      '[.[] | select((.state // "opened") != "closed") | select((.description // .body // "") | contains($m))] | length' \
      2> /dev/null || echo 0)
    if [ "${open_count:-0}" -gt 0 ]; then
      echo "  → schedule '$name' due but a previous issue is still open — skipping"
      continue
    fi

    # A missed window fires once, not once per sweep.
    local last_created age
    last_created=$(echo "$existing" | jq -r --arg m "$marker" \
      '[.[] | select((.description // .body // "") | contains($m)) | .created_at] | sort | last // ""' \
      2> /dev/null || echo "")
    if [ -n "$last_created" ]; then
      age=$(($(date -u +%s) - $(date -u -d "$last_created" +%s 2> /dev/null || echo 0)))
      if [ "$age" -lt 3600 ]; then
        echo "  → schedule '$name' already fired ${age}s ago — skipping"
        continue
      fi
    fi

    body="$marker
$(boucle_schedule_body "$file")"
    local all_labels="boucle:triage,boucle:scheduled"
    [ -n "$labels" ] && all_labels="${all_labels},${labels}"
    local new_iid
    new_iid=$(forge_issue_create "$title" "$body" "$all_labels" 2> /dev/null || echo "")
    if [ -n "$new_iid" ]; then
      echo "  → schedule '$name' fired: created #$new_iid"
    else
      echo "  → WARN: schedule '$name' due but issue creation failed"
    fi
  done
}

# ── Bot-PR auto-merge (#138) ────────────────────────────────────────────

# boucle_semver_version <string> — normalize "5", "v4.1.0", "4.1" to the
# three integer components, printed "M m p". Empty stdout means unparseable;
# callers MUST treat that as a gate failure (fail-closed).
boucle_semver_version() {
  local v="${1:-}"
  v="${v#v}"
  case "$v" in
    '' | *[!0-9.]*) return 1 ;;
  esac
  local -a parts
  IFS='.' read -ra parts <<< "$v"
  case "${#parts[@]}" in
    0 | 4) return 1 ;;
  esac
  local p
  for p in "${parts[@]}"; do
    case "$p" in
      '' | *[!0-9]*) return 1 ;;
    esac
  done
  printf '%s %s %s\n' "${parts[0]:-0}" "${parts[1]:-0}" "${parts[2]:-0}"
}

# boucle_semver_gate <from> <to> — print patch|minor|major; exit 1 if either
# side is unparseable or the move goes BACKWARD (a downgrade is not a routine
# bump and never automerges).
boucle_semver_gate() {
  local -a f t
  read -ra f <<< "$(boucle_semver_version "$1" || echo "")" || return 1
  read -ra t <<< "$(boucle_semver_version "$2" || echo "")" || return 1
  [ "${#f[@]}" -eq 3 ] && [ "${#t[@]}" -eq 3 ] || return 1
  if [ "${t[0]}" -gt "${f[0]}" ]; then
    echo "major"
    return 0
  fi
  [ "${t[0]}" -eq "${f[0]}" ] || return 1
  if [ "${t[1]}" -gt "${f[1]}" ]; then
    echo "minor"
    return 0
  fi
  [ "${t[1]}" -eq "${f[1]}" ] || return 1
  echo "patch"
}

# boucle_pr_is_security <title> <labels> <branch>
# Security bumps are always auto-mergeable, even as majors (policy #138).
# Signals are ANCHORED — a package merely NAMED "*-security-*" MUST NOT
# auto-merge a major (name collisions like spring-security-core 5→6 are not
# security updates): the dependabot title suffix "(security advisories)" or
# a CVE/GHSA id, the exact security/vulnerability labels, and the
# forge-emitted security branch shapes (dependabot/security/*,
# renovate/vulnerability-*, GHSA-*).
boucle_pr_is_security() {
  printf '%s' "$1" | grep -qiE 'security advisories|CVE-|GHSA-' && return 0
  printf '%s' "$2" | tr ',' '\n' | grep -qiE '^(security|vulnerability)$' && return 0
  case "$3" in
    dependabot/security* | renovate/vulnerability* | GHSA-*) return 0 ;;
  esac
  return 1
}

# boucle_title_semver_gate <title> — the dependabot gate. Titles carry both
# endpoints: "Bump actions/checkout from 4.1.0 to 4.1.2". Grouped dependabot
# PRs ("Bump the npm group with 2 updates") carry NO versions → exit 1
# (fail-closed: they go to a human; documented in LOOP.md).
boucle_title_semver_gate() {
  local title="$1" from="" to="" val
  local -a toks
  read -ra toks <<< "$title"
  local n="${#toks[@]}" i
  for ((i = 0; i < n; i++)); do
    case "${toks[$i]}" in
      [Ff]rom | [Tt]o)
        [ $((i + 1)) -lt "$n" ] || continue
        val="${toks[$((i + 1))]}"
        val="${val%,}"
        val="${val%;}"
        case "${toks[$i],,}" in
          from) from="$val" ;;
          to) to="$val" ;;
        esac
        ;;
    esac
  done
  [ -n "$from" ] && [ -n "$to" ] || return 1
  boucle_semver_gate "$from" "$to"
}

# boucle_bump_gate <title> <labels> <branch> <body> — the single bump-kind
# gate. Prints security|minor|patch, or "major" ONLY for the github-actions
# ecosystem (CLI tooling, low-risk — issue #160); exits 1 for code-lib majors
# and anything unknown (→ a human).
#
# Fail-closed throughout:
#   1. security → always mergeable (title/label/branch signals).
#   2. dependabot title endpoints ("from A to B") → semver gate. A MAJOR is
#      allowed only on a `dependabot/github_actions*` branch — an action is
#      encapsulated CLI tooling whose majors rarely break callers; a code-lib
#      major can break at runtime in ways green CI does not prove.
#   3. renovate branch group fast-paths (digest = patch; all-patch /
#      all-minor-patch / lock-file-maintenance / pin-dependencies = within
#      their declared range) → accept. Per-dependency <M>.x branches are
#      AMBIGUOUS (a major bump reuses the same name shape), so they decide
#      on the renovate body table instead: any "| major |" row rejects,
#      a "| minor |"/"| patch |" row accepts.
#   4. anything else → reject.
boucle_bump_gate() {
  local title="$1" labels="$2" branch="$3" body="$4"
  if boucle_pr_is_security "$title" "$labels" "$branch"; then
    echo "security"
    return 0
  fi
  local gate
  if gate=$(boucle_title_semver_gate "$title"); then
    case "$gate" in
      patch | minor)
        echo "$gate"
        return 0
        ;;
      major)
        # GitHub-actions bump: an action is encapsulated CLI tooling, and the
        # maintainer approved auto-merge for that ecosystem (#160). Any other
        # major stays human-gated.
        case "$branch" in
          dependabot/github_actions*)
            echo "major"
            return 0
            ;;
        esac
        return 1
        ;;
      *) return 1 ;;
    esac
  fi
  case "$branch" in
    *-digest | *all-patch*)
      echo "patch"
      return 0
      ;;
    *all-minor-patch* | *lock-file-maintenance* | *pin-dependencies*)
      echo "minor"
      return 0
      ;;
  esac
  if printf '%s' "$branch" | grep -q '^renovate/' \
    && printf '%s' "$body" | grep -qF 'This PR contains the following updates:'; then
    if printf '%s' "$body" | grep -qF '| major |'; then
      return 1
    fi
    if printf '%s' "$body" | grep -qF '| minor |' || printf '%s' "$body" | grep -qF '| patch |'; then
      echo "minor"
      return 0
    fi
  fi
  return 1
}

# boucle_bot_pr_eligible <title> <author> <labels> <draft> <branch> <body>
# Prints the gate (sync|security|minor|patch) when eligible; exit 1 otherwise.
#
# NEVER in scope: boucle worker MRs (source branches boucle/*) — LESSONS #85
# (a bot verdict is not a human approval; loop MRs stay human-gated). The
# chore(boucle): sync title bypasses the bot list BY DESIGN: bin/update MRs
# are mechanical engine syncs whose commits are engine-generated, and their
# title prefix is itself a contract `bin/check-boucle-sync` enforces.
boucle_bot_pr_eligible() {
  local title="$1" author="$2" labels="$3" draft="$4" branch="$5" body="$6"
  [ "$draft" = "false" ] || return 1
  case "$branch" in
    boucle/*) return 1 ;;
  esac
  case "$title" in
    chore\(boucle\)\:*)
      echo "sync"
      return 0
      ;;
  esac
  local bots="${BOUCLE_AUTOMERGE_BOTS:-dependabot[bot],renovate[bot],github-actions[bot]}"
  printf '%s' "$bots" | tr ',' '\n' | grep -qixF "$author" || return 1
  boucle_bump_gate "$title" "$labels" "$branch" "$body"
}

# boucle_checks_green <suites_json> — exit 0 iff NON-EMPTY and every check
# is settled (status completed) with conclusion success — or skipped, which
# GitHub reports for event-gated jobs on PR heads and treats as neutral in
# its own merge semantics. Fail-closed on empty: a repo with NO CI on bot
# PRs never automerges — merging unverified dependency code silently is the
# failure mode this gate exists to prevent.
boucle_checks_green() {
  local suites="$1"
  [ -n "$suites" ] || return 1
  command -v jq > /dev/null 2>&1 || return 1
  [ "$(printf '%s' "$suites" | jq -r 'type' 2> /dev/null)" = "array" ] || return 1
  [ "$(printf '%s' "$suites" | jq -r 'length' 2> /dev/null)" -gt 0 ] || return 1
  printf '%s' "$suites" | jq -e 'all(.[]; .status == "completed" and (.conclusion == "success" or .conclusion == "skipped"))' > /dev/null 2>&1
}

# boucle_bot_pr_sweep — list open bot PRs, gate them against the automerge
# policy, probe mergeability, and chain ONE automerge role for every ELIGIBLE
# AND MERGEABLE PR (a single job serializes the whole batch under the
# boucle-merge lock — one runner, not one runner per PR). Probing here kills
# the doomed-job churn: without it a red/conflict/blocked PR would chain an
# automerge job every 10 minutes forever, each one a no-op.
#
# MUST run on every doctor pass (see the doctor hook): a bot PR moves no
# issue label, so the board fingerprint cannot wake it. Cost when disabled
# (the default): one variable check, zero API calls.
boucle_bot_pr_sweep() {
  [ "${BOUCLE_AUTOMERGE_ENABLED:-false}" = "true" ] || return 0
  command -v forge_mr_list > /dev/null 2>&1 || {
    echo "automerge: forge_mr_list unavailable — skipping sweep"
    return 0
  }
  local list csv="" iid title author labels draft branch body gate status
  list=$(forge_mr_list 2> /dev/null || echo "[]")
  printf '%s' "$list" | jq -e 'type == "array"' > /dev/null 2>&1 || {
    echo "automerge: forge_mr_list returned a non-array — skipping sweep"
    return 0
  }
  while IFS=$'\t' read -r iid title author labels draft branch body; do
    [ -n "$iid" ] || continue
    if gate=$(boucle_bot_pr_eligible "$title" "$author" "$labels" "$draft" "$branch" "$body"); then
      # Probe mergeability BEFORE chaining (the stage re-checks — the sweep
      # may be minutes old). Anything but "mergeable" stays for the next pass.
      status=$(forge_mr_merge_status "$iid" 2> /dev/null || echo "unknown")
      if [ "$status" = "mergeable" ]; then
        csv="${csv:+$csv,}$iid"
        echo "  → automerge: PR #$iid eligible ($gate)"
      else
        echo "  → automerge: PR #$iid eligible ($gate) but not mergeable (status: $status) — left for the next sweep"
      fi
    else
      echo "  → automerge: PR #$iid not eligible — left for a human"
    fi
  done < <(printf '%s' "$list" \
    | jq -r '.[] | [(.iid | tostring), .title, .author, .labels, (.draft | tostring), .source_branch, .body] | @tsv' 2> /dev/null || true)
  [ -n "$csv" ] || return 0
  echo "  → automerge: chaining the automerge role for PR(s) $csv"
  # BOUCLE_ISSUE=0: a bot PR has NO issue — the role must never touch loop
  # labels (it doesn't) and the PR iids travel in BOUCLE_AUTOMERGE_MR.
  chain_to_role "0" "automerge" "BOUCLE_AUTOMERGE_MR=$csv" || true
  return 0
}

# ── Status board (#36) ──────────────────────────────────────────────────

# boucle_board_render — the four sections of the board, as markdown.
#
# Boucle's state is fully legible: it lives in labels. But only if you know
# which labels to filter on and you go looking. With five issues in flight
# plus blocked and dependent ones, nothing answers "what is waiting on me?".
#
# The board is a forge ISSUE that boucle edits in place — the forge is the
# UI, which is the whole thesis (CONTEXT.md §7: no new frontend, no server).
# ── Trigger token health (silent-dead-token incident follow-up) ─────────
#
# boucle_trigger_health — stdout: ok | missing | skipped | unknown; never
# exits non-zero. A deleted/dead trigger token kills the webhook AND every
# chained re-trigger, both fail-open and silent — the loop then looks
# frozen with zero evidence. The doctor sweep + status board surface the
# status; this wrapper centralizes the fail-open default so callers never
# render an alarm they cannot trust.

boucle_trigger_health() {
  local status
  # Do NOT silence forge stderr here: the redacted probe diagnostic (#254)
  # travels on it, and the doctor shows it to the human. Callers that render
  # a persistent surface (the board) can still suppress it at their call site.
  status=$(forge_trigger_token_status || true)
  echo "${status:-unknown}"
}

# boucle_board_intake_line <summary> [now_epoch]
#
# The board's intake line (#372), or nothing. <summary> is the value of the
# forge variable BOUCLE_INTAKE_SUMMARY, written by the doctor:
# "<epoch>|webhook=<n> role=<m> total=<k> complete=<0|1>". Nothing is printed
# for an absent or malformed summary, or one older than 48 h: a stale count
# is worse on a board than no count.
boucle_board_intake_line() {
  local summary="${1:-}" now="${2:-$(date +%s)}" stamp webhook role complete at bound=""
  [ -n "$summary" ] || return 0
  stamp=$(printf '%s' "$summary" | cut -d'|' -f1 | tr -dc '0-9')
  webhook=$(printf '%s' "$summary" | sed -n 's/.*webhook=\([0-9]*\).*/\1/p')
  role=$(printf '%s' "$summary" | sed -n 's/.*role=\([0-9]*\).*/\1/p')
  complete=$(printf '%s' "$summary" | sed -n 's/.*complete=\([01]\).*/\1/p')
  case "${summary##*|}" in *complete=0) bound="at least " ;; esac
  case "$stamp$webhook$role" in '' | *[!0-9]*) return 0 ;; esac
  [ "$stamp" -le "$now" ] && [ $((now - stamp)) -le $((48 * 3600)) ] || return 0
  at=$(date -u -d "@$stamp" +%Y-%m-%dT%H:%MZ 2> /dev/null \
    || date -u -r "$stamp" +%Y-%m-%dT%H:%MZ 2> /dev/null || echo "@$stamp")
  printf '📡 Intake (24 h, as of %s): %s%s webhook events → %s role pipelines\n' \
    "$at" "$bound" "$webhook" "$role"
}

# boucle_thousands <integer> — 1234567 → 1,234,567, nothing for a non-integer.
# Pure bash: the board and the done note render on a human's machine and in a
# CI job alike, and a digit grouping is not worth a coreutils dependency.
boucle_thousands() {
  local n="${1:-}" out=""
  case "$n" in '' | *[!0-9]*) return 0 ;; esac
  while [ "${#n}" -gt 3 ]; do
    out=",${n: -3}${out}"
    n="${n%???}"
  done
  printf '%s%s' "$n" "$out"
}

# boucle_board_cost_line <summary>
#
# The board's monthly cost line (#452), or nothing. <summary> is the value of
# the forge variable BOUCLE_COST_SUMMARY, written by the doctor's
# doctor_cost_summary:
#
#   "<YYYY-MM>|<issues>|<tokens>|<cost>|<unpriced>"
#
# where an empty <tokens> or <cost> means "not measured" and <unpriced> counts
# the counted rows that carried no price.
#
# The renderer only PRINTS: it never sums and never fetches. The board body is
# written by byte comparison (boucle_board_upsert) and the doctor's adaptive
# cadence wakes on a body change, so a figure recomputed here would edit the
# board — and re-wake the doctor — on every label transition.
#
# Nothing is printed for an absent or malformed summary, or for a month with
# no issue counted: an absent figure is not a zero, and a month nobody
# measured MUST NOT render as `$0.00`.
boucle_board_cost_line() {
  local summary="${1:-}" month issues tokens cost unpriced s=""
  local token_txt="" cost_txt="" flag=""
  [ -n "$summary" ] || return 0
  month=$(printf '%s' "$summary" | cut -d'|' -f1)
  issues=$(printf '%s' "$summary" | cut -d'|' -f2)
  tokens=$(printf '%s' "$summary" | cut -d'|' -f3)
  cost=$(printf '%s' "$summary" | cut -d'|' -f4)
  unpriced=$(printf '%s' "$summary" | cut -d'|' -f5)
  case "$month" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]) ;;
    *) return 0 ;;
  esac
  case "$issues" in '' | *[!0-9]*) return 0 ;; esac
  [ "$issues" -gt 0 ] || return 0
  case "$unpriced" in '' | *[!0-9]*) unpriced=0 ;; esac
  case "$tokens" in '' | *[!0-9]*) tokens="" ;; esac
  case "$cost" in '' | *[!0-9.]* | *.*.*) cost="" ;; esac
  if [ "$issues" -ne 1 ]; then
    s="s"
  fi
  if [ -n "$tokens" ]; then
    token_txt="$(boucle_thousands "$tokens") tokens"
  else
    token_txt="tokens not measured"
  fi
  if [ -n "$cost" ]; then
    cost_txt="\$$cost"
    if [ "$unpriced" -gt 0 ]; then
      flag=" (lower bound: $unpriced of $issues issue$s unpriced)"
    fi
  else
    cost_txt="cost not measured"
    if [ "$unpriced" -gt 0 ]; then
      flag=" ($unpriced of $issues issue$s unpriced)"
    fi
  fi
  printf '💰 Cost (%s, %s issue%s): %s — %s%s\n' \
    "$month" "$issues" "$s" "$token_txt" "$cost_txt" "$flag"
}

# boucle_board_ops_plan_line <summary>
#
# The board's "next release" line (#193), or nothing. <summary> is the value
# of the forge variable BOUCLE_OPS_PLAN_SUMMARY, written by the agent-free
# ops-plan job (ops_plan_publish_board):
#
#   "<short-sha>|<changed_hosts>|<total_hosts>|<status>|<issues>"
#
# where <status> is `complete` or `incomplete`.
#
# Same contract as boucle_board_cost_line: the renderer only PRINTS. It never
# reads a plan, never contacts a host, and never recomputes a count — a figure
# computed here would edit the board on every label transition and re-wake the
# doctor. Nothing is printed for an absent or malformed summary: an unplanned
# fleet is not a fleet with zero changes.
boucle_board_ops_plan_line() {
  local summary="${1:-}" sha changed total status issues s="" warn=""
  [ -n "$summary" ] || return 0
  sha=$(printf '%s' "$summary" | cut -d'|' -f1)
  changed=$(printf '%s' "$summary" | cut -d'|' -f2)
  total=$(printf '%s' "$summary" | cut -d'|' -f3)
  status=$(printf '%s' "$summary" | cut -d'|' -f4)
  issues=$(printf '%s' "$summary" | cut -d'|' -f5)
  case "$sha" in '' | *[!0-9a-f]*) return 0 ;; esac
  case "$changed" in '' | *[!0-9]*) return 0 ;; esac
  case "$total" in '' | *[!0-9]*) return 0 ;; esac
  [ "$total" -gt 0 ] || return 0
  case "$issues" in '' | *[!0-9]*) issues=0 ;; esac
  case "$status" in
    complete) ;;
    incomplete) warn=" ⚠️ incomplete plan — the release is refused until every unplanned host is accepted in the release description" ;;
    *) return 0 ;;
  esac
  [ "$issues" -ne 1 ] && s="s"
  printf '🚀 Next release (plan at `%s`, %s issue%s): would change %s of %s host(s)%s\n' \
    "$sha" "$issues" "$s" "$changed" "$total" "$warn"
}

boucle_board_render() {
  local body=""
  body="<!-- boucle:board v=1 -->
_Maintained by boucle. Edited in place — do not reply here; act on the linked issues._
"
  # Trigger health: the one failure mode that makes the WHOLE loop silent
  # (webhook 404s, dispatch never runs, issues pile up in boucle:triage).
  # The board is the human's entry point — a confirmed dead trigger must be
  # visible here, not only in CI job logs. "missing" is only emitted after
  # the probe's positive controls hold (#254), so the destructive remediation
  # is safe to print. ok renders a line; skipped (GitHub) and unknown
  # (fail-open, including an inconclusive probe) render nothing so a flaky
  # API call can never fake an alarm — the doctor log carries the diagnostic.
  local trigger_health
  trigger_health=$(boucle_trigger_health 2> /dev/null || echo "unknown")
  case "$trigger_health" in
    ok)
      body+="⚙️ Trigger health — OK
"
      ;;
    missing)
      body+="⚠️ **Trigger health — DEAD (confirmed)**: \`BOUCLE_TRIGGER_TOKEN\` matches no project trigger, and the probe confirmed it queried the right project and can read full-length tokens. Webhook deliveries fail silently and issues never dispatch. Re-create the trigger token (\`bin/setup\` §6) and re-point the webhook URL (§7).
"
      ;;
  esac
  # Intake summary (#372): at most one line, refreshed by the doctor at
  # most once per BOUCLE_INTAKE_REFRESH seconds. The board only reads the
  # stored value — see doctor_intake_summary for why a render never counts.
  local intake_line
  intake_line=$(boucle_board_intake_line "$(forge_ci_var_get BOUCLE_INTAKE_SUMMARY 2> /dev/null || true)" "$(date +%s)")
  if [ -n "$intake_line" ]; then
    body+="${intake_line}
"
  fi
  # Monthly cost (#452): the doctor sums the metrics branch into
  # BOUCLE_COST_SUMMARY, and this only prints the stored value — see
  # boucle_board_cost_line for why a figure is never recomputed on a render.
  local cost_line
  cost_line=$(boucle_board_cost_line "$(forge_ci_var_get BOUCLE_COST_SUMMARY 2> /dev/null || true)")
  if [ -n "$cost_line" ]; then
    body+="${cost_line}
"
  fi
  # Next-release plan (#193, ops profile only): the agent-free ops-plan job
  # stores BOUCLE_OPS_PLAN_SUMMARY, and this only prints the stored value —
  # see boucle_board_ops_plan_line for why nothing is recomputed on a render.
  local ops_plan_line
  ops_plan_line=$(boucle_board_ops_plan_line "$(forge_ci_var_get BOUCLE_OPS_PLAN_SUMMARY 2> /dev/null || true)")
  if [ -n "$ops_plan_line" ]; then
    body+="${ops_plan_line}
"
  fi
  local -a groups=(
    "⏳ Waiting on you|boucle:spec-review boucle:approval"
    "🔄 In flight|boucle:triage boucle:todo boucle:working boucle:review boucle:merging"
    "🚧 Blocked|boucle:blocked boucle:human boucle:needs-info"
    "🔗 Waiting on a dependency|boucle:depends-on"
  )
  # Single atomic snapshot of all open issues, partitioned client-side.
  #
  # The previous implementation issued one forge API call PER label (9 calls
  # across 4 sections). A transition that fired between two calls (e.g.
  # boucle:approval → boucle:merging, which itself triggers a board refresh
  # via set_boucle_label) made the same issue appear in TWO sections at
  # once — a contradictory board (a consumer). One snapshot cannot
  # split a single issue across sections.
  #
  # Deduplication: each issue appears in the FIRST section whose label set
  # it carries, even if it somehow holds two state labels (a write-path
  # bug we do not rely on, but defend against). The section order above is
  # intentional: human-waiting > in-flight > blocked > dependency.
  local snapshot
  snapshot=$(forge_issue_list_all opened 2> /dev/null || echo "[]")
  local group title labels section_rows row iid
  local seen_iids=""
  for group in "${groups[@]}"; do
    title="${group%%|*}"
    labels="${group#*|}"
    # Partition the snapshot in ONE jq pass: emit `IID<TAB>row` for each
    # issue carrying any label in this section's set, minus issues already
    # shown in an earlier section. Bash tracks `seen_iids` (a CSV of ints)
    # across sections and passes it as --arg; jq splits and parses it.
    # An empty seen_iids → empty array → no issue is excluded.
    section_rows=""
    while IFS=$'\t' read -r iid row; do
      [ -z "$iid" ] && continue
      section_rows="${section_rows}${row}
"
      if [ -n "$seen_iids" ]; then
        seen_iids="${seen_iids},${iid}"
      else
        seen_iids="$iid"
      fi
    done < <(printf '%s' "$snapshot" \
      | jq -r --arg seen "$seen_iids" --arg labels "$labels" \
        '
          ($labels | split(" ")) as $sect
          | ($sect | map(sub("^boucle:"; ""))) as $sect_short
          | ($seen | split(",") | map(select(length > 0) | tonumber)) as $seen_ids
          | .[]
          | (.iid // .number) as $id
          | select($id)
          # Label shape differs by forge/endpoint: GitHub returns objects
          # ({"name":...}), the GitLab issues list returns plain strings.
          # Normalize both — a bare map(.name) on strings makes jq abort,
          # and the 2>/dev/null below then renders an EMPTY board (all four
          # sections "Nothing.") with no error anywhere.
          | (.labels // [] | map(if type == "object" then .name else . end)) as $ilabels
          | select(($seen_ids | index($id)) | not)
          | select($ilabels | any(. as $l | $sect | index($l)))
          | [ $id,
              "| #\($id) | \((.title // "")[0:70]) | \(($ilabels | map(select(startswith("boucle:")) | sub("^boucle:"; "")) | map(select(. as $l | $sect_short | index($l))) | first // "?")) | \((.updated_at // "")[0:10]) |"
            ] | @tsv
        ' 2> /dev/null || true)
    body="${body}
## ${title}
"
    if [ -z "$(printf '%s' "$section_rows" | tr -d '[:space:]')" ]; then
      body="${body}
_Nothing._
"
    else
      body="${body}
| Issue | Title | State | Last moved |
|---|---|---|---|
${section_rows}"
    fi
  done
  # Recurring-theme summary (context tag, not a state). Omitted when zero.
  # Read from the same snapshot — no second forge call.
  local recurring_count
  recurring_count=$(printf '%s' "$snapshot" \
    | jq -r '[.[] | select((.labels // []) | map(if type == "object" then .name else . end) | any(. == "boucle:recurring"))] | length' 2> /dev/null || echo 0)
  if [ "${recurring_count:-0}" -gt 0 ] 2> /dev/null; then
    body="${body}

---
🔁 **${recurring_count} recurring issue(s) in flight** — part of a known bug class (see the \`boucle:recurring\` label on the issue)."
  fi
  printf '%s' "$body"
}

# boucle_board_upsert — create the board issue once, then edit it in place.
#
# NEVER posts a comment. CONTEXT.md §8 already warns that no-op label writes
# pollute the event history; a board that comments would be worse. And the
# write is skipped entirely when the rendered body is unchanged.
boucle_board_upsert() {
  [ "${BOUCLE_BOARD_ENABLED:-true}" = "true" ] || return 0
  command -v forge_issue_list_by_label > /dev/null 2>&1 || return 0

  local board_iid
  board_iid=$(forge_issue_list_by_label "boucle:board" opened 2> /dev/null \
    | jq -r 'sort_by(.iid // .number) | .[0] | .iid // .number // empty' 2> /dev/null || echo "")

  local body
  body=$(boucle_board_render) || return 0
  [ -n "$body" ] || return 0

  if [ -z "$board_iid" ]; then
    # Idempotent by find-then-create: deleting the board by hand simply
    # makes the next sweep recreate it.
    board_iid=$(forge_issue_create "➰ boucle — status board" "$body" "boucle:board" 2> /dev/null || echo "")
    if [ -n "$board_iid" ]; then
      echo "  → status board created as #$board_iid"
    else
      echo "  → WARN: could not create the status board"
    fi
    return 0
  fi

  local current
  current=$(forge_issue_get "$board_iid" 2> /dev/null | jq -r '.description // .body // ""' 2> /dev/null || echo "")
  if [ "$current" = "$body" ]; then
    echo "  → status board #$board_iid unchanged — no write"
    return 0
  fi
  forge_issue_update "$board_iid" "description" "$body" 2> /dev/null || true
  echo "  → status board #$board_iid refreshed"
}

# ── Per-issue state on the forge ────────────────────────────────────────
#
# Boucle's per-issue memory (iterations.md, the worker-written sections of
# state.md, last-outcome) lived only in $BOUCLE_STATE_CACHE on the runner.
# That cache survives on a shell-executor runner and NEVER survives on an
# ephemeral one (GitHub-hosted), so on those the worker re-discovers the
# codebase every iteration and repeats approaches it already rejected.
#
# The fix, from nexu-io/looper: keep the runner stateless and put the state
# on the forge, in a marker note on the issue — the same idiom boucle
# already uses for verdicts and the status board.
#
# ONE authority: the note. The cache is still written (it is the fast path)
# but it is only READ when the note is absent, so the two can never diverge
# in a way that matters.
#
# Deliberately NOT stored here:
#   - Goal and acceptance criteria: worker.sh already re-derives them from
#     the triage comment, which is on the same issue. Duplicating them would
#     put the issue's content back on the issue.
#   - cost.json / skills-used.json: metrics, not decision state. The next
#     iteration does not read them; they belong in the job artifacts.

BOUCLE_STATE_MARKER="<!-- boucle:state v=1 -->"

# Assemble the state payload from the local files. Prints nothing when there
# is nothing worth persisting.
boucle_state_payload() {
  local iid="$1"
  local ws="${BOUCLE_WORKSPACE:-.}"
  local iterations="$ws/.boucle/$iid/iterations.md"
  local outcome="$ws/.boucle/$iid/last-outcome"
  local state_md="$ws/.boucle-state/$iid/state.md"
  local max="${BOUCLE_STATE_NOTE_CHARS:-12000}"
  case "$max" in
    '' | *[!0-9]*) max=12000 ;;
  esac

  local body=""
  if [ -s "$state_md" ]; then
    # Only the sections the WORKER writes. Goal and acceptance criteria are
    # re-derivable from the triage comment.
    local worker_sections
    worker_sections=$(awk '
      /^## (Approach|Tried and rejected|Awaiting human)/ { keep = 1; print; next }
      /^## / { keep = 0 }
      keep { print }
    ' "$state_md" 2> /dev/null || true)
    [ -n "$(printf '%s' "$worker_sections" | tr -d '[:space:]')" ] && body="$worker_sections"
  fi
  if [ -s "$iterations" ]; then
    body="${body}

### Iterations
$(cat "$iterations" 2> /dev/null || true)"
  fi
  if [ -s "$outcome" ]; then
    body="${body}

### Last outcome
$(cat "$outcome" 2> /dev/null || true)"
  fi

  [ -n "$(printf '%s' "$body" | tr -d '[:space:]')" ] || return 0

  # Keep the TAIL when over the cap: the most recent iterations are the ones
  # the next run needs. Note bodies are capped by the forge, and a rejected
  # write would lose the state entirely.
  if [ "${#body}" -gt "$max" ]; then
    body="[... older state elided by boucle (BOUCLE_STATE_NOTE_CHARS=$max) ...]
$(printf '%s' "$body" | tail -c "$max")"
  fi

  # Collapsed: this is machinery, not conversation. One line on the issue
  # page unless the human opens it.
  printf '%s\n<details><summary>➰ boucle — loop state (machine-written, safe to ignore)</summary>\n\n%s\n\n</details>' \
    "$BOUCLE_STATE_MARKER" "$body"
}

# Find the state note's id, if one exists.
boucle_state_note_id() {
  local iid="$1"
  forge_issue_notes "$iid" 2> /dev/null \
    | jq -r --arg m "$BOUCLE_STATE_MARKER" \
      '[.[] | select((.body // "") | contains($m))] | sort_by(.created_at) | last | .id // empty' \
      2> /dev/null || echo ""
}

# Upsert the state note. Best-effort: losing the note costs a slower next
# iteration, never the run.
boucle_state_save() {
  local iid="$1"
  [ "${BOUCLE_STATE_NOTE_ENABLED:-true}" = "true" ] || return 0
  command -v forge_issue_notes > /dev/null 2>&1 || return 0

  local payload
  payload=$(boucle_state_payload "$iid") || return 0
  [ -n "$payload" ] || return 0

  local note_id
  note_id=$(boucle_state_note_id "$iid")
  if [ -n "$note_id" ]; then
    local current
    current=$(forge_issue_note_get "$iid" "$note_id" 2> /dev/null | jq -r '.body // ""' 2> /dev/null || echo "")
    if [ "$current" = "$payload" ]; then
      return 0
    fi
    forge_issue_note_update "$iid" "$note_id" "$payload" 2> /dev/null || true
  else
    forge_issue_note "$iid" "$payload" 2> /dev/null || true
  fi
  return 0
}

# Restore the local files from the note. Called only when the cache is cold —
# the note is the authority, so a cache hit means the note said the same thing.
boucle_state_restore() {
  local iid="$1"
  [ "${BOUCLE_STATE_NOTE_ENABLED:-true}" = "true" ] || return 0
  command -v forge_issue_notes > /dev/null 2>&1 || return 0

  local note_id body
  note_id=$(boucle_state_note_id "$iid")
  [ -n "$note_id" ] || return 0
  body=$(forge_issue_note_get "$iid" "$note_id" 2> /dev/null | jq -r '.body // ""' 2> /dev/null || echo "")
  [ -n "$body" ] || return 0

  local ws="${BOUCLE_WORKSPACE:-.}"
  mkdir -p "$ws/.boucle/$iid" "$ws/.boucle-state/$iid" 2> /dev/null || true

  local iterations
  iterations=$(printf '%s\n' "$body" | awk '/^### Iterations$/ { keep = 1; next } /^### / { keep = 0 } /^<\/details>/ { keep = 0 } keep')
  if [ -n "$(printf '%s' "$iterations" | tr -d '[:space:]')" ] \
    && [ ! -s "$ws/.boucle/$iid/iterations.md" ]; then
    printf '%s\n' "$iterations" > "$ws/.boucle/$iid/iterations.md" 2> /dev/null || true
    echo "[boucle] restored iterations.md from the issue state note"
  fi

  local outcome
  outcome=$(printf '%s\n' "$body" | awk '/^### Last outcome$/ { keep = 1; next } /^### / { keep = 0 } /^<\/details>/ { keep = 0 } keep' | tr -d '[:space:]')
  if [ -n "$outcome" ] && [ ! -s "$ws/.boucle/$iid/last-outcome" ]; then
    printf '%s\n' "$outcome" > "$ws/.boucle/$iid/last-outcome" 2> /dev/null || true
  fi
  return 0
}

# ── Cost accounting (#35) ───────────────────────────────────────────────

# boucle_cost_summary <issue> — markdown breakdown of what this issue cost.
#
# Reads the accumulator bin/jc appends to on every agent invocation. Prints
# nothing when there is no data, so callers can embed it unconditionally.
#
# Dollar figures appear ONLY when BOUCLE_PRICING_JSON supplied a price for
# the model that actually ran. Boucle is provider-agnostic and prices drift:
# a confident wrong number is worse than tokens alone.
boucle_cost_summary() {
  local iid="$1"
  local file="${BOUCLE_WORKSPACE:-.}/.boucle-state/${iid}/cost.json"
  [ -s "$file" ] || return 0
  command -v jq > /dev/null 2>&1 || return 0
  jq -r '
    if (.entries | length) == 0 then empty else
    ([.entries[] | .prompt_tokens // 0] | add) as $pt
    | ([.entries[] | .completion_tokens // 0] | add) as $ct
    | ([.entries[] | .cost_usd // 0] | add) as $cost
    | ([.entries[] | select(.cost_usd != null)] | length) as $priced
    | "### Cost\n\n| Role | Runs | Prompt | Completion |"
      + (if $priced > 0 then " Cost |" else "" end)
      + "\n|---|---:|---:|---:|"
      + (if $priced > 0 then "---:|" else "" end)
      + "\n"
      + ([.entries | group_by(.role)[]
          | "| \(.[0].role) | \(length) | \([.[] | .prompt_tokens // 0] | add) | \([.[] | .completion_tokens // 0] | add) |"
            + (if $priced > 0 then " $\([.[] | .cost_usd // 0] | add | .*10000 | round / 10000) |" else "" end)]
         | join("\n"))
      + "\n| **total** | \(.entries | length) | **\($pt)** | **\($ct)** |"
      + (if $priced > 0 then " **$\($cost * 10000 | round / 10000)** |" else "" end)
      + (if $priced > 0 and $priced < (.entries | length) then "\n\n_Some runs have no price for their model — the total is a lower bound._" else "" end)
    end
   ' "$file" 2> /dev/null || true
}

# Comma-separated list in, JSON array of strings out (`[]` when empty). No jq
# dependency, matching boucle_health_record: the health row must never break
# the loop.
boucle_json_array() {
  local list="${1:-}" items
  if [ -z "$list" ]; then
    printf '[]'
    return 0
  fi
  items=$(printf '%s' "$list" | tr ',' '\n' \
    | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' \
    | grep -v '^$' \
    | sed 's/.*/"&"/' \
    | paste -sd, - 2> /dev/null || true)
  if [ -z "$items" ]; then
    printf '[]'
  else
    printf '[%s]' "$items"
  fi
}

# ── Loop-health measurement (#52) ─────────────────────────────────────
# Append one JSONL line per agent run to .boucle-state/<issue>/health.jsonl.
# Derived from what bin/jc already emits ([boucle:metrics], [boucle:prompt],
# cost.json) plus the run exit code. Survives across iterations via the
# state cache (like cost.json). Read by bin/health and by the escalation
# diagnostic below.
# skills and arm (args 10-11) make this the JOIN table between "what the run
# was given" and "how the run went". They were previously in a separate
# skills-used.json that nothing could join against an outcome, which is the
# whole reason skill effectiveness was unmeasurable.
boucle_health_record() {
  local iid="$1" role="$2" iteration="$3" exit_code="$4"
  local prompt_chars="${5:-0}" tokens="${6:-}" cost="${7:-}"
  local model="${8:-}" provider="${9:-}"
  local skills="${10:-}" arm="${11:-}" setup_fail="${12:-}"
  local swarm="${13:-0}"
  case "$swarm" in '' | *[!0-9]*) swarm=0 ;; esac
  # What the SKILLS FIELD IS EVIDENCE OF, which the field itself cannot say:
  # an empty list means "no skills used" and "the extractor does not match
  # this transcript" identically, and the second is a broken sensor reporting
  # a finding. See skills_evidence() in bin/jc.
  local skills_evidence="${14:-}"
  # WHICH lessons the prompt carried (args 15-16), the companion of the skills
  # field. Prefixed ids: e<N> engine, l<N> this repository's own. The source
  # says what a short or empty list is evidence of — "matched", "default"
  # (nothing matched, critical set substituted), "withheld" (experiment none
  # arm) or "unbuilt" (the run exited before the prompt reached that stage).
  local lessons="${15:-}" lessons_source="${16:-}"
  # THE GATE STATUS THE REVIEWER WAS GIVEN (arg 17): "pass" when CI handed
  # the reviewer an established gate result (BOUCLE_GATE_EVIDENCE), "none"
  # when the review ran ungated. Every other role passes nothing, and an
  # absent key is not a status: the retro counts gated and ungated reviews
  # from this field alone.
  local gate="${17:-}" gate_json=""
  [ -z "$gate" ] || gate_json=$(printf ',"gate":"%s"' "$gate")
  local file="${BOUCLE_WORKSPACE:-.}/.boucle-state/${iid}/health.jsonl"
  mkdir -p "$(dirname "$file")" 2> /dev/null || true
  local ts skills_json lessons_json
  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  # Comma-separated in, JSON array out. No jq dependency: this runs on every
  # agent invocation and must never be the thing that breaks the loop.
  skills_json="[]"
  if [ -n "$skills" ]; then
    skills_json="[$(printf '%s' "$skills" | tr ',' '\n' \
      | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' \
      | grep -v '^$' \
      | sed 's/.*/"&"/' \
      | paste -sd, - 2> /dev/null || true)]"
    [ "$skills_json" = "[]" ] || [ -n "$skills_json" ] || skills_json="[]"
  fi
  lessons_json="[]"
  if [ -n "$lessons" ]; then
    lessons_json="[$(printf '%s' "$lessons" | tr ',' '\n' \
      | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' \
      | grep -v '^$' \
      | sed 's/.*/"&"/' \
      | paste -sd, - 2> /dev/null || true)]"
    [ -n "$lessons_json" ] || lessons_json="[]"
  fi
  printf '{"timestamp":"%s","role":"%s","iteration":%s,"exit_code":%s,"prompt_chars":%s,"tokens":"%s","cost_usd":"%s","model":"%s","provider":"%s","skills":%s,"skills_evidence":"%s","arm":"%s","setup_fail":"%s","swarm_spawns":%s,"lessons":%s,"lessons_source":"%s"%s}\n' \
    "$ts" "$role" "$iteration" "$exit_code" "$prompt_chars" "${tokens:-n/a}" "${cost:-n/a}" "$model" "$provider" \
    "$skills_json" "$skills_evidence" "${arm:-full}" "$setup_fail" "$swarm" \
    "$lessons_json" "$lessons_source" "$gate_json" \
    >> "$file" 2> /dev/null || true
  boucle_metrics_sync_health "$iid" || true
}

# Append a verdict/outcome line to health.jsonl. Called by the jobs
# (worker: committed/no-changes/build-fail; reviewer/e2e: PASS/FAIL/UNCERTAIN;
# merger: merged/conflict). One line per stage outcome.
boucle_health_outcome() {
  local iid="$1" role="$2" outcome="$3" detail="${4:-}"
  local violated="${5:-}" declared="${6:-}"
  local file="${BOUCLE_WORKSPACE:-.}/.boucle-state/${iid}/health.jsonl"
  mkdir -p "$(dirname "$file")" 2> /dev/null || true
  local ts extra=""
  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  if [ -n "$declared" ]; then
    case "$declared" in
      true) declared=true ;;
      *) declared=false ;;
    esac
    extra=$(printf ',"violated":%s,"violations_declared":%s' "$(boucle_json_array "$violated")" "$declared")
  fi
  printf '{"timestamp":"%s","role":"%s","outcome":"%s","detail":"%s"%s}\n' \
    "$ts" "$role" "$outcome" "$detail" "$extra" \
    >> "$file" 2> /dev/null || true
  boucle_metrics_sync_health "$iid" || true
}

# ── Merge-gate approval ───────────────────────────────────────────────
#
# ONE definition of "approved", because there were two and they disagreed.
#
# dispatch.sh accepts the magic word: a human replying `approved` on the PR
# moves the issue to boucle:merging and chains the merger. That contract
# exists because GitHub emoji reactions have NO webhook (LESSONS.yml #85,
# #89), and it is NOT gated on mono-user — it fires on the boucle:approval
# label alone.
#
# doctor.sh then re-checked the same question with forge_mr_approvals, which
# counts only NATIVE reviews (`state == "APPROVED"`). A comment produces
# none, so every issue that sat at boucle:merging long enough for a doctor
# sweep was escalated with "no longer approved" — wording that implies an
# approval was withdrawn when none ever existed on that path.
#
# On a mono-user install the two can never agree: the PR author and the
# approver are the same account, and GitHub refuses to let anyone approve
# their own pull request. The native check is not merely stricter there, it
# is unsatisfiable — so the comment path is the only one, and the doctor
# rejected it.
#
# Callers must use this rather than calling forge_mr_approvals directly.
# The emoji signal stays in doctor.sh (it needs the approval-request note),
# so a caller that wants it ORs it with this.

# boucle_mr_is_approved <mr_iid>
#   Exit 0 when the merge gate is satisfied, non-zero otherwise.
boucle_mr_is_approved() {
  local mr_iid="${1:-}"
  [ -n "$mr_iid" ] || return 1

  # 1. Native review approval (multi-user installs, or a second reviewer).
  [ "$(forge_mr_approvals "$mr_iid" 2> /dev/null)" = "true" ] && return 0

  command -v jq > /dev/null 2>&1 || return 1

  # 2. The magic word, matched exactly as dispatch matches it: the FIRST
  #    line of the comment, trimmed, case-insensitively equal to "approved".
  #    Anything else at boucle:approval is feedback, not an approval.
  #
  #    Humans are told from the bot by the ABSENCE of the agent marker, not
  #    by actor identity — SKILL.md invariant I7, and the only rule that
  #    holds in mono-user mode where the bot posts as the human's account.
  local marker="${BOUCLE_AGENT_MARKER:-<!-- boucle:agent -->}"
  forge_mr_notes "$mr_iid" 2> /dev/null | jq -e --arg m "$marker" '
        [.[]
          | select((.system // false) | not)
          | select((.body // "") | contains($m) | not)
          | ((.body // "") | split("\n")[0] | gsub("^\\s+|\\s+$"; "") | ascii_downcase == "approved")]
        | any' > /dev/null 2>&1 && return 0

  return 1
}

# ── Skill-effectiveness measurement (docs/skills-audit.md §03) ────────
#
# Boucle ships 62 skills, asks every agent to load them, and until now could
# not answer whether loading them helped: skills-used.json recorded WHICH
# skills loaded and nothing recorded HOW THE RUN WENT, so the two could never
# be joined. health.jsonl now carries both (skills + arm + setup_fail on the
# run record), which makes the join local to one file.
#
# Three deliberate choices, each of which is the difference between a number
# and a number that means something:
#
#   1. GRADED outcomes, not a binary verdict. Iterations-to-pass and human
#      touches carry far more information per issue than pass/fail, and no
#      consumer has the issue volume to detect a 3-6 pp effect on a binary.
#
#   2. RANDOMISED arm, not a correlation. The agent chooses when to load a
#      skill, and it chooses on the issues it judges hard — which need more
#      iterations regardless. A raw correlation over the logs would show
#      skills making things WORSE even if they help. Randomising what the
#      prompt is given breaks that confound. Opt-in (BOUCLE_EXPERIMENT):
#      it deliberately degrades some runs, which is the consumer's call.
#
#   3. A DURABLE sink. health.jsonl lives in .boucle-state/ (gitignored,
#      destroyed with the container) and in $BOUCLE_STATE_CACHE (never
#      survives an ephemeral runner). It is the working table, not the
#      archive: one row per issue is published to a metrics branch at the
#      terminal transition, which is the only copy that outlives the job.

BOUCLE_METRICS_BRANCH="${BOUCLE_METRICS_BRANCH:-boucle/metrics}"
BOUCLE_METRICS_FILE="${BOUCLE_METRICS_FILE:-metrics.jsonl}"
# The class of the last failed `git push` (see boucle_metrics_push_class), set
# by boucle_metrics_git_append and read by the WARN lines and the health row.
BOUCLE_METRICS_LAST_PUSH_ERROR="${BOUCLE_METRICS_LAST_PUSH_ERROR:-}"
# Per-issue RAW health log on the same branch. health.jsonl is written into
# .boucle-state/ inside whichever job produced it, and every boucle job runs
# on a fresh ephemeral runner with an empty workspace. The job that applies
# the TERMINAL label is almost never the job that did the work — a doctor
# sweep, a post-merge e2e — so at publish time the local health.jsonl is a
# file that has never existed in that container, and the summary row was
# computed over an empty table: "no health data for issue #N — nothing to
# publish", on an issue that had just completed a full loop. That is the same
# class of defect this measurement exists to catch — an operation that
# succeeds while its effect is null. The raw log is therefore pushed as it is
# written, not read back at the end from a file that is not there.
BOUCLE_METRICS_RAW_DIR="${BOUCLE_METRICS_RAW_DIR:-raw}"
# Last publish outcome, mirrored to a forge CI variable. The metrics branch is
# the durable sink, but it is also the thing that fails in the failure mode
# this mirror exists to diagnose: a publish that cannot push leaves no row and
# no branch event. A CI variable is independent of the git credential, survives
# the ephemeral runner, and the retro digest runs with the forge context needed
# to read it. Value: one JSON object with the metrics_publish event shape.
BOUCLE_METRICS_LAST_PUBLISH_VAR="${BOUCLE_METRICS_LAST_PUBLISH_VAR:-BOUCLE_METRICS_LAST_PUBLISH}"

# boucle_metrics_enabled
#
# Is the metrics BRANCH write on? Default yes; opt OUT with
# BOUCLE_METRICS_ENABLED=false (also accepts 0/no/off, any case).
#
# Deliberately opt-OUT, and deliberately not `= "true"`: a default-on flag
# tested for equality against one spelling turns every other spelling into a
# silent disable, so a consumer who sets BOUCLE_METRICS_ENABLED=1 to be
# helpful gets the opposite of what they asked for — and gets it silently,
# which is the worst way to lose a measurement. Only an explicitly falsy
# value disables; anything unrecognised leaves it on.
#
# Scope is the BRANCH WRITE only. health.jsonl keeps being written locally
# whatever this says: it predates the metrics branch and feeds bin/health and
# the escalation diagnostic, which are decision-support, not analytics.
boucle_metrics_enabled() {
  case "$(printf '%s' "${BOUCLE_METRICS_ENABLED:-true}" | tr '[:upper:]' '[:lower:]')" in
    false | 0 | no | off) return 1 ;;
    *) return 0 ;;
  esac
}

# boucle_classify_setup_failure <log>
#
# Print the setup-failure family when the transcript shows the run was
# blocked by its ENVIRONMENT rather than by the task; print nothing
# otherwise. The discriminator is "did the agent reach the work?" — a
# missing interpreter, an absent dependency or an unresolvable path stops
# it before the task; a failing test does not.
#
# This is ORTHOGONAL to the build-fail outcome, not a competitor to it: a
# run can be both, and build-fail stays authoritative for "the code did not
# build". Grouped as one family per the study's environment_infrastructure
# mode, which is the mode with the largest measured skill effect
# (5.3% -> 0.2%) and therefore the leading indicator for boucle.
#
# Service-lifecycle signatures (EADDRINUSE and friends) are deliberately
# EXCLUDED: the study measures them as a separate mode with a much smaller
# effect (2.7% -> 0.8%), and folding them in here would dilute the signal
# this function exists to catch.
boucle_classify_setup_failure() {
  local log="${1:-}"
  [ -f "$log" ] || return 0
  [ -s "$log" ] || return 0

  # Ordered most-specific first: the first family that matches wins, so a
  # log carrying several signatures is attributed to the sharpest one.
  if grep -qiE 'ModuleNotFoundError|ImportError: cannot import|Cannot find module|Could not resolve dependency|npm ERR!.*(ENOENT|ERESOLVE)|error: externally-managed-environment|no matching distribution found' "$log" 2> /dev/null; then
    echo "dependency"
    return 0
  fi
  if grep -qiE 'command not found|: not found$|is not recognized as an internal|executable file not found|No such command' "$log" 2> /dev/null; then
    echo "toolchain"
    return 0
  fi
  if grep -qiE "ENOENT: no such file or directory, (open|stat|scandir)|cannot open .*: No such file or directory|chdir: .*No such file|error: pathspec .* did not match" "$log" 2> /dev/null; then
    echo "path"
    return 0
  fi
  if grep -qiE 'EACCES|Permission denied \(publickey\)|Operation not permitted' "$log" 2> /dev/null; then
    echo "permission"
    return 0
  fi
  return 0
}

# boucle_experiment_arm <iid>
#
# Print the experiment arm for an issue: full | lessons | none.
#
#   full     the complete prompt (skill catalogue + lessons) — current behaviour
#   lessons  lessons only, no catalogue      — the study's Workflow Memory arm
#   none     neither                          — the study's Raw arm
#
# OFF BY DEFAULT, and it must stay that way: two arms out of three ship a
# deliberately degraded prompt, which costs the consumer real iterations.
# Enable with BOUCLE_EXPERIMENT=on once the consumer has agreed to trade
# some throughput for an answer. When off, every issue is "full" and the
# recorded arm still lets the analysis tell an experiment run from a
# normal one.
#
# The assignment is a hash of the issue id, not a coin flip: every role and
# every iteration of the same issue must land in the SAME arm, or the arm
# stops being a property of the issue and the comparison collapses.
boucle_experiment_arm() {
  local iid="${1:-}"
  case "${BOUCLE_EXPERIMENT:-off}" in
    on | true | 1 | 3arm) ;;
    *)
      echo "full"
      return 0
      ;;
  esac
  [ -n "$iid" ] || {
    echo "full"
    return 0
  }
  local h
  h=$(printf 'boucle-arm-%s' "$iid" | cksum 2> /dev/null | cut -d' ' -f1)
  case "$h" in
    '' | *[!0-9]*)
      echo "full"
      return 0
      ;;
  esac
  case $((h % 3)) in
    0) echo "full" ;;
    1) echo "lessons" ;;
    *) echo "none" ;;
  esac
}

# boucle_human_touches <iid>
#
# Print "<spec>\t<delivery>": how many times a human had to intervene, split
# by WHICH failure the intervention points at.
#
#   spec      human notes on the ISSUE, minus the amend-in-flight ones.
#             A high count means triage produced a spec the human had to
#             correct — a triage-quality signal.
#   delivery  human notes on the MR/PR, plus the amend-in-flight ones (a
#             human comment landing mid-work IS delivery feedback).
#             A worker-quality signal, and the one skills act on.
#
# Humans are identified by the ABSENCE of the agent marker, never by actor
# identity — SKILL.md invariant I7, and the only rule that holds in
# mono-user mode where the bot and the human are the same account.
boucle_human_touches() {
  local iid="${1:-}"
  local spec=0 delivery=0 amends=0
  [ -n "$iid" ] || {
    printf '0\t0\n'
    return 0
  }
  command -v jq > /dev/null 2>&1 || {
    printf '0\t0\n'
    return 0
  }

  local marker="${BOUCLE_AGENT_MARKER:-<!-- boucle:agent -->}"

  spec=$(forge_issue_notes "$iid" 2> /dev/null \
    | jq -r --arg m "$marker" \
      '[.[] | select((.system // false) | not)
            | select((.body // "") | contains($m) | not)] | length' \
      2> /dev/null || echo 0)

  local mr_iid
  mr_iid=$(forge_mr_lookup_by_branch "boucle/$iid" 2> /dev/null || echo "")
  if [ -n "$mr_iid" ] && [ "$mr_iid" != "null" ]; then
    delivery=$(forge_mr_notes "$mr_iid" 2> /dev/null \
      | jq -r --arg m "$marker" \
        '[.[] | select((.system // false) | not)
              | select((.body // "") | contains($m) | not)] | length' \
        2> /dev/null || echo 0)
  fi

  local health
  health=$(boucle_metrics_hydrate_health "$iid")
  if [ -n "$health" ] && [ -s "$health" ]; then
    amends=$(grep -c '"outcome":"amended-in-flight"' "$health" 2> /dev/null || echo 0)
  fi

  case "$spec" in '' | *[!0-9]*) spec=0 ;; esac
  case "$delivery" in '' | *[!0-9]*) delivery=0 ;; esac
  case "$amends" in '' | *[!0-9]*) amends=0 ;; esac

  # An amend-in-flight is a human note on the ISSUE that arrived during
  # work. It is delivery feedback, so move it across rather than counting
  # it on both sides.
  spec=$((spec - amends))
  [ "$spec" -lt 0 ] && spec=0
  delivery=$((delivery + amends))

  printf '%s\t%s\n' "$spec" "$delivery"
}

# boucle_metrics_row <iid> <terminal>
#
# prompt_chars_max is the only record of assembled prompt size that outlives
# the job: health.jsonl lives in .boucle-state/ (gitignored, destroyed with
# the container) and in BOUCLE_STATE_CACHE (never survives an ephemeral
# runner). Without it, "how close do consumers run to context rot" is
# unanswerable — the per-run [boucle:prompt] line is written to a job log
# nobody aggregates. verdicts carries the reviewer/e2e outcomes for the same
# reason: they are what distinguishes a first-pass success from a recovery.
#
# EVERY documented field is present in the row, ALWAYS — a value when the runs
# reported one, an explicit null (with the reason in telemetry_gap) when they
# did not. A key that is simply absent cannot be told apart from a key the
# reader does not know about, and a reader that takes the absence for a zero
# invents a measurement: rows shipped without cost_usd at all, so every cost
# aggregate over the metrics branch reported null and the retro could not tell
# "no pricing configured" from "the field was never written". The reason
# vocabulary is shared with the digest's per-row gaps (LOOP.md):
#   no_runs | model_unavailable | tokens_unavailable | cost_unavailable |
#   verdict_missing — a run happened and no gate outcome was recorded: an
#   empty verdicts array after a completed run IS a gap, not a pass.
# `coverage` summarises them: complete | partial (| no-data, written by
# boucle_metrics_gap_row when there is no health log to summarise at all).
#
# Print ONE JSON object summarising the whole issue. <terminal> is the state
# the issue ended in: done | human.
#
# iterations_to_pass is CENSORED at BOUCLE_MAX_ITERATIONS: an escalated issue
# did not take N iterations, it took "at least N". The censored flag is what
# stops a later analysis from averaging the two together and reporting a
# number that is wrong in a direction it cannot detect.
boucle_metrics_row() {
  local iid="${1:-}" terminal="${2:-unknown}"
  command -v jq > /dev/null 2>&1 || return 0
  local health
  health=$(boucle_metrics_hydrate_health "$iid")
  [ -n "$health" ] && [ -s "$health" ] || return 0

  local touches spec delivery
  touches=$(boucle_human_touches "$iid" 2> /dev/null || printf '0\t0')
  spec=$(printf '%s' "$touches" | cut -f1)
  delivery=$(printf '%s' "$touches" | cut -f2)

  local max_iter="${BOUCLE_MAX_ITERATIONS:-5}"
  case "$max_iter" in '' | *[!0-9]*) max_iter=5 ;; esac

  jq -s -c \
    --arg iid "$iid" \
    --arg terminal "$terminal" \
    --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg project "${BOUCLE_PROJECT_ID:-}" \
    --argjson spec "${spec:-0}" \
    --argjson delivery "${delivery:-0}" \
    --argjson max_iter "$max_iter" \
    '
    ([.[] | select(has("iteration")) | .iteration] | map(select(type == "number"))) as $iters
    | ([.[] | select(has("skills")) | .skills[]] | unique) as $skills
    | ([.[] | select(has("lessons")) | .lessons[]] | unique) as $lessons
    | ([.[] | select(.role == "reviewer" and .violations_declared == true)]) as $vrows
    | ([$vrows[] | (.violated // [])[]] | unique) as $violations
    | ([.[] | select(has("arm")) | .arm] | map(select(. != null and . != "")) | last // "full") as $arm
    | ([.[] | select(has("setup_fail")) | .setup_fail] | map(select(. != null and . != ""))) as $setup
    | ([.[] | select(has("outcome"))]) as $outcomes
    | ([.[] | select(has("iteration"))] | length) as $runs
    | ([.[] | select(.model != null and .model != "") | .model] | unique) as $models
    # Numeric values only, from a number OR a numeric string: the health writer
    # records an unreported value as the string "n/a" (#119), so summing with
    # `tonumber?` keeps the real figures and drops the placeholder. `add` over
    # an empty stream is null — "not measured" — never a fabricated 0. A
    # `type == "number"` filter alone matched NOTHING (every value in the health
    # log is a string there), which is how a row ended up with tokens:null
    # beside a raw log that held millions of them.
    | ([.[] | select(has("tokens")) | (.tokens | tonumber? // empty)] | add) as $tokens
    | ([.[] | select(has("cost_usd")) | (.cost_usd | tonumber? // empty)] | add) as $cost
    | ([$outcomes[] | select(.role == "reviewer" or .role == "e2e") | .outcome]) as $verdicts
    | (($iters | max) // 0) as $last_iter
    | [
        (if $runs == 0 then "no_runs" else empty end),
        (if ($models | length) == 0 then "model_unavailable" else empty end),
        (if $tokens == null then "tokens_unavailable" else empty end),
        (if $cost == null then "cost_unavailable" else empty end),
        (if ($verdicts | length) == 0 and $runs > 0 then "verdict_missing" else empty end)
      ] as $gap
    | {
        # 2 adds lessons / lessons_n / runs_lessons_*: WHICH lessons the
        # prompts carried, the companion of the skills fields. Additive —
        # every schema-1 key keeps its name and meaning.
        # 3 adds cost_usd, coverage and telemetry_gap: the row states what it
        # could NOT measure instead of leaving the reader to infer it from an
        # absent key. Additive too — schema-1 and schema-2 keys keep their
        # names and meaning.
        # 4 adds the violated-lesson keys: violations / violations_n /
        # runs_violations_declared / runs_pass_with_violations — what the
        # reviewer DECLARED the work violated, the companion of the lessons
        # keys. Additive as well.
        schema: 4,
        timestamp: $ts,
        project: $project,
        issue: $iid,
        terminal: $terminal,
        arm: $arm,
        iterations: $last_iter,
        iterations_censored: ($terminal != "done"),
        max_iterations: $max_iter,
        runs: $runs,
        skills: $skills,
        skills_n: ($skills | length),
        # How much to trust skills / skills_n above. runs_skills_unparsed > 0
        # means the extractor saw skill_manage activity it could not read, so
        # the skill figures for this issue are wrong rather than empty — and
        # an all-zero skills column across a project with a non-zero count
        # here is a broken sensor, not a finding about agent behaviour.
        runs_skills_unparsed: ([.[] | select(.skills_evidence == "unparsed")] | length),
        runs_skills_not_invoked: ([.[] | select(.skills_evidence == "not-invoked")] | length),
        # The union of the lesson ids carried by the prompts of this issue,
        # e<N> from the engine file and l<N> from the repository. This is what
        # makes the selection of a lesson countable across issues: one never
        # appears here is dead weight, and one that appears on every issue is
        # not being retrieved, it is being paid for on every run.
        lessons: $lessons,
        lessons_n: ($lessons | length),
        # How much to trust the two above, the same distinction skills_evidence
        # draws. A default run carries the critical set because NOTHING matched
        # the issue, and a withheld one carries nothing by experimental design;
        # counting either as a selection would read the retrieval as working.
        runs_lessons_default: ([.[] | select(.lessons_source == "default")] | length),
        runs_lessons_withheld: ([.[] | select(.lessons_source == "withheld")] | length),
        runs_lessons_unbuilt: ([.[] | select(.lessons_source == "unbuilt")] | length),
        # What the reviewer DECLARED the work violated: the union of `violated`
        # over the reviewer rows where the Violated lessons line was written
        # (violations_declared == true). Only declared rows count — an issue
        # with none is unmeasured, never clean, and its empty union says
        # nothing was declared rather than nothing was violated. A PASS that
        # names a violation is recorded as is and counted in
        # runs_pass_with_violations, never overridden.
        violations: $violations,
        violations_n: ($violations | length),
        runs_violations_declared: ($vrows | length),
        runs_pass_with_violations: ([$vrows[] | select(.outcome == "PASS" and ((.violated // []) | length) > 0)] | length),
        setup_failures: ($setup | length),
        setup_failure_families: ($setup | unique),
        human_spec: $spec,
        human_delivery: $delivery,
        build_fails: ([$outcomes[] | select(.outcome == "build-fail")] | length),
        no_changes: ([$outcomes[] | select(.outcome == "no-changes")] | length),
        verdicts: $verdicts,
        prompt_chars_max: ([.[] | select(has("prompt_chars")) | .prompt_chars
                            | numbers] | max // 0),
        swarm_spawns: ([.[] | select(has("swarm_spawns")) | .swarm_spawns
                        | numbers] | add // 0),
        # A run whose usage was not captured records "n/a", not 0 (the health
        # printf). Summing with `tonumber? // 0` (the pre-#119 form) coerced
        # that n/a into a FAKE 0 at the issue level — indistinguishable from
        # "these runs consumed nothing" (observed: every boucle.dev issue
        # published tokens:0 while transcripts held the real figures). Keep
        # the absence honest: sum only numeric values; if NO run carried a
        # number, publish null ("not measured") instead of a fake zero.
        tokens: $tokens,
        # The same sum for dollars: null when NO run carried a numeric cost.
        # Two different facts produce that null and telemetry_gap is what
        # tells them apart — cost_unavailable (no BOUCLE_PRICING_JSON, or the
        # provider reported no usage) is not the same finding as a field that
        # was never written at all.
        cost_usd: $cost,
        coverage: (if ($gap | length) == 0 then "complete" else "partial" end),
        telemetry_gap: $gap
      }' "$health" 2> /dev/null || true
}

# boucle_metrics_gap_row <iid> <terminal> [reason]
#
# Print the row a terminal transition publishes when there is NO health log to
# summarise — a coverage row, not a measurement.
#
# Emission is MANDATORY: an issue that reaches done/human is a run the loop
# finished, and a run that leaves no row is a blind spot nobody can even
# count. The first implementation returned nothing in that case ("no health
# data for issue #N — nothing to publish"), which is how a window of 33 closed
# issues came to hold 3 metrics rows with the other 30 missing and nothing
# anywhere saying so.
#
# What makes this honest rather than a fabricated zero: every measurement is an
# explicit null, the arrays are empty, and `coverage: "no-data"` plus
# `telemetry_gap: ["no_health_data"]` says why. Readers that average rows MUST
# skip it (bin/skills-stats does), and the retro digest counts it as a gap
# rather than as a row.
#
# [reason] is a closed vocabulary, but it may be a SPACE-SEPARATED list when one
# row has more than one thing to say. A close outside the loop carries both
# `no_health_data` (there is no health log to summarise) and
# `close_without_collected_run` (the issue was closed with no collected run).
# Keeping `no_health_data` in the list is what makes the existing digest exclude
# the row from `usable` coverage without editing retro.sh (#175 owns that file):
# a synthesized close row MUST never be counted as a measured delivery.
boucle_metrics_gap_row() {
  local iid="${1:-}" terminal="${2:-unknown}" reason="${3:-no_health_data}"
  [ -n "$iid" ] || return 0
  command -v jq > /dev/null 2>&1 || return 0
  local max_iter="${BOUCLE_MAX_ITERATIONS:-5}"
  case "$max_iter" in '' | *[!0-9]*) max_iter=5 ;; esac
  jq -n -c \
    --arg iid "$iid" \
    --arg terminal "$terminal" \
    --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg project "${BOUCLE_PROJECT_ID:-}" \
    --arg reason "$reason" \
    --argjson max_iter "$max_iter" \
    '{
       schema: 4,
       timestamp: $ts,
       project: $project,
       issue: $iid,
       terminal: $terminal,
       arm: "unknown",
       coverage: "no-data",
       iterations: null,
       iterations_censored: null,
       max_iterations: $max_iter,
       runs: null,
       skills: [],
       skills_n: 0,
       runs_skills_unparsed: 0,
       runs_skills_not_invoked: 0,
       lessons: [],
       lessons_n: 0,
       runs_lessons_default: 0,
       runs_lessons_withheld: 0,
       runs_lessons_unbuilt: 0,
       violations: [],
       violations_n: 0,
       runs_violations_declared: 0,
       runs_pass_with_violations: 0,
       setup_failures: null,
       setup_failure_families: [],
       human_spec: null,
       human_delivery: null,
       build_fails: null,
       no_changes: null,
       verdicts: [],
       prompt_chars_max: null,
       swarm_spawns: null,
       tokens: null,
       cost_usd: null,
       telemetry_gap: ($reason | split(" ") | map(select(. != "")))
     }' 2> /dev/null || true
}

# boucle_ci_warning <message>
#
# Emit a warning annotation when the job runs on GitHub Actions. The publish
# path is fail-open, so a failed metrics write reaches nobody by default: its
# stderr WARN is a line in a job log no one aggregates, and the runner that
# wrote it is gone before the retro runs. The annotation makes the failure
# survive the job (it is attached to the run summary, not to the ephemeral
# container). Other forges keep the stderr line the caller already emits.
boucle_ci_warning() {
  local msg="${1:-}"
  [ -n "$msg" ] || return 0
  case "${GITHUB_ACTIONS:-}" in
    true) printf '::warning::%s\n' "$msg" ;;
    *) : ;;
  esac
}

# boucle_metrics_publish_event <iid> <ok> <reason>
#
# Persist the OUTCOME of a publish attempt as a structured event in the local
# health log. Absence of a metrics row cannot distinguish the three ways a
# blackout happens — the terminal transition never called the collector
# (unwired), the collector ran but every append failed (wired-but-failing), or
# the rows were written and lost before the window query (rows lost). The
# summary row is the thing that may be missing, so the outcome must be
# recorded somewhere else: one JSONL line, written with printf only (no jq
# dependency — this must work exactly when the rest of the publish does not).
#
# <reason> is a closed vocabulary: published | disabled | no_health_data |
# git_append_failed. Written before the raw-health sync so the event travels
# to the metrics branch with the rest of the log.
#
# The LAST outcome is also mirrored to a forge CI variable. The metrics branch
# is the durable sink, but it is exactly what fails in the failure mode this
# event exists to diagnose — a publish that cannot push leaves no branch event
# either. The variable is independent of the git credential, survives the
# ephemeral runner, and is readable by the retro digest in a later job.
boucle_metrics_publish_event() {
  # <iid> <ok> <reason> [<push-error-class>] — the optional class of the push
  # failure (boucle_metrics_push_class) travels in the row as push_error.
  local iid="${1:-}" ok="${2:-false}" reason="${3:-unknown}" push_error="${4:-}" extra=""
  [ -n "$iid" ] || return 0
  local file="${BOUCLE_WORKSPACE:-.}/.boucle-state/${iid}/health.jsonl" ts line
  mkdir -p "$(dirname "$file")" 2> /dev/null || true
  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  [ -n "$push_error" ] && extra=",\"push_error\":\"$push_error\""
  line=$(printf '{"timestamp":"%s","event":"metrics_publish","iid":"%s","ok":%s,"reason":"%s"%s}' \
    "$ts" "$iid" "$ok" "$reason" "$extra")
  printf '%s\n' "$line" >> "$file" 2> /dev/null || true
  # Guarded so a caller that has not loaded the forge backend (bin/jc, a local
  # run, a unit test) pays nothing.
  if type forge_ci_var_set > /dev/null 2>&1 && [ -n "${BOUCLE_PROJECT_ID:-}" ]; then
    forge_ci_var_set "$BOUCLE_METRICS_LAST_PUBLISH_VAR" "$line" false false \
      > /dev/null 2>&1 || true
  fi
}

# boucle_metrics_fetch_to <dest>
#
# Materialise `<metrics branch>:<metrics file>` into <dest> for the READ-ONLY
# surfaces (the `bin/boucle done` cost line, the doctor's monthly summary).
# Returns 0 when the file was fetched.
#
# When it cannot be read it prints the human reason on STDOUT, a
# `[boucle] skip: <reason>` line on stderr, and returns 1 — never exits, so a
# caller under `set -euo pipefail` degrades (an unreachable branch costs a
# line, never the run). Callers decide what the reason means: the `done` note
# states it to the human, the doctor leaves the stored figure untouched.
boucle_metrics_fetch_to() {
  local dest="${1:?boucle_metrics_fetch_to <dest>}" reason=""
  # `if` and not `cmd && …`: the bare short-circuit returns 1 on a disabled
  # metrics branch, and every caller here runs under `set -e`.
  if ! boucle_metrics_enabled; then
    reason="metrics are disabled (BOUCLE_METRICS_ENABLED)"
  elif ! git rev-parse --git-dir > /dev/null 2>&1; then
    reason="this checkout is not a git repository"
  elif ! git remote get-url origin > /dev/null 2>&1; then
    reason="this checkout has no origin remote"
  elif ! GIT_TERMINAL_PROMPT=0 git fetch -q --depth 1 origin "${BOUCLE_METRICS_BRANCH:-boucle/metrics}" 2> /dev/null; then
    # GIT_TERMINAL_PROMPT=0: `bin/boucle done` runs on the human's machine, and
    # a fetch that stops to ask for a username would hang the close instead of
    # degrading. A missing credential MUST fail here, not prompt.
    reason="${BOUCLE_METRICS_BRANCH:-boucle/metrics} is unreachable"
  elif ! git cat-file -p "FETCH_HEAD:${BOUCLE_METRICS_FILE:-metrics.jsonl}" > "$dest" 2> /dev/null; then
    reason="${BOUCLE_METRICS_FILE:-metrics.jsonl} is not on ${BOUCLE_METRICS_BRANCH:-boucle/metrics}"
  else
    return 0
  fi
  printf '%s' "$reason"
  echo "[boucle] skip: cost telemetry — $reason" >&2
  return 1
}

# boucle_metrics_issue_ids
#
# Print the issue ids already present in <metrics branch>:<metrics file>, one
# per line. This is the read side of per-issue idempotence: appending a second
# row for the same issue turns one delivery into two, and a retried terminal
# transition (or a close-path publish racing the terminal hook) must not do it.
#
# Returns non-zero when the branch cannot be read — missing branch, failed
# fetch, no remote — so the caller can tell "no rows at all" from "cannot
# tell". That distinction is the fail-open contract: a fetch failure must let a
# publish proceed rather than silently swallow the measurement.
#
# `fromjson?` per line, never `jq -s`: the metrics branch is append-only and a
# crash can leave one truncated line. `-s` aborts on it and would make every
# issue look unpublished; `fromjson?` drops it and keeps the rows that parsed.
boucle_metrics_issue_ids() {
  local tmp
  tmp=$(mktemp 2> /dev/null) || return 1
  if ! boucle_metrics_fetch_to "$tmp" > /dev/null 2>&1; then
    rm -f "$tmp"
    return 1
  fi
  # fromjson? drops a truncated line instead of aborting the read. A jq that
  # somehow fails here must not abort the caller under `set -e`: no ids means
  # "proceed", which is the fail-open direction.
  jq -R -r 'fromjson? | select(type == "object" and .issue != null and .issue != "") | (.issue | tostring)' "$tmp" 2> /dev/null || true
  rm -f "$tmp"
  return 0
}

# boucle_metrics_issue_has_row <iid>
#
# True when <iid> already has a row on the metrics branch. False when it does
# not, and ALSO false when the branch cannot be read: a failed idempotence probe
# must fail OPEN (publish anyway) — losing a measurement to a network hiccup is
# the defect this whole file exists to prevent, while a duplicate row is the
# smaller, repairable harm.
boucle_metrics_issue_has_row() {
  local iid="${1:-}" ids
  [ -n "$iid" ] || return 1
  ids=$(boucle_metrics_issue_ids 2> /dev/null) || return 1
  [ -n "$ids" ] || return 1
  printf '%s\n' "$ids" | grep -qxF "$iid"
}

# boucle_cost_note_line <iid>
#
# The `Cost:` line of the `bin/boucle done` evidence note (#452), or nothing
# when <iid> is empty.
#
# `done` runs in the HUMAN's checkout, not the worker's container, so
# `.boucle-state/<iid>/cost.json` — the accumulator `record_cost` appends to —
# is ABSENT there. The durable source is the issue's own row on the metrics
# branch, so that is what this reads.
#
# NEVER returns non-zero: `bin/boucle` runs under `set -euo pipefail` and a
# close must not fail because a figure is missing. A figure it cannot establish
# is stated with its reason ("unknown — …"); an unpriced row reports the tokens
# and calls the cost unmeasured. A null cost and a zero cost are different
# facts, and this NEVER prints `$0.00` for "not measured" (boucle_metrics_row
# sums with `tonumber? | add`, so an all-`n/a` set yields null, never 0).
boucle_cost_note_line() {
  local iid="${1:-}" tmp="" reason="" row="" row_fields="" coverage=""
  local runs="" tokens="" cost=""
  [ -n "$iid" ] || return 0
  if ! command -v jq > /dev/null 2>&1; then
    printf 'Cost: unknown — jq is unavailable, so the metrics branch could not be read.'
    return 0
  fi
  tmp=$(mktemp 2> /dev/null) || tmp=""
  if [ -z "$tmp" ]; then
    printf 'Cost: unknown — no temporary file could be created to read the metrics branch.'
    return 0
  fi
  if ! reason=$(boucle_metrics_fetch_to "$tmp"); then
    rm -f "$tmp" 2> /dev/null || true
    printf 'Cost: unknown — %s.' "${reason:-the metrics branch could not be read}"
    return 0
  fi
  # fromjson? per line, never `jq -s`: a truncated line (a crash during an
  # append) must cost that row, not the read.
  row=$(jq -R -s -c --arg iid "$iid" '
    split("\n")
    | map(fromjson? // empty)
    | map(select(type == "object"))
    | map(select(((.issue // "") | tostring) == $iid))
    | last // empty
  ' "$tmp" 2> /dev/null || true)
  rm -f "$tmp" 2> /dev/null || true
  if [ -z "$row" ]; then
    printf 'Cost: unknown — issue #%s has no row on `%s`. A row is published at the terminal transition only.' \
      "$iid" "${BOUCLE_METRICS_BRANCH:-boucle/metrics}"
    return 0
  fi
  # `|` and not @tsv: a tab is IFS WHITESPACE, so `read` collapses a run of
  # them and an empty field (tokens not measured) shifts every later field one
  # to the left — `2<TAB>5000<TAB><TAB>partial` read as cost="partial".
  row_fields=$(printf '%s' "$row" | jq -r '
    [ (if (.runs | type) == "number" then (.runs | tostring) else "" end),
      (if (.tokens | type) == "number" then (.tokens | tostring) else "" end),
      (if (.cost_usd | type) == "number" then (.cost_usd * 10000 | round / 10000 | tostring) else "" end),
      (.coverage // "") ] | join("|")
  ' 2> /dev/null || true)
  IFS='|' read -r runs tokens cost coverage <<< "$row_fields" || true
  local tok_txt="" runs_txt=""
  if [ -n "$tokens" ]; then
    tok_txt="$(boucle_thousands "$tokens") tokens"
  else
    tok_txt="tokens not measured"
  fi
  case "$runs" in
    '') runs_txt="an unmeasured number of runs" ;;
    1) runs_txt="1 agent run" ;;
    *) runs_txt="$runs agent runs" ;;
  esac
  if [ "$coverage" = "no-data" ]; then
    printf 'Cost: unknown — this issue closed with no collected run (`coverage: no-data`), so nothing was measured.'
  elif [ -n "$cost" ]; then
    printf 'Cost: %s across %s — $%s.' "$tok_txt" "$runs_txt" "$cost"
  else
    printf 'Cost: %s across %s — cost not measured (no price for the model that ran, or no usage reported).' \
      "$tok_txt" "$runs_txt"
  fi
  return 0
}

# boucle_metrics_close_collectable <labels_csv>
#
# True when a CLOSED issue's close event should synthesize a metrics row.
#
# Unlabelled closes are the defect this exists for: an interactive harness, a
# PR body `Closes #N`, a manual close — no boucle state label means no terminal
# label transition, hence no other publisher. A close whose only boucle label
# is terminal (`boucle:done` / `boucle:human`) is also collectable when its row
# is missing (the terminal publish failed).
#
# IN-FLIGHT loop labels are not: the loop still owns that close, its terminal
# hook publishes when it finishes, and a synthesized row written now would
# shadow the real one — the later terminal publish is idempotent and would
# skip. The doctor backstop collects the issue if that terminal never lands.
# Bookkeeping issues (`boucle:report`/`retro`/`board`) are never deliveries.
# An EMPTY label list is not decided here: the close webhook leaves it to
# the doctor backstop (#375, see dispatch_metrics_close_reconcile), and this
# predicate keeps answering "collectable" for the backstop, which reads it
# on a full label list.
boucle_metrics_close_collectable() {
  local labels="${1:-}"
  if printf '%s\n' "$labels" | tr ',' '\n' | grep -qxE 'boucle:(report|retro|board)'; then
    return 1
  fi
  if printf '%s\n' "$labels" | tr ',' '\n' | grep -qxE 'boucle:(triage|needs-info|spec-review|todo|working|review|approval|merging|split|blocked)'; then
    return 1
  fi
  return 0
}

# boucle_metrics_publish <iid> <terminal> [gap_reason]
#
# Append one row to <metrics branch>:<metrics file>. This is the ONLY copy of
# the measurement that outlives the job — .boucle-state/ is gitignored and
# the runner cache never survives an ephemeral runner, which is why the
# metrics that already existed (cost.json, skills-used.json) were being
# collected and then thrown away on every consumer running GitHub-hosted
# runners.
#
# An orphan branch, not main: this is an append-only measurement log, it must
# never enter the consumer's history, trigger their CI, or collide with a
# worker's branch. Fail-open throughout — a metrics write must never be the
# thing that blocks a loop from reaching done.
#
# IDEMPOTENT ON ISSUE ID: a row is appended only when the issue has none. The
# terminal hook and the close-path collector can both observe the same finish
# (the loop sets done, then closes; GitHub can also fire the close webhook
# first), and a retried job can call the terminal transition twice. Without the
# guard each of those appends another row with a fresh timestamp, so one
# delivery reads as two and the coverage denominator is inflated. The probe
# fails OPEN (see boucle_metrics_issue_has_row): a fetch failure publishes
# anyway. [gap_reason] overrides the `telemetry_gap` of a synthesized row; the
# close path passes `no_health_data close_without_collected_run`, while the
# terminal hook keeps the default.
boucle_metrics_publish() {
  local iid="${1:-}" terminal="${2:-unknown}" gap_reason="${3:-no_health_data}"
  [ -n "$iid" ] || return 0
  # Say so rather than returning silently: a disabled metric that says nothing
  # becomes "why is the metrics branch empty?" three weeks later.
  if ! boucle_metrics_enabled; then
    echo "[boucle:metrics] disabled (BOUCLE_METRICS_ENABLED=${BOUCLE_METRICS_ENABLED:-}) — issue #$iid not published; health.jsonl is still written locally" >&2
    boucle_metrics_publish_event "$iid" false "disabled"
    return 0
  fi
  if boucle_metrics_issue_has_row "$iid"; then
    echo "[boucle:metrics] issue #$iid already has a row on $BOUCLE_METRICS_BRANCH:$BOUCLE_METRICS_FILE — not appending another" >&2
    return 0
  fi

  local row
  row=$(boucle_metrics_row "$iid" "$terminal" 2> /dev/null || echo "")
  if [ -z "$row" ] || [ "$row" = "null" ]; then
    # Emission is MANDATORY: no health log does NOT mean no row. The terminal
    # transition is the one moment the loop knows an issue finished, and a run
    # that leaves no row is a blind spot nobody downstream can even count —
    # a two-month window held 33 closed issues and 3 metrics rows, with
    # nothing anywhere saying which 30 were missing. The row is written with
    # explicit nulls and the reason (coverage: no-data), so it reads as "this
    # run was not measured" rather than as a measurement of zero.
    row=$(boucle_metrics_gap_row "$iid" "$terminal" "$gap_reason" 2> /dev/null || echo "")
    if [ -z "$row" ] || [ "$row" = "null" ]; then
      echo "[boucle:metrics] no health data for issue #$iid and no usable jq — nothing to publish" >&2
      boucle_metrics_publish_event "$iid" false "no_health_data"
      boucle_ci_warning "boucle metrics publish failed for issue #$iid (reason: no_health_data) — the loop continues, the measurement does not"
      boucle_metrics_sync_health "$iid" || true
      return 0
    fi
    echo "[boucle:metrics] no health data for issue #$iid — publishing a coverage row (coverage=no-data, gap=$gap_reason) so the run is counted, not silenced" >&2
  fi

  local rowfile publish_ok=1
  rowfile=$(mktemp 2> /dev/null) || {
    boucle_metrics_publish_event "$iid" false "git_append_failed"
    boucle_ci_warning "boucle metrics publish failed for issue #$iid (reason: git_append_failed) — the loop continues, the measurement does not"
    return 0
  }
  printf '%s\n' "$row" > "$rowfile"
  if boucle_metrics_git_append "$BOUCLE_METRICS_FILE" "$rowfile" \
    "metrics: issue #$iid ($terminal)"; then
    echo "[boucle:metrics] published issue #$iid ($terminal) to $BOUCLE_METRICS_BRANCH:$BOUCLE_METRICS_FILE" >&2
    boucle_metrics_publish_event "$iid" true "published"
  else
    publish_ok=0
    echo "[boucle:metrics] WARN: could not publish metrics for issue #$iid — the row is lost, the loop is not" >&2
    boucle_metrics_publish_event "$iid" false "git_append_failed" "${BOUCLE_METRICS_LAST_PUSH_ERROR:-}"
    boucle_ci_warning "boucle metrics publish failed for issue #$iid (reason: git_append_failed, push error: ${BOUCLE_METRICS_LAST_PUSH_ERROR:-unknown}) — the loop continues, the measurement does not"
  fi
  rm -f "$rowfile"
  # The event is now part of the raw health log; push it so the retro digest
  # can classify a blackout instead of only stating that one happened. When the
  # row append itself failed, do NOT retry the push: the CI variable above is
  # the durable sink for that case, and a broken push must not be attempted
  # twice at a terminal transition. Never blocks the loop either way.
  if [ "$publish_ok" = 1 ]; then
    boucle_metrics_sync_health "$iid" || true
  fi
  return 0
}

# boucle_metrics_heartbeat [source]
#
# Append ONE liveness row to <metrics branch>:<metrics file>, independent of any
# issue's terminal state.
#
# Why this exists: the publish path is fail-open by design — a metrics write
# must never be the thing that stops a loop from reaching done — and fail-open
# with no liveness signal makes a collector that was never wired, or whose
# pushes always fail, undetectable by any machine step. The retro digest can
# refuse to read an empty window as zero activity, but it cannot make the next
# window less blind. A heartbeat turns "the branch has not moved" into a fact
# somebody can check.
#
# The row carries event=heartbeat, a timestamp, the project and the stage that
# wrote it. It carries NO issue data: it is not a measurement, it is proof that
# the credential, the branch and the push path work. Readers that aggregate
# per-issue rows MUST ignore it (they select on `issue`), and the retro counts
# it separately so it can never mask a window with no issue rows.
#
# Called once per loop-run stage (bin/boucle-ci) when metrics are enabled.
# Fail-open: returns 0 always. A failed heartbeat is loud on stderr and, on
# GitHub Actions, as a run annotation — never silent, because the silent
# failure is the defect this exists to catch.
boucle_metrics_heartbeat() {
  local source="${1:-${BOUCLE_ROLE:-unknown}}"
  # Same "say so" contract as boucle_metrics_publish: a documented switch
  # nobody wired must not be quieter than a working one.
  if ! boucle_metrics_enabled; then
    echo "[boucle:metrics] disabled (BOUCLE_METRICS_ENABLED=${BOUCLE_METRICS_ENABLED:-}) — no heartbeat row written; health.jsonl is still written locally" >&2
    return 0
  fi
  command -v jq > /dev/null 2>&1 || {
    echo "[boucle:metrics] WARN: jq is not available — no heartbeat row written; the collector's liveness is unproven this run" >&2
    return 0
  }

  local row tmp
  row=$(jq -n -c \
    --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg project "${BOUCLE_PROJECT_ID:-}" \
    --arg source "$source" \
    '{schema: 1, timestamp: $ts, project: $project, event: "heartbeat", source: $source}' \
    2> /dev/null) || row=""
  if [ -z "$row" ] || [ "$row" = "null" ]; then
    echo "[boucle:metrics] WARN: could not build a heartbeat row — the loop continues, the liveness signal does not" >&2
    return 0
  fi

  tmp=$(mktemp 2> /dev/null) || {
    echo "[boucle:metrics] WARN: could not create a heartbeat file — the loop continues, the liveness signal does not" >&2
    return 0
  }
  printf '%s\n' "$row" > "$tmp"
  if boucle_metrics_git_append "$BOUCLE_METRICS_FILE" "$tmp" "metrics: heartbeat ($source)"; then
    echo "[boucle:metrics] heartbeat ($source) → $BOUCLE_METRICS_BRANCH:$BOUCLE_METRICS_FILE" >&2
  else
    echo "[boucle:metrics] WARN: heartbeat push failed — $BOUCLE_METRICS_BRANCH is not writable from this job (last push error: ${BOUCLE_METRICS_LAST_PUSH_ERROR:-unknown}; branch, credential or remote); the loop continues, the liveness signal does not" >&2
    boucle_ci_warning "boucle metrics heartbeat failed — the metrics branch is not writable from this job (branch=$BOUCLE_METRICS_BRANCH, source=$source, push error=${BOUCLE_METRICS_LAST_PUSH_ERROR:-unknown}). The loop continues; the measurement does not."
  fi
  rm -f "$tmp"
  return 0
}

# boucle_metrics_push_class <stderr-file>
#
# Prints the class of a `git push` failure read from its stderr. The class
# names what an operator can act on; git's own words stay in the log line.
#   credential_rejected            the forge refused the identity, or its
#                                  permission to push
#   push_rejected_non_fast_forward a lost push race or a stale base
#   push_declined_by_hook          a server-side rule (pre-receive, protected
#                                  branch, GitHub GH00x)
#   remote_unreachable             the remote could not be reached
#   push_rejected                  anything else
boucle_metrics_push_class() {
  local err="${1:-}"
  if [ -z "$err" ] || [ ! -s "$err" ]; then
    echo push_rejected
  elif grep -qiE 'authentication failed|access denied|returned error: 40[13]|403 forbidden|401 unauthorized|not allowed to push|permission denied|invalid credentials|bad credentials|requires authentication' "$err" 2> /dev/null; then
    echo credential_rejected
  elif grep -qiE 'non-fast-forward|fetch first|stale info' "$err" 2> /dev/null; then
    echo push_rejected_non_fast_forward
  elif grep -qiE 'pre-receive|post-receive|hook declined|remote rejected|GH00[0-9]|refusing to allow|protected branch' "$err" 2> /dev/null; then
    echo push_declined_by_hook
  elif grep -qiE 'could not resolve host|failed to connect|connection refused|connection reset|timed out|unable to access|git repository not found|not a git repository|no such host|network is unreachable|server certificate' "$err" 2> /dev/null; then
    echo remote_unreachable
  else
    echo push_rejected
  fi
}

# boucle_metrics_git_append <relpath> <src-file> <commit-msg>
#
# Append the lines of <src-file> to <relpath> on the metrics branch, skipping
# any line the branch already carries, and push. Returns 0 only when the data
# is on the branch (including "it was already there"); non-zero means it is
# not.
#
# Built on plumbing inside the EXISTING repository rather than a scratch
# clone, for one reason that cost a full loop to find: a `git init` in a temp
# directory inherits none of the checkout's credentials. On a CI runner the
# token lives in the working repo's `http.<host>.extraheader`, so a scratch
# repo's push is unauthenticated and fails — silently, when the caller has
# redirected stderr. Using the working repo's own remote means the push is
# authenticated exactly like every other push the job makes.
#
# hash-object / update-index / write-tree / commit-tree / push, with a
# private GIT_INDEX_FILE: HEAD, the index and the working tree are never
# touched, so this is safe to call from the middle of any role.
#
# The branch is shared by every issue in the project and two jobs can finish
# at the same moment. A push race loses data silently, so retry on rejection.
boucle_metrics_git_append() {
  local relpath="${1:-}" src="${2:-}" msg="${3:-metrics}"
  local branch="$BOUCLE_METRICS_BRANCH"
  [ -n "$relpath" ] || return 1
  git rev-parse --git-dir > /dev/null 2>&1 || return 1
  git remote get-url origin > /dev/null 2>&1 || return 1

  local tmp
  tmp=$(mktemp -d 2> /dev/null) || return 1
  if ! cat "$src" > "$tmp/payload" 2> /dev/null; then
    rm -rf "$tmp"
    return 1
  fi
  if [ ! -s "$tmp/payload" ]; then
    rm -rf "$tmp"
    return 0
  fi

  local attempt base existing fresh grc blob tree commit idx rc=1
  for attempt in 1 2 3; do
    base=""
    existing="$tmp/existing"
    : > "$existing"
    if git fetch -q --depth 1 origin "$branch" 2> /dev/null; then
      base=$(git rev-parse FETCH_HEAD 2> /dev/null || echo "")
      git cat-file -p "$base:$relpath" > "$existing" 2> /dev/null || : > "$existing"
    fi

    # Only the lines the branch does not already carry. Health lines are
    # pushed after every append, so each push re-offers everything written so
    # far; without this the raw log grows quadratically.
    fresh="$tmp/fresh"
    grc=0
    grep -F -x -v -f "$existing" "$tmp/payload" > "$fresh" 2> /dev/null || grc=$?
    # Exit 1 is "no fresh lines", a valid answer. Above 1 is grep itself
    # failing, and dropping the payload there would be silent data loss —
    # offer everything and let the next dedupe sort it out.
    if [ "$grc" -gt 1 ]; then
      cp "$tmp/payload" "$fresh" 2> /dev/null || break
    fi
    if [ ! -s "$fresh" ]; then
      rm -rf "$tmp"
      return 0
    fi
    cat "$existing" "$fresh" > "$tmp/merged" 2> /dev/null || break

    idx="$tmp/index"
    rm -f "$idx"
    if [ -n "$base" ]; then
      GIT_INDEX_FILE="$idx" git read-tree "$base" 2> /dev/null || rm -f "$idx"
    fi
    blob=$(git hash-object -w "$tmp/merged" 2> /dev/null) || break
    GIT_INDEX_FILE="$idx" git update-index --add \
      --cacheinfo "100644,$blob,$relpath" 2> /dev/null || break

    # First write ever: an ORPHAN commit, so the measurement log shares no
    # history with the consumer's code and can never enter it.
    if [ -z "$base" ]; then
      printf '%s\n' \
        "# boucle metrics" "" \
        "Append-only measurement log." "" \
        "- \`$BOUCLE_METRICS_FILE\` — one JSON object per finished issue, plus" \
        "  \`event=heartbeat\` liveness rows (no issue data) written by every" \
        "  loop run. Heartbeats prove the push path works; they are NOT" \
        "  measurements and MUST be ignored by per-issue aggregation." \
        "- \`$BOUCLE_METRICS_RAW_DIR/<issue>.jsonl\` — the raw per-run health" \
        "  lines that row was computed from, pushed as they are written so" \
        "  they outlive the ephemeral job that produced them." "" \
        "Read with \`bin/skills-stats\`. Safe to delete: it is measurement," \
        "never decision state." > "$tmp/readme" 2> /dev/null || true
      blob=$(git hash-object -w "$tmp/readme" 2> /dev/null) || true
      [ -n "$blob" ] && GIT_INDEX_FILE="$idx" git update-index --add \
        --cacheinfo "100644,$blob,README.md" 2> /dev/null || true
    fi

    tree=$(GIT_INDEX_FILE="$idx" git write-tree 2> /dev/null) || break
    [ -n "$tree" ] || break
    if [ -n "$base" ]; then
      commit=$(git -c "user.email=${BOUCLE_BOT_EMAIL:-boucle@localhost}" \
        -c "user.name=${BOUCLE_BOT_NAME:-boucle}" \
        commit-tree "$tree" -p "$base" -m "$msg" 2> /dev/null) || break
    else
      commit=$(git -c "user.email=${BOUCLE_BOT_EMAIL:-boucle@localhost}" \
        -c "user.name=${BOUCLE_BOT_NAME:-boucle}" \
        commit-tree "$tree" -m "$msg" 2> /dev/null) || break
    fi
    [ -n "$commit" ] || break

    local pusherr="$tmp/push.err" pclass pdetail tail=""
    : > "$pusherr"
    if git push -q origin "$commit:refs/heads/$branch" 2> "$pusherr"; then
      rc=0
      BOUCLE_METRICS_LAST_PUSH_ERROR=""
      break
    fi
    # Name the failure: without git's own words a refused job token and a lost
    # race read the same ("not writable"), and the operator has nothing to
    # act on (#434). The class rides on to the WARN lines and the health row.
    pclass=$(boucle_metrics_push_class "$pusherr" 2> /dev/null) || pclass="push_rejected"
    pdetail=$(head -n 2 "$pusherr" 2> /dev/null | tr '\n' '|' \
      | sed -E 's/\r//g; s#(://)[^/@ ]+@#\1[redacted]@#' | cut -c1-240)
    BOUCLE_METRICS_LAST_PUSH_ERROR="$pclass"
    [ "$attempt" -lt 3 ] && tail=" — refetching"
    echo "[boucle:metrics] push to $branch rejected (attempt $attempt, $pclass) — ${pdetail:-git said nothing on stderr}$tail" >&2
  done

  rm -rf "$tmp"
  return "$rc"
}

# boucle_metrics_sync_health <iid>
#
# Push the local health.jsonl for <iid> to <metrics branch>:<raw>/<iid>.jsonl.
# Called after every health append, so the measurement is durable from the
# moment it exists rather than at a terminal transition that runs in a
# different container.
#
# Fail-open — this is instrumentation, it must never break a loop — but NOT
# silent. The first version swallowed stderr, and when the push turned out to
# be unauthenticated there was nothing in any log to say so: the branch was
# simply never created, and the only symptom was a metric that did not exist.
# A failure that says nothing is the failure mode this whole measurement was
# built to catch.
boucle_metrics_sync_health() {
  local iid="${1:-}"
  [ -n "$iid" ] || return 0
  boucle_metrics_enabled || return 0
  # Opt out of the per-append push alone, keeping the summary row: a consumer
  # on a slow forge may not want a network round-trip per agent run.
  case "$(printf '%s' "${BOUCLE_METRICS_SYNC:-true}" | tr '[:upper:]' '[:lower:]')" in
    false | 0 | no | off) return 0 ;;
  esac
  local health="${BOUCLE_WORKSPACE:-.}/.boucle-state/${iid}/health.jsonl"
  [ -s "$health" ] || return 0
  if ! boucle_metrics_git_append "$BOUCLE_METRICS_RAW_DIR/${iid}.jsonl" "$health" \
    "metrics: raw health for issue #$iid"; then
    echo "[boucle:metrics] WARN: could not sync raw health for issue #$iid to $BOUCLE_METRICS_BRANCH — the loop is unaffected, the measurement is not durable for this run" >&2
  fi
  return 0
}

# boucle_metrics_hydrate_health <iid>
#
# Print the path to a health.jsonl for <iid>: the job-local file when it
# already carries run facts, otherwise the UNION of that file and the raw log
# on the metrics branch, exact-duplicate lines kept once. Prints nothing when
# neither exists — the callers already treat "no health" as "no row", which is
# the correct answer for an issue that never ran an agent.
#
# NOT local-first for a file WITHOUT run facts. A terminal job restores state
# only on a cache hit (actions/cache) and otherwise starts with an empty
# `.boucle-state/`; it then writes its own outcome line (e.g. e2e's
# `{"role":"e2e","outcome":"PASS"}`) and applies the terminal label. Reading
# that outcome-only file and stopping produced `terminal=done, runs=0` for
# issues the branch's raw log proved had run — the degenerate success row. An
# outcome-only local file never shadows the durable run log; the two are
# merged.
#
# A local file that DOES carry an `iteration` line is already a run log, and
# the job that holds it is the one writing it (the worker), so it is returned
# without a network round-trip. That keeps `boucle_metrics_row` offline and
# hermetic for the normal path, and avoids asking the remote on every row.
#
# Merge order is branch first, local-only lines appended, so in the case the
# merge exists for (the branch holds the facts, the local file holds the fresh
# outcome) the result stays chronological. `boucle_metrics_row` derives
# iterations with `max` and never first/last timestamps, so a local-only line
# carrying an older timestamp cannot change the run count; exact duplicates
# are counted once.
#
# Reads through the working repo's own remote, for the same credential reason
# boucle_metrics_git_append does: a scratch clone cannot authenticate against
# a private repository. Fail-open: when the branch cannot be read, the local
# file is returned exactly as before.
boucle_metrics_hydrate_health() {
  local iid="${1:-}"
  [ -n "$iid" ] || return 0
  local health="${BOUCLE_WORKSPACE:-.}/.boucle-state/${iid}/health.jsonl"
  local has_local=0 has_runs=0
  if [ -s "$health" ]; then
    has_local=1
    grep -q '"iteration"' "$health" 2> /dev/null && has_runs=1
  fi
  if [ "$has_runs" = 1 ]; then
    printf '%s\n' "$health"
    return 0
  fi

  # Branch unreadable for any reason (disabled, not a repo, no remote, fetch
  # failed): the local file is all there is. A caller with neither gets
  # nothing, as before.
  local branch_log=""
  if boucle_metrics_enabled \
    && git rev-parse --git-dir > /dev/null 2>&1 \
    && git remote get-url origin > /dev/null 2>&1; then
    local tmp
    tmp=$(mktemp -d 2> /dev/null) || tmp=""
    if [ -n "$tmp" ]; then
      branch_log="$tmp/branch.jsonl"
      if ! { git fetch -q --depth 1 origin "$BOUCLE_METRICS_BRANCH" 2> /dev/null \
        && git cat-file -p "FETCH_HEAD:$BOUCLE_METRICS_RAW_DIR/${iid}.jsonl" \
          > "$branch_log" 2> /dev/null \
        && [ -s "$branch_log" ]; }; then
        branch_log=""
      fi
      if [ -z "$branch_log" ]; then
        rm -rf "$tmp"
      fi
    fi
  fi

  if [ -z "$branch_log" ]; then
    [ "$has_local" = 1 ] && printf '%s\n' "$health"
    return 0
  fi
  if [ "$has_local" = 0 ]; then
    printf '%s\n' "$branch_log"
    return 0
  fi

  # Both sources: union, branch order preserved, local-only lines appended,
  # identical lines kept once. `!seen[$0]++` is an exact-line set, not a
  # regex, so JSON content cannot be misread as a pattern.
  local merged
  merged="$(dirname "$branch_log")/merged.jsonl"
  if command -v awk > /dev/null 2>&1 \
    && awk '!seen[$0]++' "$branch_log" "$health" > "$merged" 2> /dev/null \
    && [ -s "$merged" ]; then
    printf '%s\n' "$merged"
    return 0
  fi
  # awk missing or failed: never lose the run facts to a merge error — the
  # branch raw log alone is still a better answer than the outcome-only local
  # file this path exists to stop shadowing.
  printf '%s\n' "$branch_log"
  return 0
}

# boucle_metrics_liveness
#
# Print ONE JSON object describing the metrics collector's wiring and
# liveness. This is the machine-readable half of `bin/doctor`'s metrics check:
#
#   {"branch":"boucle/metrics","file":"metrics.jsonl",
#    "enabled":true|false, "remote_ok":true|false,
#    "branch_exists":true|false, "fetched":true|false,
#    "rows":N, "issue_rows":N, "heartbeats":N,
#    "last_ts":"<iso|empty>", "last_issue_ts":"<iso|empty>",
#    "last_retro_blackout":"<class|empty>", "last_retro_window":"<iso|empty>",
#    "last_retro_ts":"<iso|empty>", "retro_watch":"armed|expired|empty"}
#
# The states are deliberately distinct, because they have different fixes and
# conflating them makes the report useless:
#
#   enabled=false          the branch write is off by configuration — a loud
#                          pass, never a failure (the explicit opt-out works).
#   remote_ok=false        the remote could not be queried at all: credentials
#                          or network. Wiring is UNVERIFIABLE, not absent.
#   fetched=false,         the remote answered and the branch is not there:
#   branch_exists=false    the collector was never wired (or never pushed).
#   fetched=true, rows=0   the branch exists but carries no row at all.
#   issue_rows=0,          heartbeats prove the push path, but no ISSUE row
#   heartbeats>0           was ever published: the terminal hook is the
#                          missing half. Never reported as healthy.
#   last_retro_blackout=   a previous retro window already spent the
#   wired-mid-window       one-window grace. Zero issue rows now, with the
#                          terminal hook present at this engine tip, is a
#                          LIVE DEFECT — the doctor must fail, not keep
#                          warning, or the grace is unbounded. The field is
#                          the last NON-NULL class so a quiet window cannot
#                          reset the watch.
#   retro_watch=expired    a wired-mid-window grace was granted and a LATER
#                          blackout window was recorded (whether it
#                          re-escalated or, with an older digest, granted
#                          the grace again). The doctor fails on zero rows
#                          with the hook present. retro_watch=armed is the
#                          grace itself: the next blackout window has not
#                          been observed yet, so the doctor keeps warning.
#
# Read-only and fail-open: prints the zero-state JSON when it cannot measure.
# Returns 0 unless jq is missing (the caller then reports the check as
# unverifiable rather than inventing a state).
boucle_metrics_liveness() {
  local branch="${BOUCLE_METRICS_BRANCH:-boucle/metrics}"
  local file="${BOUCLE_METRICS_FILE:-metrics.jsonl}"
  local retro_file="${BOUCLE_RETRO_FILE:-retros.jsonl}"
  local enabled=false remote_ok=false branch_exists=false fetched=false
  local tmp="" retro_tmp=""
  # An `if`, not `cmd && assignment`: the bare short-circuit returns 1 when
  # metrics are disabled, and every caller runs under `set -e`.
  if boucle_metrics_enabled; then
    enabled=true
  fi
  command -v jq > /dev/null 2>&1 || return 1

  tmp=$(mktemp 2> /dev/null) || tmp=""
  retro_tmp=$(mktemp 2> /dev/null) || retro_tmp=""
  if [ "$enabled" = true ] && [ -n "$tmp" ] \
    && git rev-parse --git-dir > /dev/null 2>&1 \
    && git remote get-url origin > /dev/null 2>&1; then
    if git fetch -q --depth 1 origin "$branch" 2> /dev/null; then
      fetched=true
      branch_exists=true
      remote_ok=true
      git cat-file -p "FETCH_HEAD:$file" > "$tmp" 2> /dev/null || : > "$tmp"
      if [ -n "$retro_tmp" ]; then
        git cat-file -p "FETCH_HEAD:$retro_file" > "$retro_tmp" 2> /dev/null || : > "$retro_tmp"
      fi
    elif git ls-remote --heads origin "$branch" > /dev/null 2>&1; then
      # The remote answered: the branch is genuinely absent. If ls-remote
      # itself fails, the remote is unreachable and absence cannot be claimed.
      remote_ok=true
    fi
  fi

  local stats slurp="${tmp:-/dev/null}" retro_slurp="${retro_tmp:-/dev/null}"
  stats=$(jq -n -c \
    --arg branch "$branch" \
    --arg file "$file" \
    --argjson enabled "$enabled" \
    --argjson remote_ok "$remote_ok" \
    --argjson branch_exists "$branch_exists" \
    --argjson fetched "$fetched" \
    --slurpfile m "$slurp" '
    ($m | map(select(type == "object"))) as $rows
    | ($rows | map(select(.issue != null and .issue != ""))) as $issues
    | ($rows | map(select(.event == "heartbeat"))) as $hb
    | {
        branch: $branch,
        file: $file,
        enabled: $enabled,
        remote_ok: $remote_ok,
        branch_exists: $branch_exists,
        fetched: $fetched,
        rows: ($rows | length),
        issue_rows: ($issues | length),
        heartbeats: ($hb | length),
        last_ts: ([$rows[] | .timestamp // empty] | max // ""),
        last_issue_ts: ([$issues[] | .timestamp // empty] | max // "")
      }' 2> /dev/null) || stats=""
  # Read retros.jsonl separately so one malformed line cannot affect the
  # metrics counts, and take the last NON-NULL blackout: a quiet window writes
  # blackout=null and must not reset the bounded watch.
  if [ -n "$stats" ] && [ -s "$retro_slurp" ]; then
    local retro_state
    retro_state=$(jq -R -s -c '
      split("\n") | map(fromjson? // empty) | map(select(type == "object")) as $records
      | ($records | map(select((.blackout // "") != ""))) as $blackouts
      | ($blackouts | last // {}) as $b
      | (reduce $records[] as $rec
          ({armed: false, expired: false};
           if .armed and (($rec.blackout // "") != "") then
             .expired = true
           elif (($rec.blackout // "") == "wired-mid-window") then
             .armed = true
           else . end)) as $watch
      | {last_retro_blackout: ($b.blackout // ""),
         last_retro_window: ($b.window // ""),
         last_retro_ts: ($b.timestamp // ""),
         retro_watch: (if $watch.expired then "expired" elif $watch.armed then "armed" else "" end)}' \
      "$retro_slurp" 2> /dev/null || echo "")
    if [ -n "$retro_state" ]; then
      stats=$(printf '%s' "$stats" | jq -c --argjson r "$retro_state" '. + $r' 2> /dev/null || printf '%s' "$stats")
    fi
  fi
  [ -z "$tmp" ] || rm -f "$tmp"
  [ -z "$retro_tmp" ] || rm -f "$retro_tmp"
  [ -n "$stats" ] || return 1
  printf '%s\n' "$stats"
  return 0
}

# Structured escalation diagnostic (#52). Reads health.jsonl + cost.json
# and returns a markdown diagnostic body on stdout: failure class, evidence,
# recommended next action. Consumer-facing only — never posts upstream (#54).
#
# Failure classes: provider/quota, build-fail, no-changes, rebase-conflict,
# not-mergeable, gate-failure, gate-timeout, gate-unavailable, spec-ambiguity,
# engine-defect, infra, unknown.
boucle_escalation_diagnostic() {
  local iid="$1" trigger="$2"
  local health_file="${BOUCLE_WORKSPACE:-.}/.boucle-state/${iid}/health.jsonl"
  local cost_file="${BOUCLE_WORKSPACE:-.}/.boucle-state/${iid}/cost.json"
  local class="unknown" evidence="" action="Inspect the agent transcript (link below) and the health record."
  # Which side failed. The harness stopping a run is not the model failing the
  # task, and the two call for different actions: raise a cap or fix the
  # engine, versus re-spec or split the issue. `unknown` stays unknown —
  # guessing a side would be worse than not labelling one.
  local side="unknown"

  # Count outcomes by role from health.jsonl
  local worker_runs worker_no_changes worker_build_fails reviewer_fails
  worker_runs=$(grep -c '"role":"worker"' "$health_file" 2> /dev/null || echo 0)
  worker_no_changes=$(grep -c '"outcome":"no-changes"' "$health_file" 2> /dev/null || echo 0)
  worker_build_fails=$(grep -c '"outcome":"build-fail"' "$health_file" 2> /dev/null || echo 0)
  reviewer_fails=$(grep -c '"outcome":"FAIL"' "$health_file" 2> /dev/null || echo 0)
  # Gate rows are written by the reviewer stage (role "gate"): one per run of
  # BOUCLE_GATE_COMMAND. A block is any outcome that is not a pass.
  local gate_blocks
  # `|| true`, not `|| echo 0`: grep -c already prints 0 on a file with no
  # match, and a second 0 would turn the arithmetic below into a syntax error.
  gate_blocks=$(grep -c '"role":"gate"' "$health_file" 2> /dev/null || true)
  gate_blocks=$((${gate_blocks:-0} - $(grep -c '"role":"gate","outcome":"pass"' "$health_file" 2> /dev/null || true)))

  # Classify based on the trigger + the health record
  case "$trigger" in
    no-changes)
      class="step-budget-exhaustion"
      # Harness-side: the cap stopped the run, the task was never failed.
      side="harness"
      evidence="$worker_no_changes worker iteration(s) produced no code changes."
      action="The agent exhausted its step budget before committing. Check the transcript for where it spent its steps. If the issue is too large for one iteration, consider splitting it (boucle supports parent-child splits). Re-queue with \`boucle:todo\` to retry."
      ;;
    build-fail)
      class="build-failure"
      side="model"
      evidence="$worker_build_fails worker iteration(s) failed the build."
      action="The worker shipped code that does not build. Check the build error in the $mr_term discussion. If the build command is wrong, verify \`BOUCLE_BUILD_CMD\` in the consumer CI variables."
      ;;
    rebase-conflict)
      class="rebase-conflict"
      side="harness"
      evidence="Worker could not rebase onto $BOUCLE_DEFAULT_BRANCH (master keeps advancing)."
      action="Master advanced faster than the worker could land the branch. Re-queue with \`boucle:todo\` to retry on a fresh base, or rebase the branch manually."
      ;;
    not-mergeable)
      class="not-mergeable"
      side="harness"
      evidence="$mr_term is not mergeable after rebase."
      action="Check the $mr_term conflict status. The merger already attempted a rebase. Resolve the conflict manually on the branch, or re-queue with \`boucle:todo\` for a fresh worker run."
      ;;
    gate-fail)
      class="gate-failure"
      side="model"
      evidence="$gate_blocks blocked iteration(s): \`BOUCLE_GATE_COMMAND\` did not exit 0. No reviewer ran — a deterministic check decided."
      action="The worker could not make \`BOUCLE_GATE_COMMAND\` pass within the iteration cap. Read the gate output in the issue notes (the \`<!-- boucle:gate -->\` notes). If the command itself is wrong, fix the consumer CI variable; otherwise fix the code on the branch and re-queue with \`boucle:todo\`."
      ;;
    gate-timeout)
      class="gate-timeout"
      side="unknown"
      evidence="$gate_blocks blocked iteration(s): \`BOUCLE_GATE_COMMAND\` exceeded \`BOUCLE_GATE_COMMAND_TIMEOUT\` (${BOUCLE_GATE_COMMAND_TIMEOUT:-900}s). No reviewer ran."
      action="A gate that never finishes has decided nothing. Check whether the command hangs (an open server, a waiting prompt) or is simply slower than the timeout; raise \`BOUCLE_GATE_COMMAND_TIMEOUT\` only in the second case, then re-queue with \`boucle:todo\`."
      ;;
    gate-unavailable)
      class="gate-unavailable"
      side="harness"
      evidence="The reviewer job could not run \`BOUCLE_GATE_COMMAND\`: the MR head could not be checked out, or the command was not found (exit 127). No reviewer ran."
      action="Check the job log — runner/repository access for the MR head, or the command's binary and dependencies. Then re-queue with \`boucle:todo\`."
      ;;
    exit-4)
      class="provider/quota"
      side="harness"
      evidence="Worker exited 4 (model/API failure — provider down or quota exhausted)."
      action="Check the model provider status and remaining credits/quota. If the provider is down, set \`BOUCLE_FALLBACK_PROVIDER\` to retry on a secondary. Once available, re-queue with \`boucle:todo\`."
      ;;
    *)
      class="unknown"
      evidence="Trigger: $trigger. $worker_runs worker run(s), $reviewer_fails reviewer FAIL(s)."
      action="Inspect the agent transcript (link below) and the health record. If this looks like an engine defect, report it per the upstream workflow."
      ;;
  esac

  # Cost summary if available
  local cost_summary=""
  if [ -f "$cost_file" ]; then
    cost_summary=$(boucle_cost_summary "$iid" 2> /dev/null || echo "")
  fi

  echo "<!-- boucle:diagnostic v=1 iid=$iid class=$class side=$side trigger=$trigger -->"
  echo "## 🔍 Diagnostic — issue #$iid"
  echo ""
  echo "**Failure class:** \`$class\` (**$side**-side)"
  echo ""
  case "$side" in
    harness) echo "> The harness stopped this run; the task itself was never failed. Raise the cap, fix the environment, or report the engine defect upstream — do not re-spec the issue." ;;
    model) echo "> The agent reached the task and did not deliver. The issue or the acceptance criteria are the place to act, not the engine." ;;
    *) echo "> Side undetermined — the health record does not say whether the harness or the agent stopped this run." ;;
  esac
  echo ""
  echo "**Evidence:** $evidence"
  echo ""
  echo "**Recommended action:**"
  echo ""
  echo "$action"
  echo ""
  if [ -n "$cost_summary" ]; then
    echo "$cost_summary"
    echo ""
  fi
  echo "---"
  echo "*Diagnostic posted by boucle (doctor — #52).*"

  # ── Interactive takeover instructions (#54 item 2) ───────────────────
  # When a worker session was captured (bin/jc writes .boucle-state/<iid>/session-id
  # + session/), append the exact resume command so the human can take over
  # interactively with full history. Rides on every escalation automatically —
  # no extra note per run. Fail-open: no session → no instructions (the existing
  # `boucle restart` is the durable fallback).
  local session_id_file="${BOUCLE_WORKSPACE:-.}/.boucle-state/${iid}/session-id"
  local session_dir="${BOUCLE_WORKSPACE:-.}/.boucle-state/${iid}/session"
  if [ -f "$session_id_file" ] && [ -r "$session_id_file" ]; then
    local sid
    sid=$(cat "$session_id_file" 2> /dev/null) || sid=""
    if [ -n "$sid" ]; then
      echo ""
      echo "### 🎯 Interactive takeover (optional)"
      echo ""
      echo "A jcode session was captured for this worker run. Resume it locally to steer the agent with full history:"
      echo ""
      echo '```sh'
      echo "# 1. Download the session artifact from this CI run (boucle-agent-log-worker-*)"
      echo "#    and extract .boucle-state/$iid/session/ to your repo root."
      echo "# 2. Restore the session into your local jcode:"
      echo "mkdir -p ~/.jcode/sessions"
      echo "cp .boucle-state/$iid/session/session.json ~/.jcode/sessions/${sid}.json"
      echo "cp .boucle-state/$iid/session/session.journal.jsonl ~/.jcode/sessions/${sid}.journal.jsonl"
      echo "# 3. Resume (TUI — interactive) or re-run headless with a new instruction:"
      echo "jcode --resume $sid"
      echo "#   jcode run --resume $sid \"<your instruction>\"   # headless"
      echo '```'
      echo ""
      echo "Then commit, push, and run \`boucle resume $iid\` to hand back to the loop."
      echo "If the session is unavailable (ephemeral runner, cleaned ~/.jcode), use \`boucle restart $iid\` for a fresh run from state.md."
    fi
  fi
}

# ── Outbound notification (send-only) ───────────────────────────────────

# boucle_notify <iid> <new_label>
#
# The loop is asynchronous by design: the human is not meant to watch it.
# But the forge's own email notifications are indistinguishable from any
# other repository activity, so the two moments that actually need a human —
# the spec gate and the MR gate — arrive with the same weight as a label
# tweak. This pushes those, and escalations, to one webhook.
#
# SEND-ONLY on purpose. CONTEXT.md §7 forbids a new frontend, a server, or a
# machine to keep running: boucle POSTs, nothing listens. The reply path
# stays the forge comment, which the loop already reads.
#
# Silent by default (BOUCLE_NOTIFY_URL unset) and fail-open always: a dead
# webhook logs a warning and returns 0. Same rule as auto-update — a
# notification failure must never block the loop.
boucle_notify() {
  local iid="$1" label="$2"
  local hook="${BOUCLE_NOTIFY_URL:-}"
  [ -n "$hook" ] || return 0

  # Only the transitions a human has to act on. Notifying every state change
  # would get the channel muted within a day, which is worse than silence.
  #
  # The MR/PR wording comes from the forge layer (forge_mr_term is the
  # single source of truth for it). Resolve it ONCE, BEFORE the case below
  # uses it: `waiting` expands $mr_term, and a definition placed after the
  # case is an unbound variable under `set -u` on the approval path. Guarded
  # because notify is fail-open by contract — an unguarded call exits 127
  # under `set -e` whenever lib/boucle.sh is sourced without the forge
  # backend, killing the notification before it can even warn. Same
  # defensive shape as the forge_issue_get guard below.
  local mr_term="MR"
  command -v forge_mr_term > /dev/null 2>&1 && mr_term=$(forge_mr_term)

  local event waiting
  case "$label" in
    boucle:spec-review)
      event="spec-review"
      waiting="Approve the spec (👍) or comment to amend it."
      ;;
    boucle:approval)
      event="approval"
      waiting="Review and approve the $mr_term (👍) or comment on it."
      ;;
    boucle:human)
      event="human"
      waiting="The loop escalated — it needs you to unblock it."
      ;;
    boucle:blocked)
      event="blocked"
      waiting="Blocked on a dependency or a decision."
      ;;
    *) return 0 ;;
  esac

  local events="${BOUCLE_NOTIFY_EVENTS:-spec-review,approval,human,blocked}"
  echo "$events" | tr ',' '\n' | grep -qx "$event" || return 0

  # The whole point of a quiet window is not being contacted during it.
  # bin/dnd exits 0 inside the window and handles BOUCLE_DND_ENABLED itself.
  if [ -x "${BOUCLE_HOME:-}/bin/dnd" ] && "${BOUCLE_HOME}/bin/dnd" > /dev/null 2>&1; then
    echo "[boucle:notify] suppressed ($event, #$iid) — inside the DND window" >&2
    return 0
  fi

  # Title and URL are best-effort: a notification naming only the issue
  # number still beats no notification.
  local meta="" title="" issue_url=""
  if command -v forge_issue_get > /dev/null 2>&1; then
    meta=$(forge_issue_get "$iid" 2> /dev/null || echo "")
  fi
  if [ -n "$meta" ]; then
    title=$(echo "$meta" | jq -r '.title // ""' 2> /dev/null || echo "")
    issue_url=$(echo "$meta" | jq -r '.web_url // .html_url // ""' 2> /dev/null || echo "")
  fi

  local text="➰ boucle — ${event}
#${iid} ${title:-(title unavailable)}
${waiting}"
  [ -n "$issue_url" ] && text="${text}
${issue_url}"

  local body content_type="application/json"
  case "${BOUCLE_NOTIFY_FORMAT:-slack}" in
    # Slack incoming webhooks; Discord accepts the same shape on a /slack
    # endpoint. Telegram's sendMessage takes chat_id in the URL query.
    slack | telegram)
      body=$(jq -n --arg t "$text" '{text: $t}')
      ;;
    ntfy)
      body="$text"
      content_type="text/plain"
      ;;
    raw)
      body=$(jq -n \
        --arg e "$event" --arg i "$iid" --arg ti "$title" \
        --arg u "$issue_url" --arg w "$waiting" \
        '{event: $e, issue: $i, title: $ti, url: $u, waiting_for: $w}')
      ;;
    *)
      echo "WARN: unknown BOUCLE_NOTIFY_FORMAT='${BOUCLE_NOTIFY_FORMAT}' — using slack." >&2
      body=$(jq -n --arg t "$text" '{text: $t}')
      ;;
  esac

  if ! curl -fsS --max-time 10 -X POST \
    -H "Content-Type: $content_type" \
    --data-binary "$body" "$hook" > /dev/null 2>&1; then
    echo "WARN: [boucle:notify] webhook POST failed ($event, #$iid) — continuing. A dead webhook must never block the loop." >&2
  fi
  return 0
}

# ── Label management ────────────────────────────────────────────────────

# boucle_mono_user
#
# True when a single account owns both the issues and the loop, i.e. there
# is no separate bot identity. Set by bin/setup --mono-user.
#
# "false" is treated as unset so the variable can be pinned off explicitly
# without having to unset it — CI variable UIs make deletion awkward.
boucle_mono_user() {
  [ -n "${BOUCLE_MONO_USER:-}" ] && [ "${BOUCLE_MONO_USER}" != "false" ]
}

# boucle_branch_name <iid>
#
# Deterministic readable worker branch name: boucle/<iid>-<slug>. The slug is
# derived from the issue title (ASCII only, lowercase, kebab-case, max 40
# chars, truncated at a word boundary when possible). The <iid> prefix keeps
# the protocol identifier stable for lookups — forge_mr_lookup_by_branch
# prefix-matches on boucle/<iid>, so a title edit that changes the slug does
# not break the lookup. Falls back to the legacy boucle/<iid> when the title
# is empty, the fetch fails, or the title has no ASCII letters. MUST be
# deterministic: same issue → same branch name across iterations — and across
# runners, whatever locale the runner/image exports (see the fold below).
boucle_branch_name() {
  local iid="$1"
  local title slug cut
  title=$(forge_issue_get "$iid" 2> /dev/null | jq -r '.title // empty' 2> /dev/null || echo "")
  if [ -z "$title" ]; then
    echo "boucle/$iid"
    return 0
  fi
  # Locale-independent, ASCII-only slug. The pipeline runs under LC_ALL=C so
  # tr/sed always see the same BYTES: under a UTF-8 locale `é` is one
  # multi-byte character that the negated class below leaves in place, under
  # C it is two bytes collapsed to '-' — the same title then produced two
  # branch names on two runners (consumer incident: `boucle/432-réponses-…`
  # and `boucle/432-r-ponses-…`), i.e. a second branch and a second open MR
  # for one issue.
  #
  # Accented Latin letters are folded to their ASCII base BEFORE the
  # non-alnum collapse: an accent must read as its letter, not as a word
  # break (é→e, à→a, ç→c, ñ→n, ô→o, ù→u, î→i, œ→oe, æ→ae, ß→ss, upper-case
  # equivalents included). Plain ASCII titles are untouched. A title with no
  # transliterable letter (CJK, Arabic, …) collapses to the bare protocol
  # key instead of a slug made of dashes.
  #
  # bash + tr/sed only: this function is sourced by minimal CI shells where
  # iconv/perl/python are not guaranteed. Each accented letter is spelled out
  # as a full byte SEQUENCE — never inside a bracket expression, which under
  # LC_ALL=C would degrade into a set of single bytes and corrupt unrelated
  # characters sharing a leading byte.
  slug=$(
    export LC_ALL=C
    printf '%s' "$title" \
      | sed -e '
        s/à/a/g; s/á/a/g; s/â/a/g; s/ã/a/g; s/ä/a/g; s/å/a/g;
        s/À/a/g; s/Á/a/g; s/Â/a/g; s/Ã/a/g; s/Ä/a/g; s/Å/a/g;
        s/æ/ae/g; s/Æ/ae/g;
        s/ç/c/g; s/Ç/c/g;
        s/è/e/g; s/é/e/g; s/ê/e/g; s/ë/e/g;
        s/È/e/g; s/É/e/g; s/Ê/e/g; s/Ë/e/g;
        s/ì/i/g; s/í/i/g; s/î/i/g; s/ï/i/g;
        s/Ì/i/g; s/Í/i/g; s/Î/i/g; s/Ï/i/g;
        s/ñ/n/g; s/Ñ/n/g;
        s/ò/o/g; s/ó/o/g; s/ô/o/g; s/õ/o/g; s/ö/o/g; s/ø/o/g;
        s/Ò/o/g; s/Ó/o/g; s/Ô/o/g; s/Õ/o/g; s/Ö/o/g; s/Ø/o/g;
        s/œ/oe/g; s/Œ/oe/g;
        s/ß/ss/g;
        s/ù/u/g; s/ú/u/g; s/û/u/g; s/ü/u/g;
        s/Ù/u/g; s/Ú/u/g; s/Û/u/g; s/Ü/u/g;
        s/ý/y/g; s/ÿ/y/g; s/Ý/y/g; s/Ÿ/y/g' \
      | tr '[:upper:]' '[:lower:]' \
      | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//'
  )
  # Truncate to 40 chars at a word boundary if possible.
  if [ "${#slug}" -gt 40 ]; then
    cut="${slug:0:40}"
    # Trim back to the last '-' (word boundary) if one exists within the cut.
    cut="${cut%-*}"
    [ -n "$cut" ] && slug="$cut"
  fi
  if [ -z "$slug" ]; then
    echo "boucle/$iid"
    return 0
  fi
  echo "boucle/$iid-$slug"
}

# ── Pickup acknowledgement ──────────────────────────────────────────────

# BOUCLE_ACK_EMOJI — the canonical reaction boucle awards to an issue the
# moment a role takes charge of it. "eyes" (👀) reads the same on every
# forge: seen, picked up, being worked on. It is deliberately OUTSIDE the
# spec-approval set (thumbsup/heart/rocket/tada) so acknowledging an issue
# can never be mistaken for approving its spec.
#
# dispatch mirrors this name in its anti-loop guard (the award fires an
# emoji webhook of its own) — keep the two in sync.
BOUCLE_ACK_EMOJI="eyes"

# ack_issue_taken <iid>
#
# Award 👀 on the issue so the human sees, without opening it, that the
# loop has picked their issue up. The first visible sign of life otherwise
# is the triage comment, minutes later, once the agent has run.
#
# Idempotent by construction: re-awarding an existing reaction is rejected
# by both forges (and swallowed by the best-effort forge_* contract), so a
# re-triage adds nothing and — crucially — fires no second webhook.
# Never blocks the loop: a failed award is cosmetic, the work proceeds.
ack_issue_taken() {
  local iid="$1"
  [ -n "$iid" ] || return 0
  command -v forge_issue_add_reaction > /dev/null 2>&1 || return 0
  forge_issue_add_reaction "$iid" "$BOUCLE_ACK_EMOJI" 2> /dev/null || true
}

# set_boucle_label <iid> <new_detail_label> <gross_status_label>
#
# Preserve non-boucle: labels, strip old boucle: detail + boucle::status::*
# labels, then write <new> + <gross>. Idempotent: skips the PUT when every
# label in "$new,$gross" is already on the issue (delegated to
# forge_issue_labels_set which handles forge-specific no-op avoidance,
# e.g. GitLab records a Resource Label Event on every PUT).
#
# Side effect: reassigns the issue.
#   - boucle::status::bot  → assign to the bot (BOUCLE_BOT_ID, best-effort).
#   - boucle::status::human → assign to the human reporter (walks up the
#     parent chain via resolve_reporter_id to skip bot-authored sub-issues).
#
# In mono-user mode <gross> is not written at all and neither reassignment
# runs: "whose side is this on?" has no answer when there is one actor, and
# re-assigning the sole human to their own issue emits nothing anyway.
set_boucle_label() {
  local iid="$1" new="$2" gross="$3"
  local current_all current_non_boucle
  current_all=$(forge_issue_labels_get "$iid")
  # Preserve non-boucle: labels
  current_non_boucle=$(echo "$current_all" | tr ',' '\n' | grep -v '^boucle:' | tr '\n' ',' | sed 's/,$//')
  # Preserve non-boucle: labels AND boucle: context tags. Context tags are
  # boucle:-prefixed labels that are NOT states — they survive transitions.
  # Known context tags:
  #   - boucle:recurring — recurring-theme flag (non-blocking, context only)
  local context_tags
  context_tags=$(echo "$current_all" | tr ',' '\n' \
    | grep -E '^boucle:recurring$' | tr '\n' ',' | sed 's/,$//')
  local preserved=""
  [ -n "$current_non_boucle" ] && preserved="${current_non_boucle}"
  [ -n "$context_tags" ] && preserved="${preserved:+$preserved,}$context_tags"
  # The gross axis answers "whose side is this on?", which has no meaning
  # when there is only one actor. In mono-user mode we write the detail
  # axis alone; the idempotence checks that test the pair collapse to it.
  local merged
  if boucle_mono_user; then
    merged="${preserved:+$preserved,}$new"
  else
    merged="${preserved:+$preserved,}$new,$gross"
  fi
  # Who the issue moves to. Resolved BEFORE the label write so the backend
  # can send labels and assignee in one request (#375): the second request
  # used to be a second issue update, hence a second webhook for the router
  # to discard.
  local assign_target=""
  if ! boucle_mono_user; then
    if [ "$gross" = "boucle::status::bot" ] && [ -n "${BOUCLE_BOT_ID:-}" ]; then
      assign_target="$BOUCLE_BOT_ID"
    elif [ "$gross" = "boucle::status::human" ]; then
      # The human reporter (the parent chain is walked, so a bot-authored
      # sub-issue is assigned to its parent's author).
      local human_id
      human_id=$(resolve_reporter_id "$iid" 2> /dev/null)
      if [ -n "$human_id" ] && [ "$human_id" != "null" ] && [ "$human_id" != "${BOUCLE_BOT_ID:-}" ]; then
        assign_target="$human_id"
      fi
    fi
  fi
  forge_issue_labels_set "$iid" "$merged" "$assign_target"
  # Notify on the TRANSITION, never on the state. The doctor sweep re-applies
  # labels that are already set (CONTEXT.md §8: the forge records an event on
  # every PUT), so notifying on presence would re-fire on every sweep and get
  # the channel muted. Hooked here rather than at the ~19 call sites so future
  # transitions are covered by construction. Fail-open: never blocks the loop.
  if ! echo "$current_all" | tr ',' '\n' | grep -qx "$new"; then
    boucle_notify "$iid" "$new" || true
    # Refresh the status board on the TRANSITION, never on the state.
    # Same guard as the notification above: only when the label actually
    # changed, so a comment or an edit (no label change) does not trigger
    # a board refresh. The doctor sweep is the backstop that catches any
    # refresh that failed silently (API hiccup, race). Fail-open: never
    # blocks the loop. See LESSONS.yml lesson #97.
    boucle_board_upsert || true
    # Publish the per-issue measurement row on the TERMINAL transition —
    # the same "hook here, not at the ~19 call sites" reasoning as the two
    # calls above. done and human are the only two states an issue does not
    # leave, so this fires exactly once per issue and only when the loop has
    # finished with it (iterations and human touches are final by then).
    # Fail-open: a metrics write must never be what stops an issue reaching
    # done. See docs/skills-audit.md §03.
    case "$new" in
      boucle:done) boucle_metrics_publish "$iid" "done" || true ;;
      boucle:human) boucle_metrics_publish "$iid" "human" || true ;;
    esac
  fi
}

# ── Issue / hierarchy helpers ───────────────────────────────────────────

# _resolve_reporter_walk <iid>
#
# Walk up the parent-issue chain until we find a non-bot author.
# Prints `reporter_id<TAB>author_username` for the resolved human reporter.
# Bot-authored sub-issues (created by up-bot) are skipped by matching
# BOUCLE_BOT_USERNAME (default "up-bot"). Max depth 10 to prevent loops.
# E2E-fail follow-ups (bot-authored, no parent section) are followed via
# their qualified origin marker (`<!-- boucle:e2e-origin v=1 iid=N -->`)
# so the original human reporter is found — otherwise the reviewer assigns
# the MR to the bot instead of the human.
# On a forge_issue_get failure, prints nothing (empty output).
_resolve_reporter_walk() {
  local iid="$1" data parent_iid parent_data reporter_id author_username
  local bot_user="${BOUCLE_BOT_USERNAME:-up-bot}"
  local depth=0 max_depth=10
  data=$(forge_issue_get "$iid") || {
    echo ""
    return
  }
  reporter_id=$(printf '%s' "$data" | jq -r '.author.id // empty')
  author_username=$(printf '%s' "$data" | jq -r '.author.username // empty')
  # Walk up the parent chain until we find a non-bot author.
  while [ "$author_username" = "$bot_user" ] && [ "$depth" -lt "$max_depth" ]; do
    parent_iid=$(printf '%s' "$data" | jq -r '.description // empty' | awk '/^## Parent issue[[:space:]]*$/{f=1;next}/^## /{f=0}f' | grep -oE '#[0-9]+' | head -1 | tr -d '#')
    # E2E-fail follow-ups are bot-authored with NO parent section; their
    # qualified origin marker carries the ORIGINAL issue's IID. Walk from
    # there so the MR is assigned to the human reporter, not the bot
    # (consumer regression: MR assigned to up-bot after reviewer PASS).
    if [ -z "$parent_iid" ]; then
      parent_iid=$(printf '%s' "$data" | jq -r '.description // empty' | sed -nE 's/.*<!-- boucle:e2e-origin v=1 iid=([0-9]+) -->.*/\1/p' | head -1)
    fi
    # Legacy E2E-fail follow-ups (created before the origin marker existed)
    # still carry the prose line "E2E verification failed for issue #N."
    # — parse it as a last-resort fallback so pre-marker issues also reach
    # their human reporter.
    if [ -z "$parent_iid" ]; then
      parent_iid=$(printf '%s' "$data" | jq -r '.description // empty' | sed -nE 's/.*issue #([0-9]+)\.$/\1/p' | head -1)
    fi
    [ -z "$parent_iid" ] && break
    parent_data=$(forge_issue_get "$parent_iid") || break
    reporter_id=$(printf '%s' "$parent_data" | jq -r '.author.id // empty')
    author_username=$(printf '%s' "$parent_data" | jq -r '.author.username // empty')
    data="$parent_data"
    depth=$((depth + 1))
  done
  printf '%s\t%s\n' "$reporter_id" "$author_username"
}

# resolve_reporter_id <iid>
#
# Walk up the parent-issue chain until we find a non-bot author.
# Returns the forge-appropriate assignment identifier for the original
# human reporter (empty on failure). Used by set_boucle_label and the
# triage/reviewer stages to assign issues/MRs back to the human.
#
# The identifier follows the same convention as BOUCLE_BOT_ID
# (bin/forge/common.sh): numeric on GitLab (assignee_ids[]), login on
# GitHub (assignees[]). GitHub's assignees[] REJECTS numeric user IDs —
# it silently no-ops, so the MR/issue is never assigned. Returning the
# login on GitHub keeps the sole consumers (forge_issue_assign /
# forge_mr_assign) fed with a value the forge actually accepts.
resolve_reporter_id() {
  local field=1
  if [ "${BOUCLE_FORGE:-}" = "github" ]; then
    field=2
  fi
  _resolve_reporter_walk "$1" | cut -f"$field"
}

# resolve_reporter_username <iid>
#
# Walk up the parent-issue chain until we find a non-bot author.
# Returns the forge username of the original human reporter (empty if
# unresolvable). Used by the allow-list gate (check_allow_list_gate) in
# the dispatch and doctor stages to decide whether an issue's author is
# in BOUCLE_ALLOWED_USERS.
resolve_reporter_username() {
  _resolve_reporter_walk "$1" | cut -f2
}

# check_allow_list_gate <iid>
#
# Safety net: only issues whose resolved human reporter is in
# BOUCLE_ALLOWED_USERS are accepted. Fail-open when the variable is
# unset/empty (legacy consumers — the net is seeded at install by
# bin/setup). The reporter is resolved through the parent chain
# (bot-authored sub-issues resolve to their parent's author), same
# semantics as resolve_reporter_id. On rejection: post an explanatory
# note; the caller must NOT trigger any role (the anti-accumulation
# EXIT trap turns the no-op exit into a visible pipeline failure).
# Returns 0 = allowed (or variable unset), 1 = rejected.
#
# Lives in lib/boucle.sh (not lib/boucle-ci/dispatch.sh) so it is
# available to BOTH the extracted lib path (bin/boucle-ci, which sources
# lib/boucle-ci.sh → all lib/boucle-ci/*.sh) AND the inline .gitlab-ci.yml
# jobs (which source only lib/boucle.sh). One definition, every caller.
check_allow_list_gate() {
  local iid="$1"
  local allowed_str needle username u
  allowed_str="$(printf '%s' "${BOUCLE_ALLOWED_USERS:-}" | tr -d '[:space:]')"
  [ -n "$allowed_str" ] || return 0
  username=$(resolve_reporter_username "$iid" 2> /dev/null || true)
  if [ -z "$username" ]; then
    echo "allow-list: cannot resolve the human reporter for #$iid — failing OPEN (transient/legacy)"
    return 0
  fi
  needle=$(printf '%s' "$username" | tr '[:upper:]' '[:lower:]')
  # Iterate over each comma-separated username. A `for` loop with IFS=','
  # (rather than `while read`) keeps `return` in the current shell so the
  # gate's exit code propagates to the caller.
  local IFS=','
  for u in $allowed_str; do
    [ -z "$u" ] && continue
    if [ "$(printf '%s' "$u" | tr '[:upper:]' '[:lower:]')" = "$needle" ]; then
      echo "allow-list: #$iid reporter @$username is allowed"
      return 0
    fi
  done
  echo "allow-list: #$iid reporter @$username is NOT in BOUCLE_ALLOWED_USERS — rejecting"
  forge_issue_note "$iid" ":lock: This issue was not accepted by the boucle loop: its author \`@$username\` is not in \`BOUCLE_ALLOWED_USERS\`. Ask a maintainer to add the username to the allow list if this is a mistake.\n\n<!-- boucle:allow-list v=1 user=$username -->"
  return 1
}

# get_work_item_global_id <iid>
#
# Fetch the global work-item ID for a project issue. Returns empty on
# failure (403, non-JSON, missing .id field). Used by triage to convert
# issue IIDs into work-item global IDs for the hierarchy API.
# Delegates to forge_work_item_global_id (GitLab: work-items API;
# GitHub: no equivalent — returns empty).
get_work_item_global_id() {
  local iid="$1"
  forge_work_item_global_id "$iid"
}

# get_work_item_children <parent_iid>
#
# List child work items of a parent via the hierarchy API.
# Returns a JSON array (empty array on failure). Each child has
# .iid, .state ("opened"|"closed"), .title.
# Delegates to forge_work_item_children (GitLab: hierarchy API with
# array-type validation; GitHub: sub-issues API or body-marker fallback).
get_work_item_children() {
  local parent_iid="$1"
  forge_work_item_children "$parent_iid"
}

# close_issue <iid>
#
# Close an issue. Best-effort (boucle:done is a board label, not
# a close state — closing is a separate lifecycle event).
close_issue() {
  local iid="$1"
  forge_issue_close "$iid"
}

# boucle_issue_owned_by_loop <iid> — true when the loop owns the issue.
#
# The two opt-ins of the issue path: a boucle: label, or the bot assigned.
# The MR webhook path (#350) and interactive housekeeping both call this so
# they agree on who owns an issue.
boucle_issue_owned_by_loop() {
  local iid="${1:-}" labels
  [ -n "$iid" ] || return 1
  labels=$(forge_issue_labels_get "$iid" 2> /dev/null || true)
  if printf '%s\n' "$labels" | tr ',' '\n' | grep -q '^boucle:'; then
    return 0
  fi
  forge_issue_get "$iid" 2> /dev/null \
    | jq -e --arg b "${BOUCLE_BOT_USERNAME:-}" --arg bid "${BOUCLE_BOT_ID:-}" \
      'any(.assignees[]?; (($b != "") and ((.username // .login // "") == $b)) or (($bid != "") and ((.id | tostring) == $bid)))' \
      > /dev/null 2>&1
}

# boucle_default_ref — print the local ref of the forge's default branch, or
# nothing when the local checkout knows none (the caller then relies on the
# MR evidence alone).
boucle_default_ref() {
  local ref branch
  if [ -n "${BOUCLE_DEFAULT_BRANCH:-}" ] && git rev-parse --verify -q "refs/remotes/origin/$BOUCLE_DEFAULT_BRANCH" > /dev/null 2>&1; then
    echo "refs/remotes/origin/$BOUCLE_DEFAULT_BRANCH"
    return 0
  fi
  ref=$(git symbolic-ref -q refs/remotes/origin/HEAD 2> /dev/null || true)
  if [ -n "$ref" ] && git rev-parse --verify -q "$ref" > /dev/null 2>&1; then
    echo "$ref"
    return 0
  fi
  for branch in main master; do
    if git rev-parse --verify -q "refs/remotes/origin/$branch" > /dev/null 2>&1; then
      echo "refs/remotes/origin/$branch"
      return 0
    fi
  done
  return 0
}

# boucle_interactive_done <iid> [mr_iid]
#
# Interactive-mode housekeeping (#274, #357). An issue the harness owns
# carries no boucle:* label and no bot assignee, so the loop skips it:
# catchup sees "outside the loop" and the doctor scans by label. This
# primitive closes it once the work can be shown to have landed — shared by
# `bin/boucle done`, dispatch on MR merge (the harness session is gone when
# the human merges), and the doctor backstop.
#
# Refuses loop-owned issues. Evidence of landed work (either is enough):
#   - a merged MR on a boucle/<iid> or boucle/<iid>-<slug> branch
#     (mr_iid may be passed by a caller that just observed the merge), or
#   - a commit on the default branch whose subject carries (#<iid>).
# Posts the evidence note BEFORE closing, deletes only this issue's branches
# (best effort), reads the close back, and cascades parent/dependent unblock.
# Returns 0 when closed (or already closed), non-zero when evidence is
# missing or the forge refused the close.
#
# An already-closed issue is two states (#467), told apart by the note:
#   - a note carrying `boucle:interactive v=1` exists — an earlier `done`
#     did the housekeeping: no-op;
#   - no such note — the forge closed the issue itself at merge (a closing
#     keyword in the MR description), so the housekeeping never ran: post
#     the note, delete the branches, cascade, and skip only the close.
boucle_interactive_done() {
  local iid="${1:?boucle_interactive_done <iid>}"
  local mr_hint="${2:-}"

  local issue_json
  issue_json=$(forge_issue_get "$iid" 2> /dev/null || true)
  if [ -z "$issue_json" ] || [ "$issue_json" = "null" ]; then
    echo "ERROR: could not fetch issue #$iid from the forge." >&2
    return 1
  fi
  # A closed issue has two states, and they are NOT the same (#467): closed by
  # an earlier `done` (an evidence note carrying the marker exists — nothing
  # left to do), or closed by the forge itself when the MR merged with a
  # closing keyword (no note, branches still there — the housekeeping never
  # ran). In the second state `done` records the evidence and deletes the
  # branches; only the close itself is skipped.
  local already_closed=0 notes="" notes_fetched=0
  if [ "$(printf '%s' "$issue_json" | jq -r '.state // "unknown"' 2> /dev/null || echo unknown)" = "closed" ]; then
    already_closed=1
    notes=$(forge_issue_notes "$iid" 2> /dev/null || true)
    notes_fetched=1
    if printf '%s' "$notes" | grep -q 'boucle:interactive v=1'; then
      echo "Issue #$iid is already closed and its evidence note is posted — nothing to do."
      return 0
    fi
    if boucle_issue_owned_by_loop "$iid"; then
      echo "Issue #$iid is already closed and the loop owns it — its own stages recorded it. Nothing to do."
      return 0
    fi
    echo "Issue #$iid is already closed with no evidence note — the forge closed it at merge. Recording the evidence and cleaning up."
  elif boucle_issue_owned_by_loop "$iid"; then
    # Never touch an issue the loop owns: only its e2e verdict closes it.
    local label
    label=$(forge_issue_labels_get "$iid" 2> /dev/null | tr ',' '\n' | grep '^boucle:' | grep -v '^boucle::' | head -1 | sed 's/^boucle://' || true)
    if [ -n "$label" ]; then
      echo "ERROR: issue #$iid carries boucle:$label — the loop owns it and only its e2e verdict closes it." >&2
    else
      echo "ERROR: issue #$iid is assigned to the bot — the loop owns it and only its e2e verdict closes it." >&2
    fi
    echo "       Hand the work back with \`boucle resume $iid\` instead." >&2
    return 1
  fi

  # ── Evidence: what landed, and on which default branch ────────────────
  local default_ref="" default_branch="${BOUCLE_DEFAULT_BRANCH:-main}"
  default_ref=$(boucle_default_ref)
  [ -n "$default_ref" ] && default_branch="${default_ref#refs/remotes/origin/}"

  local -a evidence=()
  local mr_iid="$mr_hint" mr_json="" mr_branch="" merge_sha="" mr_merged="false"
  if [ -n "$mr_iid" ]; then
    mr_json=$(forge_mr_get "$mr_iid" 2> /dev/null || true)
    mr_merged=$(printf '%s' "$mr_json" | jq -r '((.state // "") == "merged") or (.merged == true) or (((.merged_at // "") != "") and ((.merged_at // "") != "null"))' 2> /dev/null || echo false)
    if [ "$mr_merged" != "true" ]; then
      mr_iid=""
      mr_json=""
    fi
  fi
  if [ -z "$mr_iid" ]; then
    mr_iid=$(forge_mr_lookup_by_branch "boucle/$iid" merged 2> /dev/null || true)
  fi
  if [ -n "$mr_iid" ]; then
    if [ -z "$mr_json" ]; then
      mr_json=$(forge_mr_get "$mr_iid" 2> /dev/null || true)
    fi
    mr_branch=$(printf '%s' "$mr_json" | jq -r '.source_branch // .head.ref // ""' 2> /dev/null || true)
    merge_sha=$(printf '%s' "$mr_json" | jq -r '.merge_commit_sha // ""' 2> /dev/null || true)
    [ -n "$mr_branch" ] || mr_branch="boucle/$iid"
    evidence+=("$(forge_mr_ref "$mr_iid") (branch \`$mr_branch\`$([ -n "$merge_sha" ] && printf ', merge commit `%s`' "$merge_sha"))")
  fi

  local sha
  if [ -n "$default_ref" ]; then
    while IFS= read -r sha; do
      [ -n "$sha" ] && evidence+=("commit \`$sha\`")
    done < <(git log --fixed-strings --grep="(#$iid)" -n 5 --format=%H "$default_ref" 2> /dev/null || true)
  fi

  if [ "${#evidence[@]}" -eq 0 ]; then
    # An already-closed issue is terminal: there is nothing left to close, so
    # a missing evidence trail is a warning, not a failure — returning
    # non-zero here would make dispatch's merge path and the doctor's backstop
    # report a failure for an issue the forge already closed.
    if [ "$already_closed" = 1 ]; then
      echo "WARN: issue #$iid is already closed but no landed work could be shown from this checkout — no note posted, no branch deleted." >&2
      echo "      Expected a merged $(forge_mr_term) on a boucle/$iid* branch, or a commit on $default_branch whose subject carries (#$iid)." >&2
      return 0
    fi
    echo "ERROR: no landed work found for issue #$iid — nothing closed." >&2
    echo "       Expected a merged $(forge_mr_term) on a boucle/$iid* branch, or a commit on $default_branch whose subject carries (#$iid)." >&2
    return 1
  fi

  # ── Evidence note: the audit trail MUST precede the close ──────────────
  # Idempotent on retry: a note that already carries the marker is the
  # audit trail of an earlier attempt whose close did not land.
  if [ "$notes_fetched" = 0 ]; then
    notes=$(forge_issue_notes "$iid" 2> /dev/null || true)
    notes_fetched=1
  fi
  if ! printf '%s' "$notes" | grep -q 'boucle:interactive v=1'; then
    local note line cost_line headline
    if [ "$already_closed" = 1 ]; then
      headline="Work landed — the forge closed this issue when the $(forge_mr_term) merged; housekeeping recorded by \`boucle done $iid\`."
    else
      headline="Work landed — closed by boucle's interactive housekeeping (\`boucle done $iid\`)."
    fi
    note=$(printf '%s\n' "<!-- boucle:interactive v=1 -->" "" \
      "$headline" "" \
      "Evidence on \`$default_branch\`:")
    for line in "${evidence[@]}"; do
      note+=$(printf '\n- %s' "$line")
    done
    # #452: the one moment an operator reads a per-issue summary. The figure
    # comes from the issue's row on the metrics branch: `.boucle-state/<iid>/
    # cost.json` belongs to the worker's container and is absent here. Guarded
    # (`|| true`, and the helper itself never fails) because a close must not
    # fail on a missing figure; the line states what it could not measure.
    cost_line=$(boucle_cost_note_line "$iid" || true)
    if [ -n "$cost_line" ]; then
      note+=$(printf '\n\n%s' "$cost_line")
    fi
    if ! forge_issue_note "$iid" "$(stamp_agent_marker "$note")"; then
      if [ "$already_closed" = 1 ]; then
        echo "ERROR: the evidence note could not be posted on issue #$iid (already closed) — re-run \`boucle done $iid\` to record it." >&2
      else
        echo "ERROR: the evidence note could not be posted on issue #$iid — not closing it (close it from the forge UI, or re-run)." >&2
      fi
      return 1
    fi
  fi

  # ── Branches: delete boucle/<iid> and boucle/<iid>-* only ──────────────
  # Boundary matters: forge_branch_list matches by TEXT prefix, so
  # "boucle/7" also returns "boucle/70-...". Best-effort (lesson #70): the
  # commits are merged, a stale branch is harmless and MUST NOT keep the
  # issue open.
  local branch
  while IFS= read -r branch; do
    [ -z "$branch" ] && continue
    case "$branch" in
      "boucle/$iid" | "boucle/$iid"-*) ;;
      *) continue ;;
    esac
    if ! forge_branch_delete "$branch"; then
      echo "WARN: could not delete remote branch $branch (stale but harmless)" >&2
    fi
  done < <(forge_branch_list "boucle/$iid" 2> /dev/null || true)
  # Local side, same set. A for-each-ref pattern without a wildcard matches the
  # full refname or a complete trailing path component only (#467), so
  # "refs/heads/boucle/7" alone never listed the worker's own "boucle/7-fix"
  # and the local branch outlived every `done`. Both patterns are passed; the
  # case filter still draws the boundary ("boucle/7-*" cannot reach
  # "boucle/70-other", but the filter is what guarantees it).
  while IFS= read -r branch; do
    [ -z "$branch" ] && continue
    case "$branch" in
      "boucle/$iid" | "boucle/$iid"-*) ;;
      *) continue ;;
    esac
    git branch -d "$branch" > /dev/null 2>&1 \
      || echo "WARN: could not delete local branch $branch (unmerged or checked out — remove it yourself)" >&2
  done < <(git for-each-ref --format='%(refname:short)' "refs/heads/boucle/$iid" "refs/heads/boucle/$iid-*" 2> /dev/null || true)

  # ── Close, and read the state back (the forge may have closed it) ──────
  if [ "$already_closed" = 0 ]; then
    close_issue "$iid"
    local state_after
    state_after=$(forge_issue_get "$iid" 2> /dev/null | jq -r '.state // "unknown"' 2> /dev/null || echo unknown)
    if [ "$state_after" != "closed" ]; then
      echo "ERROR: issue #$iid is still open after the close request — the forge did not close it. Close it from the forge UI." >&2
      return 1
    fi
  fi

  # ── Cascade, exactly like the e2e PASS path ───────────────────────────
  maybe_close_parent "$iid" || true
  if ! declare -F maybe_unblock_dependents > /dev/null 2>&1; then
    if [ -n "${BOUCLE_HOME:-}" ] && [ -f "$BOUCLE_HOME/lib/boucle-ci/gates.sh" ]; then
      # shellcheck disable=SC1091
      source "$BOUCLE_HOME/lib/boucle-ci/gates.sh" 2> /dev/null || true
    fi
  fi
  if declare -F maybe_unblock_dependents > /dev/null 2>&1; then
    maybe_unblock_dependents "$iid" || true
  fi
  rm -f ".boucle-state/$iid/pre-interactive.json"

  if [ "$already_closed" = 1 ]; then
    echo "✓ Issue #$iid was already closed by the forge — evidence recorded and branches cleaned: $(printf '%s; ' "${evidence[@]}")"
  else
    echo "✓ Issue #$iid closed by the interactive harness — $(printf '%s; ' "${evidence[@]}")"
  fi
  return 0
}

# maybe_close_parent <child_iid>
#
# Parent-close cascade: if this issue is a sub-issue (has a "## Parent
# issue" section in its description), check whether ALL siblings are
# closed. If so, close the parent too.
#
# Sibling discovery order:
#   1. forge_work_item_children (hierarchy API — includes .state per child).
#   2. Legacy split-parent marker comment (older boucle versions).
maybe_close_parent() {
  local child_iid="$1" live_url="${2:-}"
  # Parse parent IID from the sub-issue body ("## Parent issue\n#N — <url>")
  local child_data parent_iid
  child_data=$(forge_issue_get "$child_iid") || {
    echo "maybe_close_parent: can't fetch issue #$child_iid — skipping."
    return 0
  }
  parent_iid=$(echo "$child_data" | jq -r '.description // empty' | awk '/^## Parent issue[[:space:]]*$/{f=1;next}/^## /{f=0}f' | grep -oE '#[0-9]+' | head -1 | tr -d '#')
  if [ -z "$parent_iid" ]; then
    echo "maybe_close_parent: no parent issue link in #$child_iid — not a sub-issue."
    return 0
  fi

  # Fetch parent; skip if already closed
  local parent_data parent_state
  parent_data=$(forge_issue_get "$parent_iid") || {
    echo "maybe_close_parent: can't fetch parent #$parent_iid — skipping."
    return 0
  }
  parent_state=$(echo "$parent_data" | jq -r '.state')
  if [ "$parent_state" = "closed" ]; then
    echo "maybe_close_parent: parent #$parent_iid already closed."
    return 0
  fi

  # Check children via the forge hierarchy API (source of truth).
  # The children endpoint returns each child's .state directly, so we
  # can check all siblings in one call. Fall back to the legacy
  # split-parent marker comment for data produced by older boucle
  # versions that didn't use the hierarchy API.
  local children_data sibling_iids
  children_data=$(forge_work_item_children "$parent_iid")
  sibling_iids=$(echo "$children_data" | jq -r '[.[].iid] | join(",")' 2> /dev/null)
  if [ -z "$sibling_iids" ]; then
    # No children via hierarchy API — fall back to legacy marker comment
    local parent_notes
    parent_notes=$(forge_issue_notes "$parent_iid") || {
      echo "maybe_close_parent: can't fetch parent notes — skipping."
      return 0
    }
    sibling_iids=$(echo "$parent_notes" | jq -r '[.[] | select(.body | contains("<!-- boucle:split-parent"))] | first | .body // empty' | grep -oE 'iids=[0-9,]+' | cut -d= -f2)
    if [ -z "$sibling_iids" ]; then
      echo "maybe_close_parent: no children via hierarchy API and no split-parent marker on #$parent_iid — can't check siblings."
      return 0
    fi
    echo "maybe_close_parent: found $sibling_iids via legacy split-parent marker"
    # Legacy marker fallback: check each sibling state individually
    local all_closed=true iid
    for iid in $(echo "$sibling_iids" | tr ',' ' '); do
      local sib_data sib_state
      sib_data=$(forge_issue_get "$iid") || continue
      sib_state=$(echo "$sib_data" | jq -r '.state // "unknown"')
      if [ "$sib_state" != "closed" ]; then
        echo "maybe_close_parent: sibling #$iid is $sib_state — parent #$parent_iid stays open."
        all_closed=false
        break
      fi
    done
    if [ "$all_closed" = "true" ]; then
      echo "maybe_close_parent: all sub-issues of #$parent_iid are closed — closing parent."
      # Post a note on the parent BEFORE closing it so the human sees the
      # production URL. Lesson #59: note FIRST, label/close SECOND. A parent
      # note failure is non-fatal (log + return 0) — the child is already
      # closed and the doctor retries the parent. forge_issue_note
      # auto-stamps the <!-- boucle:agent --> marker (lesson #55).
      local parent_note_body
      parent_note_body="✅ All sub-issues resolved and deployed. Closing parent issue.

## Production URL
${live_url:-$(boucle_resolve_live_url "" 2> /dev/null || echo "unavailable")}

## Sub-issues
$(echo "$sibling_iids" | tr ',' ' ' | sed 's/\([0-9]\+\)/#\1/g')"
      if ! forge_issue_note "$parent_iid" "$parent_note_body"; then
        echo "WARN: could not post parent-close note on #$parent_iid — not closing parent (doctor will retry)." >&2
        return 0
      fi
      close_issue "$parent_iid"
    fi
    return 0
  fi

  # Hierarchy API path: children response includes .state directly,
  # so we can check all siblings in one call (no per-sibling fetch).
  local open_count
  open_count=$(echo "$children_data" | jq '[.[] | select(.state != "closed")] | length' 2> /dev/null || echo 1)
  if [ "${open_count:-1}" -gt 0 ]; then
    local open_iids
    open_iids=$(echo "$children_data" | jq -r '[.[] | select(.state != "closed") | .iid] | join(",")')
    echo "maybe_close_parent: open sub-issue(s) #$open_iids — parent #$parent_iid stays open."
  else
    echo "maybe_close_parent: all sub-issues of #$parent_iid are closed — closing parent."
    # Post a note on the parent BEFORE closing it so the human sees the
    # production URL. Lesson #59: note FIRST, label/close SECOND. A parent
    # note failure is non-fatal (log + return 0) — the child is already
    # closed and the doctor retries the parent. forge_issue_note
    # auto-stamps the <!-- boucle:agent --> marker (lesson #55).
    # In the hierarchy path sibling_iids is set at line 899; if empty,
    # reconstruct from children_data.
    local parent_note_body hierarchy_siblings
    hierarchy_siblings="${sibling_iids:-$(echo "$children_data" | jq -r '[.[] | .iid] | join(",")' 2> /dev/null)}"
    parent_note_body="✅ All sub-issues resolved and deployed. Closing parent issue.

## Production URL
${live_url:-$(boucle_resolve_live_url "" 2> /dev/null || echo "unavailable")}

## Sub-issues
$(echo "$hierarchy_siblings" | tr ',' ' ' | sed 's/\([0-9]\+\)/#\1/g')"
    if ! forge_issue_note "$parent_iid" "$parent_note_body"; then
      echo "WARN: could not post parent-close note on #$parent_iid — not closing parent (doctor will retry)." >&2
      return 0
    fi
    close_issue "$parent_iid"
  fi
}

# ── Preview URL deep-linking ────────────────────────────────────────────

# preview_url_for_changed_files <base_url>
#
# Map the first changed src/pages/*.astro or src/content/*/*.md file to
# its route and append it to the base preview URL. Falls back to the
# base URL if no changed file maps to a route.
# Forge-agnostic (pure git + file logic).
preview_url_for_changed_files() {
  base_url="$1"
  [ -z "$base_url" ] && {
    echo ""
    return
  }
  changed=$(git diff --name-only "origin/${BOUCLE_DEFAULT_BRANCH:-main}...$BRANCH" 2> /dev/null)
  [ -z "$changed" ] && {
    echo "$base_url"
    return
  }
  path=""
  for f in $changed; do
    case "$f" in
      src/pages/*.astro)
        rel="${f#src/pages/}"
        rel="${rel%.astro}"
        if echo "$rel" | grep -qE '\[(\.\.\.)?slug\]'; then
          # Dynamic route component → fall back to parent static route
          dir=$(dirname "$rel")
          [ "$dir" = "." ] && dir=""
          path="/$dir"
        elif [ "$rel" = "index" ]; then
          path="/"
        else
          path="/$rel"
        fi
        break
        ;;
      src/content/*/*.md)
        # Content collection entry → map to listing page if a matching
        # dynamic route component exists under src/pages/<col>/.
        col=$(echo "$f" | sed -n 's|^src/content/\([^/]*\)/.*|\1|p')
        if [ -n "$col" ]; then
          if [ -f "src/pages/$col/[...slug].astro" ] || [ -f "src/pages/$col/[slug].astro" ]; then
            path="/$col"
            break
          fi
        fi
        ;;
    esac
  done
  # Normalize: collapse double slashes, strip trailing slash (except root)
  path=$(echo "$path" | sed 's|//\+|/|g; s|/\+$||')
  [ -z "$path" ] && path="/"
  echo "${base_url%/}${path}"
}

# ── Front-impact gate ─────────────────────────────────────────────────────
#
# A preview is published only when the change may touch the front. The
# verdict is a rule over paths — never an agent's judgment — so the worker
# (CI) and `bin/boucle front-impact` (an interactive harness) give the same
# answer for the same diff. See LOOP.md §"Front-impact gate".
#
# Glob grammar, shared by BOUCLE_FRONT_PATHS and BOUCLE_NONFRONT_PATHS
# (space-separated values): `*` matches inside one path segment, `**`
# across segments, `?` one character; a glob matches the whole path from
# the repository root. `**` alone matches every path.

# BOUCLE_FRONT_NONFRONT_BUILTIN — built-in non-front globs: repository files,
# forge and CI configuration, agent and engine tooling, tests. A path outside
# them is `unknown` until the consumer declares it, so an undeclared build
# input keeps its preview. boucle_front_impact drops `*.md` from this list
# when the site generator reads its pages from the repository root
# (boucle_front_root_md_is_content).
BOUCLE_FRONT_NONFRONT_BUILTIN='*.md LICENSE* COPYING* NOTICE* AUTHORS* CITATION*
.gitignore .gitattributes .gitmodules .mailmap .editorconfig .pre-commit-config.yaml
.yamllint .yamllint.yml .yamllint.yaml .shellcheckrc .markdownlint* .lycheeignore
.env.example .env.sample .env.template .env.dist
.gitlab-ci.yml .github/** .gitlab/** .circleci/** .travis.yml .woodpecker.yml
.woodpecker.yaml .drone.yml .drone.yaml Jenkinsfile .buildkite/**
azure-pipelines.yml azure-pipelines.yaml appveyor.yml bitbucket-pipelines.yml
renovate.json renovate.json5 .renovaterc* .renovate/** .dependabot/**
.boucle/** .boucle-state/** .jcode/** .codebase-memory/** .codegraph/** .claude/**
.agents/** .cursor/** .cursorrules .codex/** .gemini/** .windsurf/** .roo/**
.superpowers/** .opencode/** .continue/** .aider* .clinerules .cline/** .kiro/**
.qoder/** .vscode/** .idea/** .devcontainer/**
test/** tests/** spec/** e2e/** cypress/** playwright/** __tests__/** coverage/**
test-results/** playwright-report/** **/*.test.* **/*.spec.*
**/*.bats **/__snapshots__/** **/__mocks__/**'

# BOUCLE_FRONT_IMPACT_NONE_MARKER — ends the `Preview: none` line the worker
# and the harness write. The reviewer reads it: in screenshot mode nothing
# else tells a capture the worker skipped on purpose from a missing one.
BOUCLE_FRONT_IMPACT_NONE_MARKER='<!-- boucle:front-impact v=1 result=none -->'

# boucle_glob_regex <glob>
#   Print the bash extended regex a front-path glob stands for. Every
#   character outside `*`, `**` and `?` is literal. The regex is matched
#   byte-wise (boucle_front_re_match), so `?` spells out one UTF-8 character:
#   a lead byte and its continuation bytes.
boucle_glob_regex() {
  local g="$1" out="" i=0 n=${#1} c
  local one_char=$'[^/\x80-\xBF][\x80-\xBF]*'
  while [ "$i" -lt "$n" ]; do
    c=${g:$i:1}
    case "$c" in
      '*')
        if [ "${g:$i:2}" = "**" ]; then
          if [ "${g:$((i + 2)):1}" = "/" ]; then
            # "**/" — zero or more leading directories
            out="${out}(.*/)?"
            i=$((i + 3))
            continue
          fi
          out="${out}.*"
          i=$((i + 2))
          continue
        fi
        out="${out}[^/]*"
        ;;
      '?') out="${out}${one_char}" ;;
      '.' | '^' | '$' | '+' | '{' | '}' | '(' | ')' | '|' | '[' | ']' | "\\")
        out="${out}\\${c}"
        ;;
      *) out="${out}${c}" ;;
    esac
    i=$((i + 1))
  done
  printf '%s' "$out"
}

# boucle_front_re_match <path> <regex>
#   Return 0 when the whole path matches the extended regex. Always in the C
#   locale: the verdict must not depend on the machine that computes it.
boucle_front_re_match() {
  local LC_ALL=C
  [[ "$1" =~ $2 ]]
}

# boucle_glob_match <path> <glob>
#   Return 0 when the path matches one front-path glob (see the grammar
#   above).
boucle_glob_match() {
  local re
  re="^$(boucle_glob_regex "$2")$"
  boucle_front_re_match "$1" "$re"
}

# boucle_front_split <space-separated globs>
#   Print one glob per line; empty entries are dropped.
boucle_front_split() {
  printf '%s\n' "$1" | tr -s ' \t' '\n'
}

# boucle_front_changed_paths <repo-root>
#   Print the changed paths, one per line, in C-collation order: the
#   three-dot diff against the default branch (rename detection off, so
#   both sides of a rename are listed), then the uncommitted modifications
#   of tracked files, then the untracked files that are not ignored.
#   Returns 1 when git cannot list them.
boucle_front_changed_paths() {
  local base tmp rc=0
  base=$(boucle_default_ref)
  [ -n "$base" ] || return 1
  tmp=$(mktemp) || return 1
  (
    git -C "$1" -c core.quotePath=false diff --no-renames --name-only "$base...HEAD" \
      && git -C "$1" -c core.quotePath=false diff --no-renames --name-only HEAD \
      && git -C "$1" -c core.quotePath=false ls-files --others --exclude-standard
  ) > "$tmp" || rc=1
  [ "$rc" -eq 0 ] && LC_ALL=C sort -u "$tmp"
  rm -f "$tmp"
  return "$rc"
}

# boucle_front_compile <newline-separated globs>
#   Print one anchored regex per glob, one per line.
boucle_front_compile() {
  local g
  while IFS= read -r g; do
    [ -n "$g" ] || continue
    printf '^%s$\n' "$(boucle_glob_regex "$g")"
  done <<< "$1"
}

# boucle_front_path_class <path>
#   Print front, non-front or unknown for one changed path. Reads the
#   compiled lists boucle_front_impact set before it calls this:
#   FI_FRONT_RE (declared front), FI_NONFRONT_RE (declared non-front),
#   FI_BUILTIN_RE (built-in defaults). Declared front wins.
boucle_front_path_class() {
  local re
  while IFS= read -r re; do
    [ -n "$re" ] || continue
    if boucle_front_re_match "$1" "$re"; then
      echo front
      return 0
    fi
  done <<< "${FI_FRONT_RE:-}"
  while IFS= read -r re; do
    [ -n "$re" ] || continue
    if boucle_front_re_match "$1" "$re"; then
      echo non-front
      return 0
    fi
  done <<< "${FI_NONFRONT_RE}${FI_NONFRONT_RE:+$'\n'}${FI_BUILTIN_RE}"
  echo unknown
}

# boucle_front_join_bounded <newline-separated paths> [max]
#   Print the paths ", "-joined; past <max> (default 8) entries the list
#   ends with "… (+N more)".
boucle_front_join_bounded() {
  local list="$1" max="${2:-8}" out="" n=0 p
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    n=$((n + 1))
    if [ "$n" -le "$max" ]; then
      out="${out:+$out, }$p"
    fi
  done <<< "$list"
  if [ "$n" -gt "$max" ]; then
    out="${out} … (+$((n - max)) more)"
  fi
  printf '%s' "$out"
}

# boucle_front_root_md_is_content <repo-root>
#   Return 0 when the site generator can read its pages from the repository
#   root, where a root-level Markdown file is a page: Jekyll, Eleventy
#   (default input directory "."), VitePress, Quarto.
boucle_front_root_md_is_content() {
  local f
  for f in _config.yml _config.yaml _config.toml .eleventy.js .vitepress _quarto.yml _quarto.yaml; do
    [ -e "$1/$f" ] && return 0
  done
  for f in "$1"/eleventy.config.*; do
    [ -e "$f" ] && return 0
  done
  grep -qs '"@11ty/eleventy"' "$1/package.json"
}

# boucle_front_impact
#   Decide whether the current change may touch the front, from its paths
#   alone (see the grammar and the lists above). Every changed path is
#   front, non-front or unknown; declared front wins over every other list.
#   Sets, for the caller:
#     BOUCLE_FRONT_IMPACT        yes — a changed path is declared front;
#                                none — every changed path is non-front, or
#                                BOUCLE_PROFILE=infra;
#                                undetermined — a path is unknown, no file
#                                changed, or git could not list the paths.
#     BOUCLE_FRONT_IMPACT_REASON  one sentence naming what decided.
#     BOUCLE_FRONT_IMPACT_FILES   the paths that decided, ", "-joined and
#                                bounded (boucle_front_join_bounded).
#   Returns 0 for yes and undetermined (a preview may be needed) and 1 for
#   none only: a verdict of none is the one thing that lets a caller skip
#   a preview, so every failure stays on the side of the preview.
boucle_front_impact() {
  BOUCLE_FRONT_IMPACT=undetermined
  BOUCLE_FRONT_IMPACT_REASON=""
  BOUCLE_FRONT_IMPACT_FILES=""
  local root paths p cls nl=$'\n'
  local front_paths="" unknown_paths="" all_paths=""
  local front_re="" nonfront_re="" builtin_re="" builtin
  root=$(git rev-parse --show-toplevel 2> /dev/null)
  if [ -z "$root" ]; then
    BOUCLE_FRONT_IMPACT_REASON="git could not locate the repository"
    return 0
  fi
  # An infra repository publishes no site: nothing in it is front.
  if [ "${BOUCLE_PROFILE:-}" = infra ]; then
    paths=$(boucle_front_changed_paths "$root" 2> /dev/null || true)
    BOUCLE_FRONT_IMPACT=none
    BOUCLE_FRONT_IMPACT_REASON="profile"
    BOUCLE_FRONT_IMPACT_FILES=$(boucle_front_join_bounded "$paths")
    return 1
  fi
  if ! paths=$(boucle_front_changed_paths "$root"); then
    BOUCLE_FRONT_IMPACT_REASON="git could not list the changed paths"
    return 0
  fi
  if [ -z "$paths" ]; then
    BOUCLE_FRONT_IMPACT_REASON="no file changed since the default branch"
    return 0
  fi
  # Compile each list once: one anchored regex per glob.
  front_re=$(boucle_front_compile "$(boucle_front_split "${BOUCLE_FRONT_PATHS:-}")")
  nonfront_re=$(boucle_front_compile "$(boucle_front_split "${BOUCLE_NONFRONT_PATHS:-}")")
  builtin="$BOUCLE_FRONT_NONFRONT_BUILTIN"
  if boucle_front_root_md_is_content "$root"; then
    builtin="${builtin#"*.md "}"
  fi
  builtin_re=$(boucle_front_compile "$(boucle_front_split "$builtin")")
  FI_FRONT_RE="$front_re"
  FI_NONFRONT_RE="$nonfront_re"
  FI_BUILTIN_RE="$builtin_re"
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    all_paths="${all_paths:+$all_paths$nl}$p"
    cls=$(boucle_front_path_class "$p")
    case "$cls" in
      front)
        front_paths="${front_paths:+$front_paths$nl}$p"
        break
        ;;
      unknown) unknown_paths="${unknown_paths:+$unknown_paths$nl}$p" ;;
    esac
  done <<< "$paths"
  if [ -n "$front_paths" ]; then
    BOUCLE_FRONT_IMPACT=yes
    BOUCLE_FRONT_IMPACT_REASON=$(printf '`%s` is declared front by BOUCLE_FRONT_PATHS' "$front_paths")
    BOUCLE_FRONT_IMPACT_FILES=$(boucle_front_join_bounded "$front_paths")
  elif [ -n "$unknown_paths" ]; then
    BOUCLE_FRONT_IMPACT_REASON=$(printf '`%s` is outside BOUCLE_FRONT_PATHS, BOUCLE_NONFRONT_PATHS and the built-in non-front defaults' "$(boucle_front_join_bounded "$unknown_paths" 3)")
    BOUCLE_FRONT_IMPACT_FILES=$(boucle_front_join_bounded "$unknown_paths")
  else
    BOUCLE_FRONT_IMPACT=none
    BOUCLE_FRONT_IMPACT_REASON="every changed path is non-front"
    BOUCLE_FRONT_IMPACT_FILES=$(boucle_front_join_bounded "$all_paths")
    return 1
  fi
  return 0
}

# boucle_front_impact_preview_line
#   Print the MR description line of a change with no front impact, or
#   nothing for any other verdict. Run after boucle_front_impact.
boucle_front_impact_preview_line() {
  [ "${BOUCLE_FRONT_IMPACT:-}" = none ] || return 0
  local cause files
  if [ "${BOUCLE_FRONT_IMPACT_REASON:-}" = profile ]; then
    cause="this repository publishes no site (BOUCLE_PROFILE=infra)"
    files=""
  else
    cause="every changed file is outside the front surface"
    files=" (${BOUCLE_FRONT_IMPACT_FILES:-no file listed})"
  fi
  printf 'Preview: none — no front-end impact: %s%s. Reviewed via diff. %s' "$cause" "$files" "$BOUCLE_FRONT_IMPACT_NONE_MARKER"
}

# boucle_mr_has_no_front_impact <mr_description>
#   Return 0 when the MR description carries BOUCLE_FRONT_IMPACT_NONE_MARKER:
#   nothing was published because the change has no front impact.
boucle_mr_has_no_front_impact() {
  case "$1" in
    *"$BOUCLE_FRONT_IMPACT_NONE_MARKER"*) return 0 ;;
  esac
  return 1
}

# boucle_review_is_diff <preview_url> <mr_description>
#   Return 0 when the reviewer grades the MR diff instead of a deployed
#   site: the diff review mode is configured, or the MR carries no preview
#   URL and there are no screenshots to grade — screenshot mode is off, or
#   the worker skipped it because the change has no front impact.
boucle_review_is_diff() {
  boucle_is_diff_review && return 0
  [ -z "$1" ] || return 1
  boucle_is_screenshot_review_effective || return 0
  boucle_mr_has_no_front_impact "$2"
}

# ── Deploy / review mode helpers ─────────────────────────────────────────

# boucle_deploy_mode
#   Echo the current deploy mode ("self" or "external"). Default: "self".
boucle_deploy_mode() {
  echo "${BOUCLE_DEPLOY_MODE:-self}"
}

# boucle_review_mode
#   Echo the current review mode ("preview", "diff", or "screenshot").
#   Default: "preview".
boucle_review_mode() {
  echo "${BOUCLE_REVIEW_MODE:-preview}"
}

# boucle_is_self_deploy
#   Returns 0 (true) if BOUCLE_DEPLOY_MODE is "self", 1 (false) otherwise.
boucle_is_self_deploy() {
  [ "$(boucle_deploy_mode)" = "self" ]
}

# boucle_is_external_deploy
#   Returns 0 (true) if BOUCLE_DEPLOY_MODE is "external", 1 (false) otherwise.
boucle_is_external_deploy() {
  [ "$(boucle_deploy_mode)" = "external" ]
}

# boucle_is_preview_review
#   Returns 0 (true) if BOUCLE_REVIEW_MODE is "preview", 1 (false) otherwise.
boucle_is_preview_review() {
  [ "$(boucle_review_mode)" = "preview" ]
}

# boucle_is_diff_review
#   Returns 0 (true) if BOUCLE_REVIEW_MODE is "diff", 1 (false) otherwise.
boucle_is_diff_review() {
  [ "$(boucle_review_mode)" = "diff" ]
}

# boucle_is_screenshot_review
#   Returns 0 (true) if BOUCLE_REVIEW_MODE is "screenshot", 1 (false) otherwise.
#   Screenshot mode: the worker builds the site, serves it locally
#   (python3 -m http.server), captures screenshots of impacted pages via
#   a headless browser, uploads them to the MR. The reviewer receives the
#   screenshots as text descriptions (via describe-images with criteria)
#   instead of probing a deployed preview URL. No deploy command, no token,
#   no CDN propagation wait. Ideal for GitLab CE (no per-branch Pages) or
#   any token-less setup where visual review still matters.
boucle_is_screenshot_review() {
  [ "$(boucle_review_mode)" = "screenshot" ]
}

# boucle_is_command_e2e
#   Returns 0 (true) if BOUCLE_E2E_COMMAND is set and non-empty (command-mode e2e).
boucle_is_command_e2e() {
  [ -n "${BOUCLE_E2E_COMMAND:-}" ]
}

# boucle_is_screenshot_review_effective
#   Returns 0 (true) if screenshot review is in effect, either because
#   BOUCLE_REVIEW_MODE=screenshot was set explicitly, OR because
#   BOUCLE_REVIEW_MODE=preview (the default) and the deploy provider
#   has no per-branch preview (github-pages, gitlab-pages). In the
#   auto-fallback case, the worker captures screenshots locally instead
#   of overwriting production, and the reviewer grades from those
#   screenshots instead of degrading to blind diff review.
boucle_is_screenshot_review_effective() {
  boucle_is_screenshot_review && return 0
  if boucle_is_preview_review; then
    case "${BOUCLE_DEPLOY_PROVIDER:-}" in
      github-pages | gitlab-pages) return 0 ;;
    esac
  fi
  return 1
}

# boucle_resolve_live_url [deploy_log]
#   Resolve the production/live URL in priority order:
#     1. BOUCLE_LIVE_URL (explicit override)
#     2. BOUCLE_PRODUCTION_URL (fallback)
#     3. $CI_PAGES_URL when BOUCLE_DEPLOY_PROVIDER=gitlab-pages (declarative
#        GitLab Pages — the forge serves the site itself, no deploy command)
#     4. Regex-extract from deploy_log (self mode only)
#     5. Last-resort: https://${BOUCLE_DEPLOY_PROJECT}.pages.dev (self mode only)
#   Echoes the resolved URL on stdout.
boucle_resolve_live_url() {
  local deploy_log="$1"
  local url=""

  # Priority 1: explicit override
  if [ -n "${BOUCLE_LIVE_URL:-}" ]; then
    echo "$BOUCLE_LIVE_URL"
    return
  fi

  # Priority 2: production URL fallback
  if [ -n "${BOUCLE_PRODUCTION_URL:-}" ]; then
    echo "$BOUCLE_PRODUCTION_URL"
    return
  fi

  # Priority 3: declarative GitLab Pages — the forge serves the site at
  # $CI_PAGES_URL (only defined in CI jobs, never locally). The pages.dev
  # last-resort below would point at a nonexistent Cloudflare project.
  # NOTE: the inline GitLab post-merge job that `bin/boucle-ci post-merge`
  # replaced consulted $CI_PAGES_URL unconditionally. This gate is the
  # considered behaviour (see the test in test/boucle-lib.bats), so GitLab
  # Pages consumers must set BOUCLE_DEPLOY_PROVIDER=gitlab-pages — which is
  # what LOOP.md §"GitLab Pages declarative mode" already documents.
  if [ "${BOUCLE_DEPLOY_PROVIDER:-}" = "gitlab-pages" ] && [ -n "${CI_PAGES_URL:-}" ]; then
    echo "$CI_PAGES_URL"
    return
  fi

  # Priority 3b: declarative GitHub Pages — the site is served from the
  # gh-pages branch at https://<owner>.github.io/<repo>/. Like GitLab CE
  # there is no per-branch preview, so the reviewer auto-activates
  # screenshot mode (which degrades to diff on failure); the e2e checks
  # the canonical URL.
  if [ "${BOUCLE_DEPLOY_PROVIDER:-}" = "github-pages" ]; then
    echo "$(boucle_github_pages_url)"
    return
  fi

  # Command-mode e2e: no URL needed. Don't fabricate a pages.dev fallback.
  if boucle_is_command_e2e; then
    echo "$url" # may be empty — that's fine for command-mode
    return
  fi

  # Priority 4-5: self mode only — extract from deploy log or fallback
  if boucle_is_self_deploy; then
    if [ -n "$deploy_log" ] && [ -f "$deploy_log" ]; then
      url=$(grep -oE "$BOUCLE_DEPLOY_URL_REGEX" "$deploy_log" | head -1)
    fi
    if [ -z "$url" ] && [ -n "${BOUCLE_DEPLOY_PROJECT:-}" ]; then
      url="https://${BOUCLE_DEPLOY_PROJECT}.pages.dev"
    fi
  fi

  echo "$url"
}

# boucle_worker_should_deploy
#   Returns 0 if the worker should run the preview deploy step,
#   1 if it should skip it (external mode, diff review mode, screenshot
#   review mode, or no deploy command — e.g. GitLab Pages declarative mode
#   where BOUCLE_DEPLOY_CMD is empty and the forge serves the site itself).
boucle_worker_should_deploy() {
  # Skip deploy in screenshot review mode (explicit or auto-fallback):
  # the worker captures screenshots locally instead of deploying. This
  # prevents overwriting production (gh-pages) with unreviewed code during
  # review — the post-merge deploy re-pushes the merged build.
  if boucle_is_screenshot_review_effective; then
    return 1
  fi
  # GitHub Pages declarative mode: the worker itself pushes the build
  # output to the gh-pages branch (no BOUCLE_DEPLOY_CMD, no extra
  # credentials — the bot PAT already has contents:write). Deploy must
  # return 0 here so the SHA marker is stamped and the build output is
  # kept; boucle_worker_deploy handles the push branch.
  if [ "${BOUCLE_DEPLOY_PROVIDER:-}" = "github-pages" ]; then
    return 0
  fi
  # Skip deploy when no deploy command is configured (GitLab Pages
  # declarative / token-less mode, or a provider without a CLI). An empty
  # BOUCLE_DEPLOY_CMD must SKIP the preview deploy, never fail the worker:
  # screenshot mode auto-activates when no per-branch preview is available,
  # so a skipped preview is a valid, complete loop.
  if [ -z "${BOUCLE_DEPLOY_CMD:-}" ]; then
    return 1
  fi
  # Skip deploy in external mode (consumer's own CI handles it)
  if boucle_is_external_deploy; then
    return 1
  fi
  # Skip deploy in diff review mode (no preview needed)
  if boucle_is_diff_review; then
    return 1
  fi
  return 0
}

# boucle_github_pages_url
#   Echo the canonical GitHub Pages URL for BOUCLE_PROJECT_ID
#   (https://<owner>.github.io/<repo>/). Handles user-site repos
#   (<owner>.github.io) which are served at the bare domain.
boucle_github_pages_url() {
  local owner repo
  owner="${BOUCLE_PROJECT_ID%%/*}"
  repo="${BOUCLE_PROJECT_ID#*/}"
  if [ "$repo" = "$owner.github.io" ]; then
    echo "https://$owner.github.io/"
  else
    echo "https://$owner.github.io/$repo/"
  fi
}

# boucle_worker_deploy
#   Run the preview deploy. Returns 0 on success. Sets preview_url if the
#   deploy emitted one, else leaves it empty (reviewer auto-activates
#   screenshot mode, which degrades to diff on failure). Handles the
#   github-pages provider by pushing the build output to the gh-pages
#   branch via the existing bot credentials — no token in
#   BOUCLE_DEPLOY_CMD, no CLOUDFLARE_* secrets required.
#   Arguments: deploy_log path (worker) — GitHub Pages mode ignores it.
boucle_worker_deploy() {
  local deploy_log="$1"
  if [ "${BOUCLE_DEPLOY_PROVIDER:-}" = "github-pages" ]; then
    local build_out="${BOUCLE_BUILD_OUTPUT:-public}"
    if [ ! -d "$build_out" ]; then
      echo "FAIL: github-pages: build output $build_out missing" >&2
      return 1
    fi
    echo "[boucle] GitHub Pages mode — pushing $build_out to gh-pages branch"
    # Push the build output to gh-pages. Strategy: create an orphan branch
    # commit containing only the build output, force-push it to gh-pages.
    # Using a temporary worktree keeps the working tree clean and avoids
    # touching the consumer's checked-out branch.
    local tmp_dir gh_sha
    tmp_dir=$(mktemp -d)
    gh_sha=$(git rev-parse --short HEAD)
    git -C "$tmp_dir" init -q -b gh-pages
    cp -a "$build_out"/. "$tmp_dir"/
    touch "$tmp_dir/.nojekyll"
    git -C "$tmp_dir" add -A
    git -C "$tmp_dir" -c user.email="${BOUCLE_BOT_EMAIL:-boucle-bot@boucle.local}" \
      -c user.name="${BOUCLE_BOT_USERNAME:-up-bot}" \
      commit -qm "deploy: $gh_sha [skip ci]"
    # Push with the bot PAT when available (same credential path the worker
    # uses — worker.sh configures origin with the token); fall back to the
    # checkout's origin URL (extraheader credentials) otherwise.
    if [ -n "${BOUCLE_TOKEN:-}" ]; then
      git -C "$tmp_dir" remote add origin "https://${BOUCLE_BOT_USERNAME:-up-bot}:${BOUCLE_TOKEN}@${BOUCLE_FORGE_HOST}/${BOUCLE_PROJECT_PATH}.git"
    else
      git -C "$tmp_dir" remote add origin "$(git remote get-url origin 2> /dev/null || echo "https://github.com/$BOUCLE_PROJECT_ID.git")"
    fi
    if ! git -C "$tmp_dir" push --force origin gh-pages > /dev/null 2>&1; then
      echo "FAIL: github-pages: push to gh-pages branch failed" >&2
      rm -rf "$tmp_dir"
      return 1
    fi
    rm -rf "$tmp_dir"
    echo "[boucle] GitHub Pages deployed: $(boucle_github_pages_url)"
    return 0
  fi
  # Fallback: run BOUCLE_DEPLOY_CMD and extract a preview URL.
  # BRANCH (uppercase) is part of the $$BRANCH deploy-command contract
  # (.gitlab-ci.yml deploy templates) — the worker sets it job-locally in
  # worker.sh. Do not rename; see the contract note in boucle_do_deploy.
  (eval "$BOUCLE_DEPLOY_CMD") > "$deploy_log" 2>&1
  local rc=$?
  local url
  url=$(grep -oE "$BOUCLE_DEPLOY_URL_REGEX" "$deploy_log" | head -1)
  # Observability: surface the deploy command output on EVERY run, not only
  # on failure. A successful deploy otherwise leaves no trace of the tool
  # version, upload progress or deployed URL in the job log, which makes
  # "what exactly shipped?" unauditable after the fact.
  cat "$deploy_log" >&2
  if [ "$rc" -ne 0 ] && [ -z "$url" ]; then
    echo "FAIL: deploy exited $rc with no preview URL" >&2
    return 1
  fi
  if [ "$rc" -ne 0 ] && [ -n "$url" ]; then
    echo "WARN: deploy exited non-zero ($rc) but emitted a preview URL — proceeding" >&2
  fi
  echo "$url"
  return 0
}

# boucle_do_deploy
#   Build + deploy to production and echo the deploy URL on stdout. The
#   caller owns the e2e chain (this function does NOT chain). Returns empty
#   on stdout for declarative Pages providers (gitlab-pages / external)
#   where the URL is resolved separately by the caller via
#   boucle_resolve_live_url. Exits non-zero on deploy failure.
#   Handles every provider exactly as boucle_ci_deploy did:
#     - github-pages: build (if output not already populated) +
#       boucle_worker_deploy (push to gh-pages) + echo boucle_github_pages_url.
#     - empty BOUCLE_DEPLOY_CMD (GitLab Pages declarative / external):
#       echo empty (no-op — the caller resolves the URL).
#     - boucle_is_external_deploy: echo empty (no-op).
#     - Cloudflare/other: build + eval "$BOUCLE_DEPLOY_CMD" + regex-extract
#       URL from deploy log + 200-verify with retry + echo URL. The deploy
#       command itself is retried (BOUCLE_DEPLOY_ATTEMPTS, default 3) when an
#       attempt fails AND printed no URL — a transient provider upload error
#       must not strand production. A deploy that printed a URL is never
#       re-run; it keeps the historical WARN "partial deploy" path.
boucle_do_deploy() {
  set +o pipefail

  # GitHub Pages declarative mode: the post-merge deploy re-pushes the
  # merged build to the gh-pages branch and hands e2e the canonical URL.
  # No CLOUDFLARE_* secrets needed — the bot PAT has contents:write.
  if [ "${BOUCLE_DEPLOY_PROVIDER:-}" = "github-pages" ]; then
    echo "deploy: GitHub Pages mode — building and pushing to gh-pages" >&2
    if [ -n "${BOUCLE_BUILD_OUTPUT:-}" ] && [ -d "$BOUCLE_BUILD_OUTPUT" ] \
      && [ -n "$(ls -A "$BOUCLE_BUILD_OUTPUT" 2> /dev/null)" ]; then
      echo "deploy: $BOUCLE_BUILD_OUTPUT already populated (build artifact) — skipping build" >&2
    else
      eval "$BOUCLE_BUILD_CMD" >&2
    fi
    local deploy_log
    deploy_log=$(mktemp)
    # Discard boucle_worker_deploy's stdout (it echoes the site URL for the
    # worker's preview extraction); boucle_do_deploy returns the canonical
    # URL separately via boucle_github_pages_url.
    boucle_worker_deploy "$deploy_log" > /dev/null || {
      rm -f "$deploy_log"
      echo "FAIL: GitHub Pages deploy failed" >&2
      return 1
    }
    rm -f "$deploy_log"
    local url
    url=$(boucle_github_pages_url)
    echo "Deployed to $url" >&2
    echo "$url"
    return 0
  fi

  # No deploy command (e.g. GitLab Pages mode / external): skip cleanly.
  # The site is served by the forge's own Pages (the pages job builds
  # and publishes it), so there is no URL to extract and no e2e chain
  # here — the caller resolves the URL via boucle_resolve_live_url.
  if [ -z "${BOUCLE_DEPLOY_CMD:-}" ]; then
    echo "deploy: BOUCLE_DEPLOY_CMD is empty (Pages/external mode) — skipping" >&2
    echo ""
    return 0
  fi

  # External deploy mode: the consumer's own CI handles deployment (SSH,
  # Docker, Ansible, etc.). Skip the build+deploy — there is nothing to
  # do here. The caller chains to e2e with BOUCLE_LIVE_URL (or
  # BOUCLE_E2E_COMMAND for command-mode e2e). Mirrors the worker deploy
  # skip in lib/boucle.sh (boucle_is_external_deploy guard).
  if boucle_is_external_deploy; then
    echo "deploy: BOUCLE_DEPLOY_MODE=external — consumer CI handles deploy, skipping" >&2
    echo ""
    return 0
  fi

  # Inline deploy contract: `deploy` is expected to build, but an inherited
  # non-empty output tree silently breaks that promise — the deploy then
  # publishes possibly stale content. Warn, never delete: on some consumers
  # BOUCLE_BUILD_OUTPUT is a source publicDir, not a disposable artifact.
  if [ "${BOUCLE_DEPLOY_INLINE:-false}" = "true" ] \
    && [ -n "${BOUCLE_BUILD_OUTPUT:-}" ] && [ -d "$BOUCLE_BUILD_OUTPUT" ] \
    && [ -n "$(ls -A "$BOUCLE_BUILD_OUTPUT" 2> /dev/null)" ]; then
    echo "WARN: BOUCLE_DEPLOY_INLINE=true but $BOUCLE_BUILD_OUTPUT is already populated — deploying WITHOUT rebuilding (possibly stale content)" >&2
  fi

  # Build — unless the build output is already populated. On GitLab the
  # build-site job hands this job `public/` as an artifact, and rebuilding
  # here OOMs WASM toolchains on shell executors. On
  # GitHub there is no build-site job, so the tree is empty and this builds
  # exactly as before.
  if [ -n "${BOUCLE_BUILD_OUTPUT:-}" ] && [ -d "$BOUCLE_BUILD_OUTPUT" ] \
    && [ -n "$(ls -A "$BOUCLE_BUILD_OUTPUT" 2> /dev/null)" ]; then
    echo "deploy: $BOUCLE_BUILD_OUTPUT already populated (build artifact) — skipping build" >&2
  else
    eval "$BOUCLE_BUILD_CMD" >&2
  fi

  # Deploy to production (configurable via BOUCLE_DEPLOY_CMD, force default
  # branch). BRANCH (uppercase) is part of the documented deploy-command
  # contract (.gitlab-ci.yml: deploy templates use $$BRANCH so the eval
  # expands it at runtime with the job-local value). Restore it before the
  # eval or any template referencing $$BRANCH (wrangler, netlify, rsync)
  # dies on `BRANCH: unbound variable` under set -u.
  local BRANCH deploy_log deploy_attempt_log deploy_rc url
  local deploy_attempt deploy_max deploy_delays_ok deploy_delay
  local deploy_started deploy_budget deploy_elapsed
  local deploy_attempt_timeout deploy_child deploy_child_start deploy_timed_out
  local -a deploy_delays
  BRANCH="${BOUCLE_DEFAULT_BRANCH}"
  deploy_log=$(mktemp)
  deploy_attempt_log=$(mktemp)

  # Bounded retry on a TRANSIENT provider failure. The deploy command uploads
  # to a remote API; one 5xx or dropped connection mid-batch used to redden
  # the job and strand production on the previous build, while the provider's
  # own message said "Please try again" and the identical manual retry
  # succeeded. Retry ONLY when an attempt failed AND emitted no URL: a deploy
  # that already published something is never re-run (a second run could
  # publish a different tree), so the WARN/FAIL classification below keeps its
  # exact meaning.
  deploy_max="${BOUCLE_DEPLOY_ATTEMPTS:-3}"
  # Validate BEFORE comparing: `[ "$x" -lt 1 ]` aborts the whole job under
  # `set -e` on a non-numeric value, and a 19+ digit value overflows the
  # comparison — it can read as negative, survive the lower clamp, and leave
  # the retry loop unbounded. One or two digits is the entire sane range.
  if ! [[ "$deploy_max" =~ ^[0-9]{1,2}$ ]]; then
    echo "WARN: BOUCLE_DEPLOY_ATTEMPTS='$deploy_max' is not a number — using 3" >&2
    deploy_max=3
  fi
  if [ "$deploy_max" -lt 1 ]; then
    echo "WARN: BOUCLE_DEPLOY_ATTEMPTS=0 would never deploy — using 1 (single shot)" >&2
    deploy_max=1
  fi
  if [ "$deploy_max" -gt 4 ]; then
    echo "WARN: BOUCLE_DEPLOY_ATTEMPTS=$deploy_max clamped to 4 — the worst case must fit the deploy job timeout (see LOOP.md)" >&2
    deploy_max=4
  fi

  # Backoff between attempts, in seconds, consumed left to right; the last
  # value repeats once the list is exhausted. Injectable so the test suite
  # never really sleeps.
  deploy_delays=(20 60)
  if [ -n "${BOUCLE_DEPLOY_RETRY_DELAYS:-}" ]; then
    read -r -a deploy_delays <<< "$BOUCLE_DEPLOY_RETRY_DELAYS"
    # A whitespace-only value yields an empty array, and expanding
    # `"${arr[@]}"` on one is an unbound-variable error under `set -u` before
    # bash 4.4 — never let the list reach the loop empty.
    if [ "${#deploy_delays[@]}" -eq 0 ]; then
      deploy_delays=(20 60)
    fi
    deploy_delays_ok=true
    for deploy_delay in "${deploy_delays[@]}"; do
      case "$deploy_delay" in
        '' | *[!0-9]*) deploy_delays_ok=false ;;
        *) if [ "$deploy_delay" -gt 300 ]; then deploy_delays_ok=false; fi ;;
      esac
    done
    if [ "$deploy_delays_ok" != "true" ]; then
      echo "WARN: BOUCLE_DEPLOY_RETRY_DELAYS='$BOUCLE_DEPLOY_RETRY_DELAYS' is not a list of seconds (0-300) — using 20 60" >&2
      deploy_delays=(20 60)
    fi
  fi

  # Wall-clock ceiling for the whole retry ladder, in seconds. The attempt
  # count alone is not a sufficient bound: the `deploy` job has its own timeout
  # (10 m in the GitLab template) and, with BOUCLE_DEPLOY_INLINE=true, it also
  # runs the build. A consumer whose nominal deploy is slow can therefore
  # exhaust the job timeout mid-attempt-2 — which turns a red deploy (log
  # dumped, FAIL classified, doctor escalates) into a killed job (no dump, no
  # classification). A retry is started only while elapsed + wait stays under
  # the budget; past it the job fails exactly like a single-shot deploy would.
  deploy_budget="${BOUCLE_DEPLOY_RETRY_BUDGET:-480}"
  if ! [[ "$deploy_budget" =~ ^[0-9]{1,4}$ ]]; then
    echo "WARN: BOUCLE_DEPLOY_RETRY_BUDGET='$deploy_budget' is not a number of seconds — using 480" >&2
    deploy_budget=480
  elif [ "$deploy_budget" -gt 3600 ]; then
    echo "WARN: BOUCLE_DEPLOY_RETRY_BUDGET=$deploy_budget clamped to 3600 — it MUST stay under the deploy job timeout" >&2
    deploy_budget=3600
  fi
  deploy_started=$(date +%s)

  # Opt-in per-attempt wall clock, in seconds; 0 (the default) disables it.
  # A deploy that HANGS — the provider accepted the connection and then went
  # silent — never returns an rc, so the retry gate below can never fire: the
  # job sits until the runner kills it, with no log dump and no FAIL
  # classification, and production stays on the previous build. Killing the
  # attempt turns the hang into an ordinary failure with no URL, which IS
  # retryable. Disabled by default because a ceiling set too low would kill a
  # slow but legitimate deploy; a consumer whose provider degrades this way opts
  # in (observed on a 199 s nominal deploy: hangs of 27 min and 14 min, and the
  # runner did not enforce the job's own `timeout: 10m`).
  deploy_attempt_timeout="${BOUCLE_DEPLOY_ATTEMPT_TIMEOUT:-0}"
  if ! [[ "$deploy_attempt_timeout" =~ ^[0-9]{1,5}$ ]]; then
    echo "WARN: BOUCLE_DEPLOY_ATTEMPT_TIMEOUT='$deploy_attempt_timeout' is not a number of seconds — using 0 (disabled)" >&2
    deploy_attempt_timeout=0
  elif [ "$deploy_attempt_timeout" -gt 3600 ]; then
    echo "WARN: BOUCLE_DEPLOY_ATTEMPT_TIMEOUT=$deploy_attempt_timeout clamped to 3600 — it MUST stay under the deploy job timeout" >&2
    deploy_attempt_timeout=3600
  fi

  deploy_attempt=0
  deploy_rc=0
  url=""
  while [ "$deploy_attempt" -lt "$deploy_max" ]; do
    deploy_attempt=$((deploy_attempt + 1))
    if [ "$deploy_attempt" -gt 1 ]; then
      echo "deploy: attempt $deploy_attempt/$deploy_max" >&2
      # Separator in the ARCHIVED log only: the URL is grepped from the
      # per-attempt log below, so this line can never be read as output.
      echo "--- deploy attempt $deploy_attempt/$deploy_max ---" >> "$deploy_log"
    fi
    # The attempt is a *condition*, not a bare command: under `set -e` a
    # non-zero deploy would abort the job before deploy_rc is captured and the
    # retry would never happen. `$?` in the else branch is the eval's status —
    # the `if`'s own status is not assigned until after the branch runs.
    if [ "$deploy_attempt_timeout" -gt 0 ]; then
      # Ceiling-on-an-attempt, by polling. The attempt stays a subshell of THIS
      # shell, so exported functions and the job-local BRANCH survive — `timeout
      # bash -c` would lose both. A detached watchdog sleeper was tried first
      # and replaced: killing its bash orphans the `sleep` child it sits in, and
      # that orphan keeps the caller's capture descriptors open — in a test
      # harness stdout then never reaches EOF and the whole run hangs. With
      # foreground polls there is nothing left to clean: bash reaps its exited
      # jobs itself, so `kill -0` flips to "gone" as soon as the attempt ends,
      # and `wait` returns the saved status. rc is forced to 124 (the
      # timeout(1) convention) to keep "killed at the ceiling" apart from an
      # ordinary non-zero exit.
      deploy_child_start=$SECONDS
      deploy_timed_out=false
      (eval "$BOUCLE_DEPLOY_CMD") > "$deploy_attempt_log" 2>&1 &
      deploy_child=$!
      while kill -0 "$deploy_child" 2> /dev/null; do
        if [ "$((SECONDS - deploy_child_start))" -ge "$deploy_attempt_timeout" ]; then
          deploy_timed_out=true
          echo "deploy: attempt $deploy_attempt killed after ${deploy_attempt_timeout}s (BOUCLE_DEPLOY_ATTEMPT_TIMEOUT)" >&2
          kill -TERM "$deploy_child" 2> /dev/null || true
          sleep 5 # grace: let a well-behaved attempt flush and exit on TERM
          kill -KILL "$deploy_child" 2> /dev/null || true
          break
        fi
        sleep 1
      done
      if wait "$deploy_child"; then
        deploy_rc=0
      else
        deploy_rc=$?
      fi
      if [ "$deploy_timed_out" = true ]; then
        deploy_rc=124
      fi
    elif (eval "$BOUCLE_DEPLOY_CMD") > "$deploy_attempt_log" 2>&1; then
      deploy_rc=0
    else
      deploy_rc=$?
    fi
    cat "$deploy_attempt_log" >> "$deploy_log"
    # Extract from THIS attempt's output alone: grepping the accumulated log
    # would let a later attempt inherit an earlier one's URL and report a
    # deploy that never published.
    url=$(grep -oE "$BOUCLE_DEPLOY_URL_REGEX" "$deploy_attempt_log" | head -1)
    if [ "$deploy_rc" -eq 0 ] || [ -n "$url" ]; then
      break
    fi
    echo "deploy: attempt $deploy_attempt/$deploy_max failed (rc=$deploy_rc, no URL emitted)" >&2
    if [ "$deploy_attempt" -lt "$deploy_max" ]; then
      deploy_delay=${deploy_delays[0]}
      if [ "${#deploy_delays[@]}" -gt 1 ]; then
        deploy_delays=("${deploy_delays[@]:1}")
      fi
      # Budget guard: never START an attempt that cannot finish inside the
      # deploy job timeout. Elapsed is measured from the first attempt, so it
      # covers the deploy runs and the waits alike.
      deploy_elapsed=$(($(date +%s) - deploy_started))
      if [ $((deploy_elapsed + deploy_delay)) -ge "$deploy_budget" ]; then
        echo "WARN: deploy retry budget exhausted (${deploy_elapsed}s elapsed + ${deploy_delay}s wait >= ${deploy_budget}s) — not starting attempt $((deploy_attempt + 1))/$deploy_max" >&2
        break
      fi
      echo "deploy: retrying in ${deploy_delay}s (transient provider failure)" >&2
      sleep "$deploy_delay"
    fi
  done
  # Observability: surface the deploy command output on EVERY run, not only
  # on failure (same contract as the worker preview deploy above). Attempts
  # are concatenated in order, so a retry sequence reads as one log.
  cat "$deploy_log" >&2
  rm -f "$deploy_attempt_log"
  if [ "$deploy_rc" -ne 0 ] && [ -n "$url" ]; then
    echo "WARN: deploy exited non-zero ($deploy_rc) but emitted a URL — proceeding (may be a partial deploy)" >&2
  fi
  if [ "$deploy_rc" -ne 0 ] && [ -z "$url" ]; then
    echo "FAIL: deploy exited $deploy_rc with no URL" >&2
    rm -f "$deploy_log"
    return 1
  fi
  rm -f "$deploy_log"

  # Assert: deployment URL returns 200 (production domain may not have DNS yet).
  if [ -z "$url" ]; then
    echo "FAIL: no deployment URL from deploy command" >&2
    return 1
  fi
  # Retry with exponential backoff — CDN edge propagation can lag.
  local deploy_ok attempt delay http_code
  deploy_ok=false
  attempt=0
  delay=5
  while [ "$attempt" -lt 6 ]; do
    attempt=$((attempt + 1))
    http_code=$(curl -sL -o /dev/null -w "%{http_code}" "$url" 2> /dev/null || echo "000")
    if [ "$http_code" = "200" ]; then
      echo "Deployment URL 200 OK (attempt $attempt/6)" >&2
      deploy_ok=true
      break
    fi
    if [ "$attempt" -lt 6 ]; then
      echo "Deployment URL returned $http_code (attempt $attempt/6) — retrying in ${delay}s..." >&2
      sleep "$delay"
      delay=$((delay * 2))
    fi
  done
  if [ "$deploy_ok" != "true" ]; then
    echo "FAIL: deployment URL $url not 200 after $attempt attempts (last code: $http_code)" >&2
    return 1
  fi
  echo "Deployed to $url (200 OK)" >&2
  echo "$url"
  return 0
}

# ── Cross-role variable forwarding ──────────────────────────────────────

# chain_to_role <issue_iid> <role> [var=value ...]
#
# Trigger the next role in the boucle loop via the forge trigger API.
# Always forwards BOUCLE_ISSUE=<issue_iid> and BOUCLE_ROLE=<role>.
# Extra variables are passed as var=value pairs (e.g.
#   chain_to_role "$BOUCLE_ISSUE" worker BOUCLE_ITERATION=2
# ).
#
# This is the single contract point for cross-role state forwarding.
# Previously each job hand-rolled its curl -F "variables[...]=..." calls,
# which led to missing variables (e.g. BOUCLE_ITERATION was not forwarded
# worker→reviewer, causing infinite loops at iteration 2).
#
# When <role> is empty, only BOUCLE_ISSUE is forwarded (used by triage
# re-triggers and bot-created issue launches where dispatch infers the role).
# Delegates to forge_trigger_role (GitLab: trigger/pipeline API with
# BOUCLE_TRIGGER_TOKEN; GitHub: workflow_dispatch API).
chain_to_role() {
  local issue_iid="$1" role="$2"
  shift 2
  forge_trigger_role "$issue_iid" "$role" "$@"
}
# ── S4: merge-conflict handling (worker retry first, human last) ──
# Parses rebase output, classifies the conflict. On conflict the merger
# FIRST re-triggers the worker (bounded by BOUCLE_MAX_ITERATIONS): the
# worker rebases onto the fresh default branch and re-implements the
# issue goal on top of whatever the sibling merged — it can conciliate
# semantic conflicts (it has the issue body + human amendments), where a
# blind rebase cannot. Only after the retry budget is exhausted does the
# loop escalate to the human with structured options.

# Pure parser: echo one line per conflicted path, format "- <path> (kind)".
boucle_parse_merge_conflicts() {
  local line kind file
  while IFS= read -r line; do
    case "$line" in
      *"CONFLICT (modify/delete):"*) kind="modify/delete" ;;
      *"CONFLICT (content):"*) kind="content (modify/modify)" ;;
      *"CONFLICT"*) kind="other" ;;
      *) continue ;;
    esac
    file=$(echo "$line" | sed 's/.*CONFLICT ([^)]*): //' | sed 's/^Merge conflict in //' | sed 's/ deleted in .*//' | sed 's/ modified in .*//')
    echo "- ${file} (${kind})"
  done <<< "$1"
}

boucle_escalate_merge_conflict() {
  local issue="$1" mr_iid="$2" default_branch="$3" rebase_out="$4"
  local conflicts parsed
  conflicts=$(boucle_parse_merge_conflicts "$rebase_out")
  [ -z "$conflicts" ] && conflicts="- (unclassified — see rebase output in the pipeline log)"

  # Resolve the ACTUAL worker branch name for the human-facing git commands
  # below: since lesson #70 it is boucle/<iid>-<slug>, not the bare protocol
  # key — `git checkout boucle/<iid>` would point at a branch that does not
  # exist. forge_mr_get may fail (or be absent in unit tests); fall back to
  # boucle_branch_name, which recomputes the same deterministic name the
  # worker used (and itself falls back to the bare name without a title).
  local branch
  branch=$(forge_mr_get "$mr_iid" 2> /dev/null | jq -r '.source_branch // .head.ref // empty' 2> /dev/null || echo "")
  [ -z "$branch" ] && branch=$(boucle_branch_name "$issue")

  # ── Conflict-retry budget ──────────────────────────────────────────
  # Count prior conflict-retries on this issue via the marker comment
  # `<!-- boucle:conflict-retry N -->` posted on each re-trigger. Bounded
  # by BOUCLE_CONFLICT_RETRIES (default 5): a semantic conflict is retried
  # by the WORKER (intelligent rebase + re-implementation on fresh master),
  # NOT escalated blindly — the worker can conciliate amendments that a
  # blind git rebase cannot (observed on a consumer 2026-08: sibling
  # issues #69/#71 diverged on the same component; the worker could have
  # re-implemented on top of the merged sibling instead of escalating).
  # Note: the worker ALSO has its own rebase-conflict retry loop
  # (iteration N/MAX), so the effective attempts are the product of both
  # loops — 5 merger retries is the observed sweet spot.
  local max_retries="${BOUCLE_CONFLICT_RETRIES:-5}"
  local retry_count=0 conflict_notes
  conflict_notes=$(forge_issue_notes "$issue" 2> /dev/null || echo "[]")
  retry_count=$(echo "$conflict_notes" | jq -r '[.[] | select(.body | contains("<!-- boucle:conflict-retry"))] | length' 2> /dev/null || echo 0)
  retry_count="${retry_count:-0}"

  if [ "$retry_count" -lt "$max_retries" ]; then
    local retry_n=$((retry_count + 1))
    local retry_body
    retry_body="🔄 **Merge conflict — re-triggering worker (retry ${retry_n}/${max_retries})**

The rebase onto \`$default_branch\` conflicted on:

$conflicts

The worker is being re-triggered to rebase onto the fresh \`$default_branch\` and re-implement the issue goal on top of the merged work (it can conciliate semantic conflicts with the issue body + human amendments). Escalation to a human happens only after ${max_retries} failed conflict-retries.

<!-- boucle:conflict-retry ${retry_n} -->"
    # Note BEFORE the re-trigger — never a silent transition.
    if ! forge_issue_note "$issue" "$retry_body"; then
      echo "FAIL: conflict-retry note could not be posted on issue #$issue — NOT re-triggering (retry instead of muting)." >&2
      return 1
    fi
    set_boucle_label "$issue" "boucle:todo" "boucle::status::bot"
    echo "→ #$issue: merge conflict — re-triggering worker (retry ${retry_n}/${max_retries}) with conflict feedback." >&2
    # Forward the conflicted paths so the worker knows what collided.
    chain_to_role "$issue" "worker" "BOUCLE_ITERATION=$retry_n" "BOUCLE_CONFLICT_FEEDBACK=$(echo "$conflicts" | tr '\n' ';')"
    return 0
  fi

  # ── Retry budget exhausted → human escalation ──────────────────────
  local body
  body="⚠️ **Merge conflict — human intervention required**

Issue #$issue ($(forge_mr_ref "$mr_iid"), branch \`$branch\`) cannot be merged automatically: the rebase onto \`$default_branch\` hit a **semantic conflict** that ${max_retries} worker conflict-retries could not resolve. The loop is **paused** on this issue and it is assigned to you.

**Classification** : detected from the rebase output (modify/delete = this branch deletes a file the default branch has modified, or vice versa).

**Conflicted paths** :
$conflicts

**What I did** : rebased onto $default_branch → conflict → aborted (branch preserved, nothing lost). Re-triggered the worker ${max_retries} time(s) to re-implement on fresh $default_branch; the conflict persists.

**Manual options** :
1. **Resolve on the branch, then re-run the merger** :
   \`git checkout $branch && git fetch origin $default_branch && git rebase origin/$default_branch\`
   — take this branch's version of each conflicted file, or the default branch's (\`git checkout origin/$default_branch -- <file>\`), then
   \`git add -A && git rebase --continue && git push --force-with-lease origin $branch\`
   and restore \`boucle:approval\` (the merger will pick it up).
2. **Let the worker re-plan against fresh $default_branch** (if the issue's goal still stands): set \`boucle:todo\` + \`boucle::status::bot\` — the worker re-baselines and implements the goal on top of the current $default_branch.
3. **Close the issue** if obsolete or contradictory with changes already on $default_branch ($(forge_mr_ref "$mr_iid") closes with it).

The loop is paused on #$issue until you decide."
  # Note BEFORE the terminal label — never a muted boucle:human. Observed on
  # a consumer 2026-08: the label flipped to boucle:human while the note POST
  # was silently swallowed; the human saw a state, no message. If the note
  # cannot be posted, abort WITHOUT escalating — the loop retries instead of
  # stranding a mute escalation.
  if ! forge_issue_note "$issue" "$body"; then
    echo "FAIL: merge-conflict escalation note could not be posted on issue #$issue — NOT escalating to boucle:human (retry instead of muting)." >&2
    return 1
  fi
  set_boucle_label "$issue" "boucle:human" "boucle::status::human"
}

# ── File-impact marker parsing (file gate, MR 1) ──────────────────────
# parse_files_marker <notes_json> — extract the paths from the newest
# `<!-- boucle:files v=1 paths=... -->` marker note.
#
# Pure parser (no forge calls). Input: a JSON array of notes as returned by
# forge_issue_notes (each note has .body and .created_at). Behavior:
#   - Find notes whose body contains the files marker.
#   - Among matching notes, pick the NEWEST by created_at (handles duplicate
#     markers from a failed update — F5).
#   - Extract the comma-separated `paths=` value and echo it.
#   - Malformed marker (no paths=, empty) → echo empty.
#   - No matching note → echo empty.
# Fail-open by construction: an unreadable/absent marker yields empty, which
# the caller treats as "no claim = no gate".
parse_files_marker() {
  local notes_json="$1"
  [ -n "$notes_json" ] || return 0
  local marker_body
  marker_body=$(printf '%s' "$notes_json" \
    | jq -r '[.[] | select(.body | contains("<!-- boucle:files v=1"))] | sort_by(.created_at) | last | .body // empty' \
      2> /dev/null || echo "")
  [ -n "$marker_body" ] || return 0
  local paths
  paths=$(printf '%s' "$marker_body" \
    | grep -oE 'paths=[^ >]+' | head -1 | cut -d= -f2)
  # Filter to safe path characters only (drops malformed junk). A trailing
  # comma from a malformed marker is harmless — the caller's for-loop skips
  # empty entries.
  paths=$(printf '%s' "$paths" | grep -oE '[A-Za-z0-9_./-]+' | paste -sd, -)
  printf '%s' "$paths"
}

# ── Recurring-theme marker parsing (non-blocking semantic link) ───────
# parse_recurring_marker <notes_json> [self_iid] — extract the refs from the
# newest `<!-- boucle:recurring v=1 refs=N,M -->` marker. Mirrors
# parse_files_marker.
#
# self_iid (optional): the issue the marker is read for. Recurring means a
# PRIOR issue of the same class, so a ref equal to the issue itself is a
# self-reference and is dropped — otherwise an issue whose triage named
# itself is flagged recurring (context tag + worker nudge) for nothing.
parse_recurring_marker() {
  local notes_json="$1" self_iid="${2:-}"
  [ -n "$notes_json" ] || return 0
  local marker_body
  marker_body=$(printf '%s' "$notes_json" \
    | jq -r '[.[] | select(.body | contains("<!-- boucle:recurring v=1"))] | sort_by(.created_at) | last | .body // empty' \
      2> /dev/null || echo "")
  [ -n "$marker_body" ] || return 0
  local refs
  refs=$(printf '%s' "$marker_body" \
    | grep -oE 'refs=[0-9,]+' | head -1 | cut -d= -f2)
  refs=$(printf '%s' "$refs" | grep -oE '[0-9]+' | paste -sd, -)
  if [ -n "$self_iid" ] && [ -n "$refs" ]; then
    refs=$(printf '%s\n' "$refs" | tr ',' '\n' | grep -vxF "$self_iid" | paste -sd, -)
  fi
  printf '%s' "$refs"
}

# ── Impacts marker parsing (deterministic CI gate — LESSONS.yml #104) ────
# parse_impacts_marker <notes_json> — extract the comma-separated `kinds`
# value from the newest `<!-- boucle:impacts v=1 kinds=... -->` marker in
# the final triage comment. Mirrors parse_files_marker. The closed set is
# all lowercase hyphenated (architecture, data-model, process,
# state-machine, data-flow, deployment, ui, ux, design, none), so the
# sanitizer keeps only lowercase letters, hyphens and commas. Returns
# empty if no marker found (fail-open — the caller treats empty as "no
# impacts declared = nothing to check").
parse_impacts_marker() {
  local notes_json="$1"
  [ -n "$notes_json" ] || return 0
  local marker_body
  marker_body=$(printf '%s' "$notes_json" \
    | jq -r '[.[] | select(.body | contains("<!-- boucle:impacts v=1"))] | sort_by(.created_at) | last | .body // empty' \
      2> /dev/null || echo "")
  [ -n "$marker_body" ] || return 0
  local kinds
  kinds=$(printf '%s' "$marker_body" \
    | grep -oE 'kinds=[^ >]+' | head -1 | cut -d= -f2)
  kinds=$(printf '%s' "$kinds" | grep -oE '[a-z,-]+' | paste -sd, -)
  printf '%s' "$kinds"
}

# ── Diagram marker parsing (deterministic CI gate — LESSONS.yml #104) ─────
# parse_diagram_marker <notes_json> — extract the comma-separated `types`
# value from the newest `<!-- boucle:diagram v=1 types=... -->` marker in
# the final triage comment. Mirrors parse_files_marker. Mermaid block types
# are camelCase (erDiagram, stateDiagram-v2), so the sanitizer keeps
# uppercase/lowercase letters, hyphens and commas. Returns empty if no
# marker found (fail-open).
parse_diagram_marker() {
  local notes_json="$1"
  [ -n "$notes_json" ] || return 0
  local marker_body
  marker_body=$(printf '%s' "$notes_json" \
    | jq -r '[.[] | select(.body | contains("<!-- boucle:diagram v=1"))] | sort_by(.created_at) | last | .body // empty' \
      2> /dev/null || echo "")
  [ -n "$marker_body" ] || return 0
  local types
  types=$(printf '%s' "$marker_body" \
    | grep -oE 'types=[^ >]+' | head -1 | cut -d= -f2)
  types=$(printf '%s' "$types" | grep -oE '[A-Za-z,-]+' | paste -sd, -)
  printf '%s' "$types"
}

# ── Worker rebase-conflict handling (agent-first) ─────────────────────
# Called when `git rebase origin/$CI_DEFAULT_BRANCH` fails inside the
# worker job (setup + pre-build stages). Two modes:
#
#  - Conflict-retry run (BOUCLE_CONFLICT_FEEDBACK set — the merger
#    re-triggered this run after a semantic conflict, see
#    boucle_escalate_merge_conflict): hand the CONFLICTED TREE to the
#    agent instead of aborting. bin/jc's worker prompt injects the
#    conflict context + the supersession rule ("take the default branch's
#    version as the base; if the goal is already covered by the default
#    branch, say so instead of duplicating"). The agent edits the files
#    and `git add`s the resolutions ONLY — the job completes the rebase
#    (continue/skip loop handles empty commits when a resolution makes a
#    commit a no-op). A blind abort+retry can NEVER resolve a semantic
#    conflict — the agent must see the tree (observed on a consumer:
#    5 mechanical retries, zero agent runs).
#
#  - Any other run: bounded abort → re-trigger → escalate (unchanged).
#
# $1: the re-trigger note text with a {ITER} placeholder for the
#     "iteration N/MAX" suffix. Uses the job env: BOUCLE_ISSUE,
#     BOUCLE_ITERATION, BOUCLE_MAX_ITERATIONS, CI_PROJECT_ID,
#     BOUCLE_DEFAULT_BRANCH, BOUCLE_HOME, BOUCLE_CONFLICT_FEEDBACK.
#     Exits the job on the retry/escalate paths.

# ── Dependency gate (lesson #49) ──────────────────────────────────────
# Called by dispatch AND triage (the "ready" path) before chaining the
# worker: an issue whose `## Depends on` deps are still open must park at
# boucle:blocked, never start. Returns 0 (ready) or 1 (blocked — note
# posted + boucle:blocked set). Fail-open: unreadable description or no
# deps → ready. Lives in lib/boucle.sh so EVERY job that calls it gets
# the definition — an inline def in the dispatch job left the triage job
# calling an undefined function: bash "command not found" (exit 127),
# `if ! cmd` → true → the "blocked" branch fired and the worker was
# NEVER chained (observed on a consumer 2026-08: the re-queued issue
# stayed at boucle:todo with no worker pipeline).
check_dependencies_and_gate() {
  local iid="$1"
  local desc deps_iids dep_iid dep_state open_deps
  desc=$(glab api --hostname "$BOUCLE_FORGE_HOST" "/projects/$CI_PROJECT_ID/issues/$iid" 2> /dev/null \
    | jq -r '.description // empty' 2> /dev/null || echo "")
  [ -z "$desc" ] && return 0 # can't check → don't block (fail open)
  deps_iids=$(parse_depends_on "$desc" 2> /dev/null || echo "")
  [ -z "$deps_iids" ] && return 0 # no deps (or parser unavailable) → not blocked
  open_deps=""
  for dep_iid in $(echo "$deps_iids" | tr ',' ' '); do
    dep_state=$(glab api --hostname "$BOUCLE_FORGE_HOST" "/projects/$CI_PROJECT_ID/issues/$dep_iid" 2> /dev/null \
      | jq -r '.state // "unknown"' 2> /dev/null || echo "unknown")
    if [ "$dep_state" != "closed" ]; then
      open_deps="${open_deps:+$open_deps,}#$dep_iid ($dep_state)"
    fi
  done
  if [ -n "$open_deps" ]; then
    echo "[boucle] #$iid blocked — waiting on deps: $open_deps"
    # Set boucle:blocked (replaces any boucle:todo). Preserve non-boucle labels.
    set_boucle_label "$iid" "boucle:blocked" "boucle::status::bot"
    # Post explanatory note (idempotent-ish: the unblock path will post a
    # follow-up when deps clear). Use a marker so the note is identifiable.
    local human_list
    human_list=$(echo "$deps_iids" | sed 's/,/, #/g; s/^/#/')
    local blocked_body
    blocked_body=$(printf '⏳ Blocked on sibling sub-issue(s): %s. The worker will start automatically once all of them are closed.\n\n<!-- boucle:blocked v=1 iids=%s -->' "$human_list" "$deps_iids")
    glab api --hostname "$BOUCLE_FORGE_HOST" -X POST "/projects/$CI_PROJECT_ID/issues/$iid/notes" \
      -f body="$blocked_body" > /dev/null 2>&1 || true
    return 1
  fi
  return 0
}

# ── Worker rebase-conflict handling (agent-first) ─────────────────────
# Called when `git rebase origin/$CI_DEFAULT_BRANCH` fails inside the
# worker job (setup + pre-build stages). Two modes:
#
#  - Conflict-retry run (BOUCLE_CONFLICT_FEEDBACK set — the merger
#    re-triggered this run after a semantic conflict, see
#    boucle_escalate_merge_conflict): hand the CONFLICTED TREE to the
#    agent instead of aborting. bin/jc's worker prompt injects the
#    conflict context + the supersession rule ("take the default branch's
#    version as the base; if the goal is already covered by the default
#    branch, say so instead of duplicating"). The agent edits the files
#    and `git add`s the resolutions — it may also complete the rebase
#    itself (cascading conflicts on later commits get the same judgment).
#    A blind abort+retry can NEVER resolve a semantic conflict — the
#    agent must see the tree (observed on a consumer: 5
#    mechanical retries, zero agent runs).
#
#  - Any other run: bounded abort → re-trigger → escalate (unchanged).
#
# $1: the re-trigger note text with a {ITER} placeholder for the
#     "iteration N/MAX" suffix. Uses the job env: BOUCLE_ISSUE,
#     BOUCLE_ITERATION, BOUCLE_MAX_ITERATIONS, CI_PROJECT_ID,
#     BOUCLE_DEFAULT_BRANCH, BOUCLE_HOME, BOUCLE_CONFLICT_FEEDBACK.
#     Exits the job on the retry/escalate paths.
boucle_worker_rebase_conflict() {
  local retry_note="$1"
  local iteration="${BOUCLE_ITERATION:-1}"
  local max_iter="${BOUCLE_MAX_ITERATIONS:-5}"
  # Capture the conflicted paths BEFORE any abort clears them — the retry
  # below forwards them as BOUCLE_CONFLICT_FEEDBACK so the NEXT worker run
  # switches to agent-first resolution.
  local conflict_paths
  conflict_paths=$(git diff --name-only --diff-filter=U 2> /dev/null | tr '\n' ';')
  [ -z "$conflict_paths" ] && conflict_paths="unclassified"

  # ── Conflict-retry run: let the agent resolve the conflicted tree ──
  if [ -n "${BOUCLE_CONFLICT_FEEDBACK:-}" ]; then
    echo "[boucle] conflict-retry run — handing the conflicted tree to the agent (BOUCLE_CONFLICT_FEEDBACK)."
    # The agent's exit code is NOT the verdict — the tree state is (it may
    # exhaust its step budget right after resolving, or complete the rebase
    # itself). Loop: agent resolves → continue → if a LATER commit of the
    # rebase hits a NEW conflict, hand the tree back to the agent again
    # (cascading conflicts on subsequent commits need the same judgment).
    local attempt s resolved=false
    for attempt in 1 2 3; do
      if git status --porcelain | grep -qE '^(UU|AA|DD|AU|UA|DU|UD)'; then
        if [ "$attempt" -gt 1 ]; then
          echo "[boucle] rebase --continue hit a new conflict — re-running the agent (attempt $attempt/3)."
        fi
        # Bounded per invocation: the resolve must be DECISIVE (inspect,
        # pick a side, continue), not open-ended — a slow agent eats the
        # whole 30m job timeout before the worker's build/push. A kill
        # (exit 124) is fine if the tree is already clean — the tree state
        # below is the verdict.
        timeout "${BOUCLE_CONFLICT_RESOLVE_TIMEOUT:-420}" "$BOUCLE_HOME/bin/jc" worker \
          || echo "WARN: conflict-resolution agent exited non-zero (or timed out) — checking the tree state..."
        if git status --porcelain | grep -qE '^(UU|AA|DD|AU|UA|DU|UD)'; then
          echo "FAIL: conflict markers remain after the agent (attempt $attempt/3) — aborting" >&2
          break
        fi
      fi
      for s in $(seq 1 30); do
        if [ ! -d .git/rebase-merge ] && [ ! -d .git/rebase-apply ]; then
          resolved=true
          break 2
        fi
        if GIT_EDITOR=true git rebase --continue > /dev/null 2>&1; then
          continue
        fi
        if git status --porcelain | grep -qE '^(UU|AA|DD|AU|UA|DU|UD)'; then
          break # new conflict → outer loop re-runs the agent
        fi
        if ! GIT_EDITOR=true git rebase --skip > /dev/null 2>&1; then
          echo "FAIL: rebase cannot continue or skip — aborting" >&2
          break 2
        fi
      done
      if [ "$resolved" = "true" ]; then
        break
      fi
    done
    if [ "$resolved" = "true" ]; then
      echo "[boucle] rebase completed after agent resolution."
      return 0
    fi
    git rebase --abort 2> /dev/null || true
  else
    echo "[boucle] Rebase conflicted — aborting, preserving prior worker commits." >&2
    git rebase --abort 2> /dev/null || true
  fi

  # ── Bounded fallback: re-trigger (iter < MAX) or escalate to human ──
  if [ "$iteration" -lt "$max_iter" ]; then
    local issue_state
    issue_state=$(forge_issue_get "$BOUCLE_ISSUE" 2> /dev/null | jq -r '.state // "unknown"' 2> /dev/null || echo "unknown")
    if [ "$issue_state" = "closed" ]; then
      echo "boucle: issue #$BOUCLE_ISSUE is closed — not re-triggering worker after rebase conflict (no-op on closed issue)"
      exit 1
    fi
    local note
    note=$(printf '%s' "$retry_note" | sed "s/{ITER}/$((iteration + 1))\/$max_iter/")
    echo "Re-triggering worker (iteration $((iteration + 1))/$max_iter) — the next run preserves prior worker commits and re-bases again." >&2
    set_boucle_label "$BOUCLE_ISSUE" "boucle:todo" "boucle::status::bot"
    forge_issue_note "$BOUCLE_ISSUE" "$note" > /dev/null 2>&1 || true
    chain_to_role "$BOUCLE_ISSUE" "worker" "BOUCLE_ITERATION=$((iteration + 1))" "BOUCLE_CONFLICT_FEEDBACK=$conflict_paths"
  else
    echo "Escalating to human (boucle:human) — iteration cap ($max_iter) reached after repeated rebase conflicts." >&2
    # Note BEFORE the terminal label — never a muted boucle:human.
    if ! forge_issue_note "$BOUCLE_ISSUE" "⚠️ Worker could not rebase onto $BOUCLE_DEFAULT_BRANCH (conflict) after $max_iter attempts. Master keeps advancing. Human intervention needed."; then
      echo "FAIL: escalation note could not be posted on issue #$BOUCLE_ISSUE — NOT escalating to boucle:human (retry instead of muting)." >&2
      exit 1
    fi
    set_boucle_label "$BOUCLE_ISSUE" "boucle:human" "boucle::status::human"
  fi
  exit 1
}

# ── Shallow-clone depth fix for rebases ─────────────────────────────────
# CI clones are shallow (GIT_DEPTH default 20; the merger CI comment says
# --depth=1). Once the default branch advances past the depth, the merge
# base between boucle/<iid> and origin/<default> sits BEYOND the shallow
# boundary and `git rebase origin/<default>` fails with CONFLICT (add/add)
# on EVERY file — "Rebasing (1/N)" then a wall of Auto-merging + add/add
# conflicts — even when the server-side merge is trivially mergeable
# (observed on a consumer, 2026-08: 3 worker rebase attempts + 1 merger attempt
# all failed this way and the issue escalated to boucle:human). Call this
# AFTER `git fetch origin <refs>` and BEFORE `git rebase`.
boucle_deepen_rebase_fetch() {
  if [ -f .git/shallow ]; then
    echo "[boucle] Shallow clone detected — deepening so rebase can find the merge base..."
    git fetch --unshallow origin 2> /dev/null \
      || git fetch --deepen=1000 origin 2> /dev/null \
      || echo "[boucle] WARN: could not deepen the clone — rebase may fail with add/add conflicts."
  fi
}

# ── Freeride mode helpers ────────────────────────────────────────────────
# has_llm_config, is_freeride_mode, freeride_providers and
# inject_freeride_thinking live in lib/freeride.sh (sourced above) — the
# single source of truth shared with bin/jc, bin/setup and bin/doctor. The
# hand-copied key list that used to sit here drifted from bin/jc's catalog
# the moment a provider was added; it is gone on purpose.

# ── Retro — dogfood self-improvement (#139) ──────────────────────────────
#
# boucle measures every loop (health.jsonl, the metrics branch, escalation
# diagnostics) and learns from none of it beyond the local LESSONS.yml. The
# retro is the missing return path: a bounded analyst role reads a WINDOW of
# past runs and proposes improvements UPSTREAM (BOUCLE_UPSTREAM_REPO), while
# consumers keep their identity out of the contribution entirely.
#
# Anonymisation is CODE, not prompt discipline (LESSONS.yml lesson #38). The
# digest handed to the retro agent is scrubbed BEFORE the model sees it, and
# every body posted upstream passes through the same filter. A prompt that
# says "be anonymous" is a suggestion; retro_scrub is the authority.
#
# Trigger state is ONE append-only log, retros.jsonl on the metrics branch —
# zero runner state, same principle as the schedule dedup. The days backstop
# keeps the trigger alive on an inactive repo and when a forge API is flaky
# (the merge count fails CLOSED; the backstop needs no API at all).

BOUCLE_RETRO_FILE="${BOUCLE_RETRO_FILE:-retros.jsonl}"

# retro_enabled
#
# Is the retro on? Default yes; opt OUT with BOUCLE_RETRO_ENABLED=false (also
# accepts 0/no/off, any case). Deliberately opt-out and deliberately not
# `= "true"`: only an explicitly falsy value disables, so a consumer who sets
# =1 to be helpful does not silently get the opposite of what they asked for.
retro_enabled() {
  case "$(printf '%s' "${BOUCLE_RETRO_ENABLED:-true}" | tr '[:upper:]' '[:lower:]')" in
    false | 0 | no | off) return 1 ;;
    *) return 0 ;;
  esac
}

# _retro_remote_host <url> — the host of a git remote URL, or "" when the
# value carries no host (a bare "owner/repo"). Handles https://, ssh://,
# scp-like git@host:path and an optional :port.
_retro_remote_host() {
  local url="${1:-}"
  url="${url#*://}"
  url="${url#*@}"
  case "$url" in
    *:[0-9]*/*) printf '%s\n' "${url%%:*}" ;;
    *:*) printf '%s\n' "${url%%:*}" ;;
    */*) printf '%s\n' "${url%%/*}" ;;
  esac
}

# _retro_remote_path <url> — the owner/repo path of a git remote URL,
# keeping any .git suffix. Prints nothing when there is no host/path split.
_retro_remote_path() {
  local url="${1:-}"
  url="${url#*://}"
  url="${url#*@}"
  case "$url" in
    *:[0-9]*/*) printf '%s\n' "${url#*:[0-9]*/}" ;;
    *:*) printf '%s\n' "${url#*:}" ;;
    */*) printf '%s\n' "${url#*/}" ;;
  esac
}

# _retro_repo_from_remote <value>
#
# Normalise a git remote URL — or a GITHUB_REPOSITORY / BOUCLE_PROJECT_PATH
# value — to "owner/repo" (no .git). A bare "owner/repo" is returned as-is;
# anything not URL-shaped MUST NOT be host-stripped, or "owner/repo" would
# degrade to "repo" and compare equal to nothing.
_retro_repo_from_remote() {
  local url="${1:-}"
  local cleaned="${url%.git}"
  case "$cleaned" in
    *://* | *@* | *:[0-9]*/* | *:*) ;;
    *)
      printf '%s\n' "$cleaned"
      return 0
      ;;
  esac
  cleaned=$(_retro_remote_path "$url")
  printf '%s\n' "${cleaned%.git}"
}

# _retro_is_upstream_repo
#
# True when the current repository IS BOUCLE_UPSTREAM_REPO. Every identity
# signal available is compared: GITHUB_REPOSITORY, BOUCLE_PROJECT_PATH,
# BOUCLE_PROJECT_ID (GitLab ids are numeric and simply never match the
# upstream slug) and the origin remote URL. ONE definition of "self", shared
# by the T2 auto-detection and the self-targeting token fallback below.
_retro_is_upstream_repo() {
  local upstream="${BOUCLE_UPSTREAM_REPO:-ankaboot-source/boucle}"
  local candidate slug
  for candidate in \
    "${GITHUB_REPOSITORY:-}" \
    "${BOUCLE_PROJECT_PATH:-}" \
    "${BOUCLE_PROJECT_ID:-}"; do
    [ -n "$candidate" ] || continue
    slug=$(_retro_repo_from_remote "$candidate")
    [ "$slug" = "$upstream" ] && return 0
  done
  local origin
  origin=$(git remote get-url origin 2> /dev/null || echo "")
  if [ -n "$origin" ]; then
    slug=$(_retro_repo_from_remote "$origin")
    [ "$slug" = "$upstream" ] && return 0
  fi
  return 1
}

# retro_contribute_enabled
#
# T2: may this repo open a PR on the upstream, with the consumer's identity?
#
#   explicit true / 1 / yes / on   → yes
#   explicit false / 0 / no / off  → no
#   auto (default), unset, typo    → yes ONLY when the current repo IS the
#     upstream (BOUCLE_UPSTREAM_REPO) — see _retro_is_upstream_repo. A
#     consumer therefore never contributes by default, and an explicit CI
#     variable overrides either way.
retro_contribute_enabled() {
  retro_enabled || return 1
  case "$(printf '%s' "${BOUCLE_RETRO_CONTRIBUTE:-auto}" | tr '[:upper:]' '[:lower:]')" in
    true | 1 | yes | on) return 0 ;;
    false | 0 | no | off) return 1 ;;
  esac
  _retro_is_upstream_repo
}

# retro_upstream_token
#
# The token the retro posts upstream with. BOUCLE_UPSTREAM_TOKEN always wins.
#
# Fallback — DELIBERATELY narrow: when the current repo IS the upstream repo
# AND the forge is GitHub, BOUCLE_TOKEN is used. The engine (dogfood, T2
# auto=true) would otherwise need a second PAT for its OWN repository, and a
# self-targeting PAT is exactly what a human contributor to their own repo
# uses. A consumer is unaffected: its BOUCLE_TOKEN is scoped to its own repo
# and _retro_is_upstream_repo is false there, so the token is never even
# considered. On GitLab the fallback NEVER applies — BOUCLE_TOKEN is a GitLab
# token, not a GitHub credential.
retro_upstream_token() {
  if [ -n "${BOUCLE_UPSTREAM_TOKEN:-}" ]; then
    printf '%s\n' "$BOUCLE_UPSTREAM_TOKEN"
    return 0
  fi
  [ "${BOUCLE_FORGE:-}" = "github" ] || return 1
  _retro_is_upstream_repo || return 1
  [ -n "${BOUCLE_TOKEN:-}" ] || return 1
  printf '%s\n' "$BOUCLE_TOKEN"
}

# retro_upstream_ready
#
# Can this run actually reach the upstream? Enabled AND a non-empty token
# (retro_upstream_token, so the engine's self-targeting fallback counts).
# Absence is not an error: the retro is skipped cleanly (fail-open), and
# `bin/doctor --audit` is where the consumer is told about it — an advisory,
# never a WARN on every sweep.
retro_upstream_ready() {
  retro_enabled || return 1
  [ -n "$(retro_upstream_token 2> /dev/null)" ]
}

# retro_llm_ready
#
# Can the retro agent start at all? Mirror bin/jc's ensure_jcode_config
# resolution exactly (#157): the env pair, any freeride provider key, or a
# pre-installed config.toml. A repo with retro enabled but no usable LLM
# config used to chain the retro on EVERY sweep and crash the job on
# `no jcode config` — a red job every 10 minutes, forever, with the trigger
# state never advancing. Skipping BEFORE the chain/invocation turns that into
# ONE doctor --audit advisory.
#
# The freeride key names are READ FROM lib/freeride.sh at runtime (the
# catalog's `name|url|KEY|...` lines): a second, hand-copied list here would
# drift the moment a provider is added. A missing/unreadable catalog fails
# CLOSED — guessing provider keys is how the original bug class happened.
# `bin/jc` is read too, as a migration shim: during the bin/update window an
# older consumer still carries the catalog there, and the readiness check
# must not go dark mid-transition.
retro_llm_ready() {
  # (a) explicit env pair — the standard consumer/dogfood path.
  if [ -n "${BOUCLE_LLM_BASE_URL:-}" ] && [ -n "${BOUCLE_LLM_API_KEY:-}" ]; then
    return 0
  fi
  local catalog_file="${BOUCLE_HOME:-.}/lib/freeride.sh"
  local legacy_catalog_file="${BOUCLE_HOME:-.}/bin/jc"
  # Fail CLOSED when NO catalog is readable at all: guessing provider keys is
  # exactly how the original bug class happened — and a config.toml on disk
  # must not rescue a repo whose catalog is missing.
  if [ ! -r "$catalog_file" ] && [ ! -r "$legacy_catalog_file" ]; then
    return 1
  fi
  # (b) any freeride provider key, from the single-sourced catalog in
  # lib/freeride.sh. The pipe-anchored extraction picks the catalog COLUMN
  # only: a bare BOUCLE_FALLBACK_API_KEY does NOT make a usable config —
  # ensure_jcode_config writes a fallback profile only alongside the primary
  # pair, so counting it here would re-create the red-job-per-sweep bug.
  local key_var
  while IFS= read -r key_var; do
    [ -n "$key_var" ] || continue
    if [ -n "${!key_var:-}" ]; then
      return 0
    fi
  done < <(
    {
      [ -r "$catalog_file" ] && grep -oE '[|]BOUCLE_[A-Z]+_API_KEY[|]' "$catalog_file" 2> /dev/null
      [ -r "$legacy_catalog_file" ] && grep -oE '[|]BOUCLE_[A-Z]+_API_KEY[|]' "$legacy_catalog_file" 2> /dev/null
    } | tr -d '|' | sort -u
  )
  # (c) a pre-installed config on the runner (local dev / legacy installs).
  [ -f "${JCODE_HOME:-$HOME/.jcode}/config.toml" ]
}

# retro_dry_run
#
# Analyse and log only — no post, no PR, no issue. For consumer tests and
# first installs. Default false; only explicit true spellings enable it.
retro_dry_run() {
  case "$(printf '%s' "${BOUCLE_RETRO_DRY_RUN:-false}" | tr '[:upper:]' '[:lower:]')" in
    true | 1 | yes | on) return 0 ;;
    *) return 1 ;;
  esac
}

# retro_force
#
# Operator escape hatch: run the retro NOW even when the merged-PR / days
# window has not elapsed. The stage skips its threshold re-check when this is
# set; the DOCTOR's chain condition never reads it, so FORCE can never make
# the periodic trigger fire early — it only lets an explicitly dispatched
# retro job proceed. Default false; explicit true spellings only.
retro_force() {
  case "$(printf '%s' "${BOUCLE_RETRO_FORCE:-false}" | tr '[:upper:]' '[:lower:]')" in
    true | 1 | yes | on) return 0 ;;
    *) return 1 ;;
  esac
}

# retro_scrub — stdin → stdout deterministic anonymiser.
#
# Replace the consumer's identity strings with generics before the data
# reaches the model AND before any body reaches an upstream API:
#
#   project id/name/path (CI_*/BOUCLE_PROJECT_*)   → [consumer]
#   the origin remote's path                      → [consumer]
#   the origin remote's host, forge hosts         → [host]
#   bot / human usernames                         → [user]
#   e-mail addresses                              → [email]
#   boucle/<digits>-<slug> branch prefixes        → boucle/N-
#
# Deliberate properties:
#   * the upstream host is EXEMPT (github.com): a link to
#     https://github.com/ankaboot-source/boucle/issues/139 is legitimate, and
#     blanket-replacing the forge host would rewrite every upstream reference.
#   * replacements are LITERAL (awk index, like scrub_agent_log): identity
#     values must never be interpreted as regexes.
#   * longest value first: replacing a short project NAME before a longer
#     PATH would leave "group/sub/[consumer]" behind.
#   * values shorter than 3 chars are skipped — replacing them would shred
#     unrelated words (an id "7" appears everywhere).
#   * deterministic: same input and environment → same output.
#
# Best-effort: when no temp dir can be created, pass the stream through
# unchanged rather than failing the caller.
retro_scrub() {
  local tmp pairs
  tmp=$(mktemp -d 2> /dev/null) || {
    cat
    return 0
  }
  pairs="$tmp/pairs"
  : > "$pairs"

  # N1: when the repo IS the upstream, the repo's own identity IS the
  # upstream's identity — rewriting "ankaboot-source/boucle" into [consumer]
  # in a dogfood post would mangle the very references it must carry.
  # Non-repo identity (usernames, e-mails, branch prefixes, live URLs) is
  # still scrubbed; only values equal to the upstream slug are exempt.
  local upstream_slug="${BOUCLE_UPSTREAM_REPO:-ankaboot-source/boucle}"
  local exempt_self=0
  if _retro_is_upstream_repo; then
    exempt_self=1
  fi

  # Project identity. Only through these loops, so the minimum-length rule
  # and the tag choice stay in one place.
  local v
  for v in \
    "${CI_PROJECT_ID:-}" "${CI_PROJECT_NAME:-}" "${CI_PROJECT_PATH:-}" \
    "${BOUCLE_PROJECT_ID:-}"; do
    [ -n "$v" ] || continue
    if [ "$exempt_self" = 1 ] && [ "$v" = "$upstream_slug" ]; then
      continue
    fi
    [ "${#v}" -ge 3 ] && printf '%s\t[consumer]\n' "$v" >> "$pairs"
  done

  # Usernames.
  for v in \
    "${BOUCLE_BOT_USERNAME:-}" "${GITLAB_USER_LOGIN:-}" "${GITHUB_ACTOR:-}"; do
    [ -n "$v" ] && [ "${#v}" -ge 3 ] && printf '%s\t[user]\n' "$v" >> "$pairs"
  done

  # Forge hosts. GITHUB_SERVER_URL / CI_SERVER_URL are URLs — keep the host.
  local upstream_host="github.com"
  for v in \
    "${BOUCLE_FORGE_HOST:-}" "${CI_SERVER_HOST:-}" \
    "${GITHUB_SERVER_URL:-}" "${CI_SERVER_URL:-}"; do
    [ -n "$v" ] || continue
    v="${v#https://}"
    v="${v#http://}"
    v="${v#ssh://}"
    v="${v%%/*}"
    v="${v##*@}"
    [ -n "$v" ] && [ "${#v}" -ge 3 ] && [ "$v" != "$upstream_host" ] \
      && printf '%s\t[host]\n' "$v" >> "$pairs"
  done

  # Live / deploy URLs (S4): the deployed site's host is as identifying as
  # the forge host. Strip the scheme and keep the bare host.
  for v in "${BOUCLE_LIVE_URL:-}" "${CI_PAGES_URL:-}"; do
    [ -n "$v" ] || continue
    v="${v#https://}"
    v="${v#http://}"
    v="${v%%/*}"
    v="${v##*@}"
    v="${v%%:*}"
    [ -n "$v" ] && [ "${#v}" -ge 3 ] && [ "$v" != "$upstream_host" ] \
      && printf '%s\t[consumer-host]\n' "$v" >> "$pairs"
  done

  # The origin remote: its host and path are the two most reliable consumer
  # identity strings in a checkout. Exempted when the repo IS the upstream
  # (N1) — the origin then names the upstream itself.
  local origin origin_host origin_path
  origin=$(git remote get-url origin 2> /dev/null || echo "")
  if [ -n "$origin" ]; then
    local origin_slug
    origin_slug=$(_retro_repo_from_remote "$origin")
    if [ "$exempt_self" = 1 ] && [ "$origin_slug" = "$upstream_slug" ]; then
      : # the repo IS the upstream — its own name is legitimate upstream data
    else
      origin_host=$(_retro_remote_host "$origin")
      origin_path=$(_retro_remote_path "$origin")
      [ -n "$origin_host" ] && [ "$origin_host" != "$upstream_host" ] \
        && printf '%s\t[host]\n' "$origin_host" >> "$pairs"
      if [ -n "$origin_path" ]; then
        # Both the .git-suffixed URL and its stripped form appear in logs.
        printf '%s\t[consumer]\n' "$origin_path" >> "$pairs"
        case "$origin_path" in
          *.git) printf '%s\t[consumer]\n' "${origin_path%.git}" >> "$pairs" ;;
        esac
      fi
    fi
  fi

  # The e-mail rule MUST run BEFORE the literal replacements: replacing a
  # username that is the local part of an address would leave its domain
  # ("[user]@consumer.example") behind, and the domain is an identifier too.
  sed -E 's/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/[email]/g' \
    | awk -v pairsfile="$pairs" '
    function lit_replace(s, find, repl,   out, p) {
      out = ""
      while ((p = index(s, find)) > 0) {
        out = out substr(s, 1, p - 1) repl
        s = substr(s, p + length(find))
      }
      return out s
    }
    BEGIN {
      n = 0
      while ((getline line < pairsfile) > 0) {
        if (line == "") continue
        tab = index(line, "\t")
        if (tab == 0) continue
        n++
        val[n] = substr(line, 1, tab - 1)
        rep[n] = substr(line, tab + 1)
      }
      close(pairsfile)
      # Longest first (insertion sort): a short value can be a substring of
      # a longer one, and the longer replacement must win.
      for (i = 2; i <= n; i++) {
        tv = val[i]; rv = rep[i]; j = i - 1
        while (j >= 1 && length(val[j]) < length(tv)) {
          val[j + 1] = val[j]; rep[j + 1] = rep[j]; j--
        }
        val[j + 1] = tv; rep[j + 1] = rv
      }
    }
    {
      line = $0
      for (i = 1; i <= n; i++) line = lit_replace(line, val[i], rep[i])
      print line
    }
  ' 2> /dev/null | sed -E 's|boucle/[0-9][0-9]*-|boucle/N-|g'
  rm -rf "$tmp"
  return 0
}

# retro_last_run_read
#
# Print the timestamp field of the LAST line of retros.jsonl on the metrics
# branch, or nothing when no retro has ever recorded a run. Mirrors
# boucle_metrics_hydrate_health's plumbing: fetch through the working repo's
# own remote (a scratch clone inherits none of the checkout's credentials).
#
# Empty stdout is deliberately ambiguous between "no branch yet" and "fetch
# failed": callers treat both as "first run", and the retro job re-checks the
# log under its resource group before posting (anti-accumulation).
retro_last_run_read() {
  git rev-parse --git-dir > /dev/null 2>&1 || return 0
  git remote get-url origin > /dev/null 2>&1 || return 0
  local tmp out
  tmp=$(mktemp -d 2> /dev/null) || return 0
  out="$tmp/retros.jsonl"
  if git fetch -q --depth 1 origin "$BOUCLE_METRICS_BRANCH" 2> /dev/null \
    && git cat-file -p "FETCH_HEAD:$BOUCLE_RETRO_FILE" > "$out" 2> /dev/null \
    && [ -s "$out" ]; then
    grep -v '^[[:space:]]*$' "$out" 2> /dev/null | tail -n 1 \
      | jq -r '.timestamp // empty' 2> /dev/null || true
  fi
  rm -rf "$tmp"
  return 0
}

# retro_record_run <json-line>
#
# Append ONE retro run record to <BOUCLE_RETRO_FILE> on the metrics branch.
# This log is the trigger's only state (zero runner state): the next sweep
# reads its last timestamp. Reuses boucle_metrics_git_append — orphan branch,
# dedup, push retries — but deliberately does NOT gate on
# BOUCLE_METRICS_ENABLED: that toggle scopes ANALYTICS publication, while
# this file is dedup STATE. Gate it and every sweep looks like a first run,
# so the retro fires continuously — the opposite of what the toggle asks.
#
# Returns non-zero when the record is not on the branch so the caller can say
# so; the caller MUST still fail-open (a lost record costs one duplicate
# window, never a broken loop).
retro_record_run() {
  local line="${1:-}"
  [ -n "$line" ] || return 0
  if command -v jq > /dev/null 2>&1; then
    printf '%s' "$line" | jq -e . > /dev/null 2>&1 || {
      echo "[boucle:retro] WARN: refusing to append a non-JSON retros record" >&2
      return 1
    }
  fi
  local tmp
  tmp=$(mktemp 2> /dev/null) || return 1
  printf '%s\n' "$line" > "$tmp"
  if boucle_metrics_git_append "$BOUCLE_RETRO_FILE" "$tmp" \
    "retro: record run $(date -u +%Y-%m-%dT%H:%M:%SZ)"; then
    rm -f "$tmp"
    return 0
  fi
  rm -f "$tmp"
  echo "[boucle:retro] WARN: could not append the retro run record to $BOUCLE_METRICS_BRANCH:$BOUCLE_RETRO_FILE" >&2
  return 1
}

# retro_threshold_reached
#
# Is a retro due? True when:
#
#   * no run was ever recorded (first run), or
#   * the last run is at least BOUCLE_RETRO_EVERY_DAYS old (backstop — no API
#     needed, so an inactive repo and a flaky forge still get their retro), or
#   * at least BOUCLE_RETRO_EVERY_MERGES PRs/MRs were merged since the last
#     run (forge_mr_count_merged_since, the backend's job).
#
# Fail-CLOSED on the count path: an unreachable API returns false, never a
# guessed true — a flaky API must not spam retros. The days backstop is
# checked first and needs no API, so a permanent API failure still yields one
# retro per window, never zero.
#
# Callers combine this with retro_upstream_ready (a retro with no token is
# skipped cleanly) and re-check the log inside the job's resource group.
retro_threshold_reached() {
  retro_enabled || return 1

  local last
  last=$(retro_last_run_read 2> /dev/null || echo "")
  if [ -z "$last" ]; then
    return 0
  fi

  local merges days
  merges="${BOUCLE_RETRO_EVERY_MERGES:-10}"
  case "$merges" in '' | *[!0-9]*) merges=10 ;; esac
  days="${BOUCLE_RETRO_EVERY_DAYS:-2}"
  case "$days" in '' | *[!0-9]*) days=2 ;; esac

  local last_epoch now_epoch
  last_epoch=$(date -u -d "$last" +%s 2> /dev/null || echo "")
  now_epoch=$(date -u +%s)
  if [ -n "$last_epoch" ] \
    && [ $((now_epoch - last_epoch)) -ge $((days * 86400)) ]; then
    return 0
  fi

  local count
  count=$(forge_mr_count_merged_since "$last" 2> /dev/null) || return 1
  case "$count" in '' | *[!0-9]*) return 1 ;; esac
  [ "$count" -ge "$merges" ] && return 0
  return 1
}
