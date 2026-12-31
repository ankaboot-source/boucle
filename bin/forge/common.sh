#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2154
# bin/forge/common.sh — Forge abstraction contract for boucle.
#
# This file defines the COMMON CONTRACT that every forge backend MUST
# implement. It is sourced by lib/boucle.sh and bin/jc to get access to
# forge_* functions without knowing which forge (GitLab, GitHub, Gitea)
# is active.
#
# The active forge is selected by $BOUCLE_FORGE (default: gitlab).
# The corresponding implementation is sourced from
# $BOUCLE_HOME/bin/forge/${BOUCLE_FORGE}.sh.
#
# Contract conventions:
#   - All functions are best-effort (set +e, 2>/dev/null, || true) so
#     transient API errors never kill the loop.
#   - Functions return 0 on success, non-zero on hard failure.
#   - Output goes to stdout (captured by callers via $()).
#   - No function directly references glab, gh, curl, or any forge-specific
#     CLI. That is the job of the backend implementation.
#   - No function references CI_* or GITHUB_* predefined variables directly.
#     Project identity is passed via $BOUCLE_PROJECT_ID and
#     $BOUCLE_PROJECT_PATH (set by the CI wrapper from forge-specific vars).
#
# ── Project identity (set by CI wrapper, not by forge backends) ──────────
#   BOUCLE_PROJECT_ID    — numeric project ID (GitLab) or "owner/repo" (GitHub)
#   BOUCLE_PROJECT_PATH  — human-readable project path (e.g. "group/proj" or "owner/repo")
#   BOUCLE_FORGE_HOST    — API hostname (e.g. "gitlab.example.com" or "github.com")
#   BOUCLE_DEFAULT_BRANCH — default branch name (e.g. "main" or "master")
#   BOUCLE_WORKSPACE     — checkout directory (CI_PROJECT_DIR or GITHUB_WORKSPACE)
#
# ── Bot identity ─────────────────────────────────────────────────────────
#   BOUCLE_BOT_ID        — bot user ID (numeric for GitLab, login for GitHub)
#   BOUCLE_BOT_USERNAME  — bot username (default "up-bot")
#   BOUCLE_TOKEN         — bot PAT (PRIVATE-TOKEN for GitLab, GH_TOKEN for GitHub)
#
# ── CI identity (set by CI wrapper) ─────────────────────────────────────
#   BOUCLE_PIPELINE_SOURCE — event source (trigger/webhook/push/etc.)
#   BOUCLE_JOB_ID          — unique job/run ID
#   BOUCLE_TRIGGER_PAYLOAD — raw webhook payload (JSON)
#   BOUCLE_TRIGGER_TOKEN   — pipeline trigger token (GitLab only; empty on GitHub)

# ── Contract: load the active forge backend ──────────────────────────────
#
# Source the backend implementation. This must be called once at startup
# (from lib/boucle.sh or the CI before_script) before any forge_* function
# is called.
forge_init() {
  local forge="${BOUCLE_FORGE:-gitlab}"
  local backend="$BOUCLE_HOME/bin/forge/${forge}.sh"
  if [ ! -f "$backend" ]; then
    echo "forge_init: backend not found: $backend (BOUCLE_FORGE=$forge)" >&2
    return 1
  fi
  # shellcheck disable=SC1090
  source "$backend"
}

# ── Contract: paginated list responses are ONE JSON value ────────────────
#
# Both CLIs stream one JSON document PER PAGE when paginating: `glab api
# --paginate` and `gh api --paginate` emit `[...]\n[...]` for a two-page
# list, not a single merged array. jq then applies the caller's filter once
# per page and prints one result per page — which is not an error, so it
# goes unnoticed until a value is used as a scalar.
#
# Observed on a consumer (2026-09): issue #148 crossed 100 notes, so
# forge_issue_notes returned two pages. The doctor's
#
#   LAST_TRIAGE_NOTE_ID=$(echo "$NOTES" | jq -r '[...] | first | .id // 0')
#
# matched the triage note on page 1 and fell through to the `// 0` default
# on page 2, yielding the two-line string "2452949\n0". The next filter did
# `$tid | tonumber` on it and jq died with "Unexpected extra JSON values
# (while parsing '2452949\n0')", exit 5, taking the whole doctor job down.
#
# The silent half is worse than the crash: `first`, `last`, `length` and
# `any` were all being evaluated PER PAGE, so every answer computed over a
# multi-page list was wrong long before anything went red.
#
# forge_merge_pages
#   Filter stdin → stdout, collapsing a paginated stream into one value:
#   a sequence of arrays becomes a single concatenated array, a lone
#   document passes through untouched, and empty input stays empty (so the
#   callers' `|| echo "[]"` fallbacks still decide what an error looks
#   like). Compact output, matching what the CLIs emit for one page.
forge_merge_pages() {
  jq -c -s '
    if length == 0 then empty
    elif length == 1 then .[0]
    elif all(.[]; type == "array") then add
    else .[] end
  ' 2> /dev/null
}

# ── Agent marker (#8) ────────────────────────────────────────────────────
#
# Every comment the pipeline posts carries an invisible HTML marker. It lets
# dispatch recognise boucle's own writes WITHOUT asking who the actor was —
# which is what makes mono-user mode possible: when one account owns both
# the issues and the loop, identity discriminates nothing.
#
# It is also defense-in-depth in bot mode. Forges do not guarantee webhook
# delivery order, so a label-change webhook can overtake the note webhook
# that preceded it; the note then lands on the NEW (possibly paused) state
# and would route. The marker closes that race regardless of ordering.
#
# Kept deliberately dumb: a fixed, stable, invisible token. We test for its
# presence, never parse the body for intent.
BOUCLE_AGENT_MARKER='<!-- boucle:agent -->'

# stamp_agent_marker <body>
#   Emit <body> with the agent marker appended. Idempotent — agents re-post
#   and bin/collapse-duplicate-notes rewrites bodies onto existing notes, so
#   a body may already carry it; stamping twice would be noise in the DOM
#   and would break nothing, but exactness is cheap here.
stamp_agent_marker() {
  local body="$1"
  case "$body" in
    *"$BOUCLE_AGENT_MARKER"*) printf '%s' "$body" ;;
    *) printf '%s\n\n%s' "$body" "$BOUCLE_AGENT_MARKER" ;;
  esac
}

# has_agent_marker <body>
#   Return 0 when the body was written by the pipeline. Used by dispatch to
#   skip boucle's own comments in mono-user mode.
has_agent_marker() {
  case "$1" in
    *"$BOUCLE_AGENT_MARKER"*) return 0 ;;
    *) return 1 ;;
  esac
}

# ── Contract: onboarding welcome marker ──────────────────────────────────
#
# Every welcome issue body ends with exactly one marker. That marker is the
# dedup SOURCE OF TRUTH; BOUCLE_ONBOARDED is only a cache. Writing a project
# CI variable needs the Maintainer role on GitLab, so a Developer bot's state
# write fails silently — and a sweep that reads "empty state ⇒ send" then
# mails the same member on every pass (incident: 693 identical issues for one
# member, one every 15 minutes for a week).
#
# The marker format is duplicated verbatim in lib/boucle-ci/onboarding.sh
# (_onboarding_body), which must render EXACTLY what these helpers parse:
# test/onboarding.bats pins the two together.
BOUCLE_ONBOARD_MARKER_PREFIX='<!-- boucle:onboard v=1 user='

# forge_onboard_marker <login>
#   The exact marker a welcome issue body carries for <login>.
forge_onboard_marker() {
  printf '%s%s -->' "$BOUCLE_ONBOARD_MARKER_PREFIX" "${1:-}"
}

# forge_onboard_search_term <login>
#   The URL-encoded search term a backend MAY use to prefilter its issue
#   search: the full marker for <login>, the marker prefix when no login is
#   given (any welcome issue).
forge_onboard_search_term() {
  local term
  if [ -n "${1:-}" ]; then
    term=$(forge_onboard_marker "$1")
  else
    term="$BOUCLE_ONBOARD_MARKER_PREFIX"
  fi
  printf '%s' "$term" | jq -sRr @uri 2> /dev/null || printf '%s' "$term"
}

# forge_onboard_marker_matches <text> <login>
#   Return 0 when <text> carries the welcome marker for <login>. Matching is
#   EXACT on the parsed user= value, never a substring: a marker naming
#   "alice2" MUST NOT welcome "alice" (recording the wrong member is how a
#   welcome is silently skipped). The login comparison is case-insensitive,
#   like every other login comparison.
#   With an empty <login>, match ANY welcome marker — bin/doctor --audit uses
#   that to ask whether the project carries a welcome issue at all.
forge_onboard_marker_matches() {
  local text="${1:-}" login found
  login=$(printf '%s' "${2:-}" | tr '[:upper:]' '[:lower:]')
  while IFS= read -r found; do
    [ -n "$found" ] || continue
    if [ -z "$login" ]; then
      return 0
    fi
    if [ "$(printf '%s' "$found" | tr '[:upper:]' '[:lower:]')" = "$login" ]; then
      return 0
    fi
  done < <(printf '%s\n' "$text" \
    | grep -oE '<!-- boucle:onboard v=1 user=[^ >]+ -->' 2> /dev/null \
    | sed -E 's/^<!-- boucle:onboard v=1 user=//; s/ -->$//')
  return 1
}

# forge_marker_matches <text> <marker>
#   Return 0 when <text> carries <marker> as a line of its own. Matching is
#   EXACT and anchored to the whole line (trailing whitespace ignored), never a
#   substring: a marker quoted inside prose is not a marker, and one naming
#   CONTEXT.md.bak MUST NOT match CONTEXT.md. Shared by every backend so both
#   agree on what counts as a marker (#453).
forge_marker_matches() {
  local text="${1:-}" marker="${2:-}"
  [ -n "$marker" ] || return 1
  printf '%s\n' "$text" | awk -v m="$marker" '
    { sub(/[[:space:]]+$/, "") }
    $0 == m { found = 1 }
    END { exit found ? 0 : 1 }'
}

# ── Contract: user-facing MR/PR terminology ──────────────────────────────
#
# GitHub calls them "Pull Requests" (#<n>); GitLab calls them "Merge Requests"
# (!<n>). Boucle posts comments and PR/MR descriptions whose wording must
# match the forge the human is actually looking at — a GitLab user scanning
# the issue feed should see "MR !123", a GitHub user should see "PR #123".
# These helpers are the SINGLE source of truth for that wording. Callers MUST
# use them instead of hardcoding "MR" or "PR" in any user-facing string.
#
# forge_mr_term
#   Echo the short noun: "PR" on GitHub, "MR" on every other forge.
#   Use for prose: "approve the $(forge_mr_term)".
forge_mr_term() {
  case "${BOUCLE_FORGE:-gitlab}" in
    github) echo "PR" ;;
    *) echo "MR" ;;
  esac
}

# forge_mr_ref <iid>
#   Echo a user-facing reference token: "PR #123" on GitHub, "MR !123" on
#   GitLab. Use for references that include the forge-native prefix.
forge_mr_ref() {
  local iid="$1"
  case "${BOUCLE_FORGE:-gitlab}" in
    github) echo "PR #${iid}" ;;
    *) echo "MR !${iid}" ;;
  esac
}

# forge_mr_approve_instruction
#   Echo a forge-specific phrase for approving a PR/MR, fitting into:
#   "To approve and merge, $(forge_mr_approve_instruction) [PR #70](url)."
#   GitHub has no "Approve" button — approval is via an approving code review.
forge_mr_approve_instruction() {
  # Mono-user mode: the human IS the bot account, so native self-approval
  # is unreliable (GitHub blocks author self-review; GitLab is inconsistent).
  # The MR gate is a magic-word `approved` reply on the PR (GitHub, where
  # issue_comment webhooks fire reliably but reaction webhooks do not) or a
  # 👍 emoji on the reviewer PASS comment (GitLab, where emoji webhooks fire
  # reliably). Applies on ALL forges in mono-user mode.
  if [ "${BOUCLE_MONO_USER:-false}" = "true" ]; then
    case "${BOUCLE_FORGE:-gitlab}" in
      github) echo "reply \`approved\` on" ;;
      *) echo "react with 👍 on the reviewer **PASS** comment for" ;;
    esac
    return
  fi
  case "${BOUCLE_FORGE:-gitlab}" in
    github) echo "submit an **approving review** on" ;;
    *) echo "click the **Approve** button on" ;;
  esac
}

# ── Contract: reaction name normalization ────────────────────────────────
#
# forge_reaction_canonical <name>
#   Normalize a forge-specific reaction name to the canonical cross-forge
#   name. Echoes the canonical name on stdout, or NOTHING (empty) for names
#   outside the canonical set — callers MUST treat empty as "not a valid
#   reaction" and drop it. This is the SINGLE source of truth for which
#   reactions are valid: the spec-approval gate only counts "thumbsup".
#
#   Canonical set (the SAME on every forge):
#     thumbsup      (GitHub "+1",  GitLab "thumbsup")
#     thumbs_down   (GitHub "-1",  GitLab "thumbsdown"; "thumbs_down" also accepted)
#     smile         (GitHub "laugh", GitLab "smile")
#     confused      (GitHub "confused", GitLab "confused")
#     heart         (GitHub "heart", GitLab "heart")
#     tada          (GitHub "hooray", GitLab "tada")
#     rocket        (GitHub "rocket", GitLab "rocket")
#     eyes          (GitHub "eyes",  GitLab "eyes")
#   Emoji aliases (👍 👎 😄 😕 ❤ 🎉 🚀 👀) and the legacy names
#   (+1, -1, thumbs_up, laugh, love, hooray, party) are accepted for
#   forge_issue_add_reaction convenience; they map to the same canonical
#   names. Anything else (e.g. the old GitLab alpha approval codes) maps
#   to empty and is NOT a valid spec approval.
forge_reaction_canonical() {
  local name="$1"
  case "$name" in
    thumbsup | thumbs_up | "+1" | "👍") echo "thumbsup" ;;
    thumbs_down | thumbsdown | "-1" | "👎") echo "thumbs_down" ;;
    smile | laugh | "😄") echo "smile" ;;
    confused | "😕") echo "confused" ;;
    heart | love | "❤") echo "heart" ;;
    tada | hooray | party | "🎉") echo "tada" ;;
    rocket | "🚀") echo "rocket" ;;
    eyes | "👀") echo "eyes" ;;
  esac
}

# ── Contract: issue operations ───────────────────────────────────────────
#
# forge_issue_get <iid>
#   Fetch an issue as JSON on stdout. Returns empty on failure.
#   The JSON MUST contain at minimum: .iid, .title, .description,
#   .state, .labels[], .author.id, .author.username, .assignees[].
#
# forge_issue_note <iid> <message>
#   Post a comment on an issue. Returns 0 on success.
#
# forge_issue_notes <iid>
#   Fetch all issue notes as JSON array on stdout. Returns [] on failure.
#   Each note MUST contain: .id, .body, .author.id, .author.username,
#   .system (boolean), .created_at.
#
# forge_issue_labels_get <iid>
#   Fetch issue labels as a comma-separated string on stdout.
#
# forge_issue_labels_set <iid> <labels_csv> [assignee]
#   Set issue labels (replaces all labels). Idempotent: skip if all
#   labels already present. Returns 0 on success (or no-op).
#   With [assignee], the issue is also assigned to that user. The label
#   short-circuit never drops the assignment (#375): GitLab sends both in
#   one request, GitHub assigns after the label write.
#
# forge_issue_assign <iid> <user_id>
#   Assign an issue to a user. Returns 0 on success.
#
# forge_issue_close <iid>
#   Close an issue. Returns 0 on success.
#
# forge_issue_create <title> <description> [labels_csv]
#   Create a new issue. Returns the new issue IID on stdout.
#
# forge_issue_reactions <iid>
#   Fetch emoji reactions on an issue as JSON array on stdout.
#   Each reaction MUST contain: .name, .user.id, .user.username.
#   Only the canonical reaction set (see forge_reaction_canonical) is
#   returned — forge-specific names are normalized, out-of-set reactions
#   are dropped.
#   (GitLab: issue-level awards; GitHub: issue reactions API.)
#
# forge_issue_add_reaction <iid> <emoji_name>
#   Add an emoji reaction to an issue. Returns 0 on success.
#   Accepts canonical names, legacy names and emoji aliases (mapped by
#   forge_reaction_canonical). (Used by spec-approval gate.)

# ── Contract: MR / PR operations ─────────────────────────────────────────
#
# forge_mr_get <mr_iid>
#   Fetch a merge request / pull request as JSON on stdout.
#   The JSON MUST contain: .iid, .title, .description, .state,
#   .source_branch, .target_branch, .sha (head SHA),
#   .detailed_merge_status (or .mergeable), .labels[].
#
# forge_mr_note <mr_iid> <message>
#   Post a comment on a MR/PR. Returns 0 on success.
#
# forge_mr_notes <mr_iid>
#   Fetch all MR/PR notes as JSON array on stdout. Returns [] on failure.
#   Same structure as forge_issue_notes.
#
# forge_mr_create <source_branch> <target_branch> <title> <description>
#   Create a MR/PR. Returns the new MR/PR IID on stdout.
#
# forge_mr_update <mr_iid> <title> <description>
#   Update MR/PR title and description. Returns 0 on success.
#
# forge_mr_list — list open PRs/MRs, unified normalized shape (both backends):
#   [{ iid, author, title, labels (CSV), draft (bool), source_branch, head_sha, body }]
# Consumer: the automerge sweep (lib/boucle.sh boucle_bot_pr_sweep). Authoring
# and bump-kind filters run client-side (boucle_bot_pr_eligible), keep this
# primitive forge-agnostic and cheap (one listing call).
#
# forge_mr_merge <mr_iid>
#   Merge a MR/PR. Polls for mergeable status if needed (up to 10 min).
#   Echoes the merge commit SHA on stdout on success (may be empty if the
#   forge defers the merge via MWPS — the caller treats empty as failure).
#   Returns 0 on success, non-zero on hard failure (conflict, API error).
#   The merger (lib/boucle-ci/merger.sh) captures the SHA as MERGE_SHA and
#   treats an empty value as "merge API call failed" → boucle:human. A
#   silent variant (discarding the response body) makes EVERY successful
#   merge report as a failure, so the implementation MUST echo the SHA.
#
# forge_mr_approve <mr_iid>
#   Approve a MR/PR (bot approval). Returns 0 on success.
#
# forge_mr_rebase <mr_iid>
#   Rebase a MR/PR onto target branch (force-push the rebased branch).
#   Returns 0 on success.

# ── Contract: hierarchy / parent-child ───────────────────────────────────
#
# forge_work_item_global_id <iid>
#   Convert an issue IID to a global work-item ID.
#   Returns empty on failure (API not available, 403, etc.).
#   (GitLab: work-items API; GitHub: no equivalent — returns empty,
#   parent-child is resolved via body parsing + REST links.)
#
# forge_work_item_children <parent_iid>
#   List child work items as JSON array on stdout. Returns [] on failure.
#   Each child MUST contain: .iid, .state, .title.
#   (GitLab: hierarchy API; GitHub: sub-issues API or body-marker fallback.)
#
# forge_work_item_link_parent <child_iid> <parent_iid>
#   Link a child issue to its parent. Returns 0 on success.
#   (GitLab: hierarchy PATCH or REST relates_to; GitHub: sub-issues API
#   or issue links.)

# ── Contract: attachments ─────────────────────────────────────────────────
#
# forge_attachments_extract <text>
#   Extract attachment URLs from a text (issue body, note body).
#   Returns one URL per line on stdout.
#   (GitLab: /uploads/... paths; GitHub: github.com/user-attachments/assets/...
#   and user-images.githubusercontent.com URLs.)
#
# forge_attachment_download <url> <dest_path>
#   Download an attachment to <dest_path>. Returns 0 on success.
#   (GitLab: uploads API with octet-stream; GitHub: authenticated curl.)

# ── Contract: pipeline / workflow triggering ─────────────────────────────
#
# forge_trigger_role <issue_iid> <role> [var=value ...]
#   Trigger the next CI job/role in the boucle loop.
#   Always forwards BOUCLE_ISSUE=<issue_iid> and BOUCLE_ROLE=<role>.
#   Extra variables passed as var=value pairs.
#   (GitLab: trigger/pipeline API with BOUCLE_TRIGGER_TOKEN;
#   GitHub: gh workflow run or workflow_dispatch API.)
#
# forge_triage_handoff <issue_iid>
#   Hand an issue from the webhook router to the triage stage.
#   (GitLab: triggers the triage role pipeline — a webhook pipeline holds
#   dispatch only (#371); GitHub: no-op, the workflow's dispatch job hands
#   the issue to its in-run triage job through the `issue-iid` output.)
#
# forge_intake_counts <since_iso>
#   Count the loop's pipelines created since <since_iso> (RFC 3339):
#   `dispatch` jobs, one per webhook event, and role jobs, one per role
#   pipeline. Prints `webhook=<n> role=<m> total=<k> complete=<0|1>` on
#   stdout. complete=0: the listing stopped before covering the window, so
#   the counts are lower bounds. Prints nothing when the forge cannot count;
#   callers MUST read empty as "unknown", never as zero.
#   (GitLab: /projects/:id/jobs, newest first, bounded page count;
#   GitHub: not implemented.)
#
# forge_pipeline_list_active <issue_iid>
#   List active pipelines/workflow runs for an issue. "Active" covers
#   every not-yet-started state too: GitLab created/pending/running,
#   GitHub queued/pending/in_progress — a run waiting for a runner is
#   in flight, and re-triggering over it duplicates the role run.
#   Returns JSON array on stdout, each with: .id, .status (the real one).
#   Matching: the BOUCLE_ISSUE variable for loop-chained pipelines, and
#   the issue iid of a webhook event (GitLab TRIGGER_PAYLOAD, issue and
#   note-on-issue events only — never an MR event) for webhook pipelines.
#   Used by the doctor to check if a pipeline is already running.
#
# forge_issue_label_events <iid>
#   List the issue's label events, oldest first: each with .action
#   ("add"/"remove"), .created_at and .label.name.
#   (GitLab: /projects/:id/issues/:iid/resource_label_events; GitHub:
#   stub returning [], so callers MUST fail open on an empty list.)
#
# forge_pipeline_status_for_ref <ref> [event]
#   Get the status of the latest pipeline/workflow run for a ref.
#   Returns "success", "failed", "canceled", "running", "pending", or
#   "unknown" on stdout. Used by post-merge to wait for deploy.
#   (GitLab: /projects/:id/pipelines?ref=:ref&order_by=id&sort=desc;
#   GitHub: /repos/:owner/:repo/actions/runs?branch=:ref&per_page=1.)

# ── Contract: user / bot resolution ──────────────────────────────────────
#
# forge_resolve_user_id <username>
#   Resolve a username to a forge user ID. Returns empty on failure.
#   (GitLab: /users?username=...; GitHub: /users/{username}.)
#
# forge_resolve_reporter_id <iid>
#   Walk up the parent-issue chain until a non-bot author is found.
#   Returns the user ID of the original human reporter.
#   (Shared logic in lib/boucle.sh, calls forge_issue_get + parent parsing.)
#
# forge_current_user_login
#   Resolve the login of the account that owns $BOUCLE_TOKEN — "who is boucle
#   acting as?". Returns empty on failure (invalid/expired token, network
#   error); callers MUST treat empty as "unknown", never as a mismatch.
#   Used to detect the mono-user configuration, where the token owner and
#   BOUCLE_BOT_USERNAME are the same account.
#   (GitLab: /user; GitHub: /user.)

# ── Contract: webhook payload parsing ────────────────────────────────────
#
# forge_parse_webhook <payload_json>
#   Parse a webhook payload and emit a normalized JSON on stdout with:
#     .event_type    — "issue"|"note"|"merge_request"|"emoji"|"push"
#     .action        — "open"|"close"|"reopen"|"update"|"approve"|"merge"|"comment"
#     .object_iid    — issue/MR IID
#     .object_kind   — "issue"|"merge_request"
#     .is_system     — boolean (true for system notes)
#     .actor         — username of the triggering user
#     .body          — note body (for note events)
#     .branch        — source branch (for MR events)
#   (GitLab: parses TRIGGER_PAYLOAD with jq; GitHub: parses GITHUB_EVENT_PATH.)
#
# forge_webhook_issue_iid <payload_json>
#   Extract the issue IID from a webhook payload (for dispatch routing).
#   Returns empty if not an issue-related event.

# ── Contract: releases ───────────────────────────────────────────────────
#
# forge_release_body <tag>
#   Print the description of the release created at <tag>, or nothing when
#   the tag carries no release. Consumed by the ops release gate (#193),
#   which reads `ops-skip: <host>` lines from it. Fail-open to empty: an
#   unreadable release means "no skip was granted", the stricter answer.
#   (GitLab: /projects/:id/releases/:tag .description;
#   GitHub: /repos/:owner/:repo/releases/tags/:tag .body.)

# ── Contract: CI variable mapping ────────────────────────────────────────
#
# forge_ci_var_set <key> <value> [masked] [protected]
#   Set a CI variable (repo variable). Returns 0 on success.
#   (GitLab: /projects/:id/variables; GitHub: gh variable set.)
#
# forge_ci_var_get <key>
#   Get a CI variable value. Returns empty on failure.
#   (GitLab: /projects/:id/variables/:key; GitHub: gh variable get.)
#
# forge_ci_var_list
#   List CI variable names (one per line). Returns empty on failure.

# ── Contract: branch protection ──────────────────────────────────────────
#
# forge_branch_protect <branch> <push_level> <merge_level>
#   Protect a branch. push_level/merge_level are forge-specific
#   (GitLab: 30=Developer, 40=Maintainer; GitHub: "push"|"pull_request_review").
#   Returns 0 on success.

# ── Contract: runner / self-hosted ───────────────────────────────────────
#
# forge_runner_check <runner_tag>
#   Check if a runner with the given tag is online. Returns 0 if online.
#   (GitLab: /projects/:id/runners; GitHub: checks self-hosted runner via
#   /repos/:owner/:repo/actions/runners.)

# ── Contract: board / labels setup ───────────────────────────────────────
#
# forge_label_create <name> <color>
#   Create a label. Idempotent. Returns 0 on success.
#
# forge_label_list
#   List all labels as JSON array on stdout. Each: .name, .color.

# ── Contract: project setup ──────────────────────────────────────────────
#
# forge_project_get
#   Fetch project info as JSON. Must contain: .id, .path, .default_branch.
#
# forge_webhook_create <url> [events...]
#   Create a webhook. Returns 0 on success.
#   (GitLab: /projects/:id/hooks; GitHub: /repos/:owner/:repo/hooks —
#   but on GitHub the workflow IS the webhook receiver, so this may be
#   a no-op or only used for non-workflow events.)

# ── Contract: issue listing ──────────────────────────────────────────────
#
# forge_issue_list_by_label <label_csv> [state]
#   List issues filtered by label(s). Returns JSON array on stdout, [] on
#   failure. state defaults to "opened" (GitLab) / "open" (GitHub).
#   Accepts GitLab-style state values (opened/closed/all) and maps them
#   for GitHub.
#
# forge_issue_list_all [state]
#   List all issues, no label filter. Same return format.
#
# forge_issue_list_closed_recent
#   List recently closed issues, pull requests excluded, newest-created
#   first, at most 100. Returns one JSON array on stdout; each entry MUST
#   contain: .iid, .title, .description, .state, .labels (as the forge
#   gives them), .closed_at. On failure prints [] AND returns
#   non-zero, so a caller can tell an outage from a project with no closed
#   issues (precedent: forge_mr_count_merged_since).
#   (GitLab: one request to /projects/:id/issues with state=closed,
#   order_by=created_at, sort=desc, per_page=100; GitHub: up to three pages
#   of /repos/:owner/:repo/issues, filtering out entries carrying a
#   pull_request key, .iid from .number and .description from .body. A
#   failure after page 1 keeps the issues gathered so far and returns 0.)
#
# forge_issue_count_by_label <label_csv> <state>
#   Count issues matching label(s) and state. Returns integer on stdout.
#   Delegates to forge_issue_list_by_label + jq 'length'.

# ── Contract: issue update ───────────────────────────────────────────────
#
# forge_issue_update <iid> <key> <value>
#   Update a single issue field (e.g. description, title). Returns 0 on
#   success. Callers pass the correct body key for the forge
#   (GitLab: description/title; GitHub: body/title).

# ── Contract: issue links (parent-child REST fallback) ───────────────────
#
# forge_issue_links <iid>
#   List issue links (relates_to, blocks, etc.) as JSON array on stdout.
#   Returns [] on failure. (GitLab: /issues/:iid/links; GitHub: no
#   equivalent — returns [].)
#
# forge_issue_link_relates_to <child_iid> <parent_iid>
#   Create a relates_to issue link. Returns 0 on success.
#   (GitLab: POST /issues/:child/links; GitHub: no-op — sub-issues use
#   forge_work_item_link_parent.)

# ── Contract: note operations (read/update/delete) ───────────────────────
#
# forge_issue_note_get <iid> <note_id>
#   Fetch a single issue note as JSON on stdout. Returns empty on failure.
#   The JSON MUST contain: .id, .body, .author.id, .author.username,
#   .system (boolean), .created_at.
#
# forge_issue_note_update <iid> <note_id> <new_body>
#   Update an issue note body. Returns 0 on success.
#
# forge_mr_note_update <mr_iid> <note_id> <new_body>
#   Update a MR/PR note body. Returns 0 on success.
#
# forge_note_delete <kind> <object_iid> <note_id>
#   Delete a note. kind = "issue" or "mr". Best-effort, returns 0.
#   (GitLab: DELETE /issues|merge_requests/:object/notes/:note_id;
#   GitHub: DELETE /issues/comments/:note_id.)

# ── Contract: MR lookup + approvals + assign + close ─────────────────────
#
# forge_mr_lookup_by_branch <source_branch> [state]
#   Find MR/PR by source branch. Returns the MR/PR IID (number) on stdout,
#   empty on failure. state defaults to "opened" (GitLab) / "open" (GitHub).
#   Accepts GitLab-style state values and maps them for GitHub.
#   When <source_branch> is a bare protocol key matching "boucle/<digits>"
#   (no slug), the lookup PREFIX-matches: it first tries an exact match
#   (backward compat with legacy branches) and, if that is empty, lists MRs
#   in the requested state and returns the first whose source branch starts
#   with "boucle/<digits>". This keeps lookups stable even when the readable
#   worker branch slug changes because the issue title was edited.
#
# forge_branch_delete <branch>
#   Delete a branch from the remote. Best-effort: returns 0 on success,
#   non-zero on failure (callers MUST NOT fail the job on a failed deletion —
#   a stale branch is harmless). Used to clean up worker branches after a
#   successful merge.
#   (GitLab: DELETE /projects/:id/repository/branches/:branch;
#   GitHub: DELETE /repos/:owner/:repo/git/refs/heads/:branch.)
#
# forge_branch_list [prefix]
#   List remote branch names on stdout, one per line, optionally filtered
#   by prefix. Returns 0 on success, non-zero on failure. Used by the
#   doctor's stale-branch cleanup scan to find boucle/* branches whose
#   MR is already merged/closed.
#   (GitLab: GET /projects/:id/repository/branches?search=<prefix>;
#   GitHub: GET /repos/:owner/:repo/branches?per_page=100, client-side filter.)
#
# forge_mr_merge_status <mr_iid>
#   Get mergeable status string on stdout. Returns "unknown" on failure.
#   (GitLab: detailed_merge_status; GitHub: mergeable_state.)
#
# forge_mr_approvals <mr_iid>
#   Check if MR/PR has at least one approval. Returns "true" or "false"
#   on stdout.
#   (GitLab: /merge_requests/:iid/approvals → .approved;
#   GitHub: /pulls/:iid/reviews → any .state=="APPROVED".)
#
# forge_mr_assign <mr_iid> <user_login>
#   Assign MR/PR to a user. Best-effort, returns 0.
#   (GitLab: uses curl with assignee_ids[]; GitHub: PATCH with assignees[].)
#
# forge_mr_close <mr_iid>
#   Close MR/PR. Returns 0 on success.

# ── Contract: MR diff + check suites (review modes) ──────────────────────
#
# forge_mr_diff <mr_iid>
#   Fetch the diff of a MR/PR as plain text on stdout. Returns empty on
#   failure. Used by the reviewer in diff mode (BOUCLE_REVIEW_MODE=diff).
#   (GitLab: glab mr diff <iid>; GitHub: gh pr diff <iid>.)
#
# forge_mr_check_suites <mr_iid> <head_sha>
#   Fetch check/CI suite status for a MR/PR head commit as JSON on stdout.
#   Returns [] on failure. Each entry MUST contain: .name, .status, .conclusion.
#   Used by the reviewer in diff mode to wait for the repo's own CI.
#   (GitLab: /projects/:id/merge_requests/:iid/pipelines; GitHub:
#   /repos/:owner/:repo/commits/:sha/check-runs.)
#
# forge_commit_check_suites <sha>
#   Fetch check/CI suite status for a specific commit SHA as JSON on stdout.
#   Returns [] on failure. Each entry MUST contain: .name, .status, .conclusion.
#   Used by post-merge in external mode to wait for the consumer's own CI
#   after merge.
#   (GitLab: /projects/:id/repository/commits/:sha/statuses; GitHub:
#   /repos/:owner/:repo/commits/:sha/check-runs.)

# ── Contract: note reactions (doctor spec-approval check) ────────────────
#
# forge_note_reactions <kind> <object_iid> <note_id>
#   List emoji reactions on a note as JSON array on stdout. Returns [] on
#   failure. Each reaction MUST contain: .name, .user.id, .user.username.
#   Only the canonical reaction set (see forge_reaction_canonical) is
#   returned — forge-specific names are normalized, out-of-set reactions
#   are dropped.
#   kind = "issue" or "mr".
#   (GitLab: award_emoji on note; GitHub: reactions on issue comment.)

# ── Contract: branch URL ─────────────────────────────────────────────────
#
# forge_branch_url <branch>
#   Build the forge web URL to view a branch (tree view / diff consultation).
#   Returns the URL on stdout, empty on failure (missing host/project).
#   (GitLab: https://<host>/<project>/-/tree/<branch>;
#    GitHub: https://<host>/<project>/tree/<branch>.)

# ── Contract: member listing (onboarding, #339) ──────────────────────────
#
# forge_member_list
#   List project members/collaborators, one TSV line per member on stdout:
#   numeric id, login, display name, access level as an integer (0 when
#   unknown). An empty or failed listing prints nothing — the caller treats
#   that as "cannot list", never as "no members". GitLab skips non-active
#   members and members without a username; GitHub derives the level from
#   .permissions (admin/maintain 40, push 30, pull 20, otherwise 10).
#   (GitLab: GET /projects/:id/members/all; GitHub:
#    GET /repos/:owner/:repo/collaborators.)

# ── Contract: welcome-issue lookup (onboarding dedup, #410) ──────────────
#
# forge_onboard_issue_lookup [login]
#   Print the IID of the welcome issue whose marker names <login>, in ANY
#   state (open or closed), or nothing when there is none. With no <login>,
#   print the IID of any welcome issue (bin/doctor --audit asks whether the
#   project carries one at all).
#   The marker is the dedup SOURCE OF TRUTH; the BOUCLE_ONBOARDED CI
#   variable is only a cache. Writing a project CI variable needs Maintainer
#   on GitLab, so a Developer bot's write fails silently — and a sweep whose
#   only guard is "empty state ⇒ send" then mails the same member on every
#   pass. The forge artifact is the guard that survives a lost write.
#   The EXIT STATUS is the contract: 0 means the search completed (empty
#   stdout then means "none exists"), non-zero means the search itself
#   FAILED (transport error, unparseable response). A caller MUST NOT read a
#   failure as "none found": it creates nothing for that login and retries
#   on the next sweep, because a duplicate email is worse than a late
#   welcome. A backend that prints empty on both outcomes is the bug.
#   Matching is exact on the parsed marker value (case-insensitive on the
#   login, never a substring): a marker for alice MUST NOT match alice2.
#   (GitLab: GET /projects/:id/issues?search=<encoded marker>&in=description
#    &state=all, exactness re-checked on the returned descriptions; GitHub:
#    GET /repos/:owner/:repo/issues?state=all, newest page, filtered on the
#    body — the search index lags a fresh issue and would report "none".)

# ── Contract: generic marker lookup (doctor-time offers, #453) ────────────
#
# forge_marker_issue_lookup <marker>
#   Print the IID of the issue whose body carries <marker> as a line of its
#   own, in ANY state (open or closed), or nothing when the marker is
#   definitively absent.
#   This is the dedup SOURCE OF TRUTH for the one-off offers the loop makes
#   itself (today the charter bootstrap's
#   `<!-- boucle:charter v=1 doc=<name> -->`). An open issue means the offer
#   is in flight; a closed one means it was answered — landed, or declined by
#   a human. Neither is re-offered, so a project never gets a second copy of
#   an offer it already has.
#   The EXIT STATUS is the contract, like forge_onboard_issue_lookup: 0 means
#   the search completed (empty stdout then means "none exists"), non-zero
#   means the search itself FAILED (transport error, unparseable response). A
#   caller MUST NOT read a failure as "none found": it creates nothing and
#   retries on the next sweep, because a duplicate issue on the board is
#   worse than a late one. A backend that prints empty on both outcomes is
#   the bug.
#   Matching is exact and anchored to a whole line (trailing whitespace
#   ignored), never a substring — forge_marker_matches is the shared matcher,
#   so both backends agree: a marker quoted inside prose, or one naming
#   CONTEXT.md.bak, MUST NOT match CONTEXT.md. Pull requests are never issues
#   and MUST NOT match.
#   (GitLab: GET /projects/:id/issues?search=<encoded marker>&in=description
#    &state=all, exactness re-checked on the returned descriptions; GitHub:
#    GET /repos/:owner/:repo/issues?state=all, newest page, filtered on the
#    body and on .pull_request == null — the search index lags a fresh issue
#    and would report "none".)

# ── Contract: attachment upload (triage visual preview) ──────────────────
# ── Contract: trigger token health ───────────────────────────────────────
#
# forge_trigger_token_status
#   Verify the pipeline trigger token still exists on the forge (a deleted
#   token kills the webhook AND every chained re-trigger, both fail-open
#   and silent). Returns exactly one word on stdout, never exits non-zero:
#   "ok"      — the configured token matches an existing trigger
#   "missing" — the token matches no trigger AND the positive controls hold
#               (the queried project is the running one, and the listing or
#               the non-destructive probe settled its absence): loud alarm
#   "skipped" — the forge has no separate trigger token concept (GitHub
#               dispatches use the bot PAT; the forge_trigger_role WARN
#               covers that failure mode)
#   "unknown" — the check could not conclude: API failure, empty listing,
#               truncated listing not settled by the probe, or a failed
#               positive control (fail open, no alarm). "missing" MUST never
#               be reported on a probe that could not confirm its own
#               preconditions; when the runner-reported project id is set
#               (BOUCLE_CI_PROJECT_ID), a redacted stderr diagnostic
#               (counts and fingerprints only) accompanies a non-match.
#   (GitLab: GET /projects/:id/triggers, exact token match. Redaction is per
#    token — GitLab shows a token in full only to the user who created it.
#    "missing" is reported without a probe only when the listing carries no
#    shortened token and still lacks ours; a listing with shortened entries
#    is settled by a non-destructive probe of the token, and the queried
#    project must match the runner-reported project id when both are set —
#    see bin/forge/gitlab.sh.
#    GitHub: stub returning "skipped".)

# ── Contract: attachment upload (triage visual preview, deliverables) ────
#
# forge_attachment_upload <iid> <file_path> <filename> [embed|full]
#   Upload a file to the issue. Returns a URL/path on stdout, empty on
#   failure. The optional 4th argument selects the URL shape:
#   - "embed" (default): the ONLY shape safe to put inside note/MR markdown
#     (![alt](<path>)). GitLab: relative /uploads/<secret>/<file> — Banzai
#     rewrites it to the canonical ID-based route at render time. NEVER
#     embed the "full" shape in a note: with a project GFM context Banzai
#     resolves /-/... against the repo root and produces a broken
#     <project>/-/blob/<branch>/-/project/... link.
#   - "full": the canonical root-relative path — the ONLY shape that works
#     as an absolute clickable URL (prefix https://<host>). GitLab:
#     /-/project/<id>/uploads/<secret>/<file>. NEVER build an absolute URL
#     from the "embed" shape: since GitLab 19 (ID-based upload paths) the
#     legacy <project>/uploads/<secret>/<file> route answers 404 for new
#     uploads — a 404 invisible to unauthenticated probes (302 → sign-in)
#     and to the API download route (200, different endpoint).
#   (GitLab: POST /projects/:id/uploads, shapes from .url/.full_path;
#   GitHub: uploads.github.com user-attachments API — the asset URL is
#   absolute and canonical, identical in both modes.)
#
# The backend file (e.g. bin/forge/gitlab.sh) MUST define every function
# listed above. If a backend does not support a feature, it MUST define a
# stub that returns a safe default (empty stdout, return 0) and logs a
# warning to stderr.
#
# Backends MUST NOT:
#   - Source lib/boucle.sh (circular dependency).
#   - Define new functions not in this contract (use forge_ prefix only).
#   - Reference CI_* or GITHUB_* variables directly (use BOUCLE_* aliases).
