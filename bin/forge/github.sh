#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2154
# bin/forge/github.sh — GitHub forge backend for boucle.
#
# Implements the contract defined in bin/forge/common.sh using the GitHub
# REST API via gh CLI and curl.
#
# All functions are best-effort (set +e, 2>/dev/null, || true) so transient
# API errors never kill the loop.
#
# Environment:
#   BOUCLE_PROJECT_ID     — "owner/repo" (GitHub uses string, not numeric ID)
#   BOUCLE_PROJECT_PATH   — same as BOUCLE_PROJECT_ID ("owner/repo")
#   BOUCLE_FORGE_HOST     — "github.com" (or enterprise hostname)
#   BOUCLE_DEFAULT_BRANCH — "main"
#   BOUCLE_TOKEN          — GitHub PAT (Authorization: Bearer header)
#   BOUCLE_BOT_ID         — bot login (e.g. "boucle-bot")
#   BOUCLE_BOT_USERNAME   — bot username (default "up-bot")
#   BOUCLE_TRIGGER_TOKEN  — empty (GitHub uses workflow_dispatch, not trigger tokens)

# ── Contract helpers ─────────────────────────────────────────────────────
# This backend calls forge_merge_pages, which lives in common.sh. The normal
# entry point (forge_init) sources common.sh first, but bin/doctor and the
# bats suite source a backend directly — and a missing helper here does not
# raise, it makes every paginated call return NOTHING, which the callers'
# `|| echo "[]"` then dresses up as an empty list. Load it if it is absent.
# Sourcing common.sh does not re-enter this file: it only DEFINES forge_init.
if ! declare -F forge_merge_pages > /dev/null 2>&1; then
  # shellcheck disable=SC1091
  . "$(dirname -- "${BASH_SOURCE[0]}")/common.sh"
fi

# ── Helper: gh api with auth ──────────────────────────────────────────────

_gh_api() {
  # --paginate: gh api does NOT auto-paginate (30 items/page default).
  # Boucle lists (notes, issues, labels, pipelines) routinely exceed one
  # page, so paginate by default. Harmless no-op on single-object GETs.
  #
  # forge_merge_pages: --paginate emits one JSON document PER PAGE, so a
  # two-page list arrives as `[...]\n[...]` and every jq filter downstream
  # runs once per page — `first`/`last`/`length` silently answer per page,
  # and a scalar capture becomes a two-line string. See the contract note in
  # common.sh. A single-object GET passes through untouched.
  #
  # gh's exit status is captured and re-raised deliberately: piping straight
  # into jq would hand callers jq's status instead, turning an API failure
  # into a successful empty result.
  local out rc=0
  out=$(GH_TOKEN="${BOUCLE_TOKEN:-}" gh api --paginate "$@" 2> /dev/null) || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  printf '%s\n' "$out" | forge_merge_pages
  return 0
}

_gh_api_silent() {
  local rc=0
  GH_TOKEN="${BOUCLE_TOKEN:-}" gh api "$@" > /dev/null 2>&1 || rc=$?
  return "$rc"
}

# ── Issue operations ─────────────────────────────────────────────────────

forge_issue_get() {
  local iid="$1"
  # GitHub exposes the issue body as .body, the engine contract expects
  # .description (GitLab naming). Normalize so every caller that reads
  # .description works identically on both forges.
  _gh_api "/repos/$BOUCLE_PROJECT_ID/issues/$iid" \
    | jq -c '. + {description: (.description // .body // "")}' 2> /dev/null || true
}

forge_issue_note() {
  local iid="$1" message="$2" rc=0
  message=$(stamp_agent_marker "$message")
  _gh_api_silent -X POST "/repos/$BOUCLE_PROJECT_ID/issues/$iid/comments" \
    -f body="$message" || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "WARN: forge_issue_note failed (rc=$rc) for issue #$iid — the human was NOT notified of this message" >&2
  fi
  return "$rc"
}

forge_issue_notes() {
  # GitHub issue comments are separate from timeline events.
  # Returns JSON array with normalized fields matching the contract.
  local iid="$1"
  local comments
  comments=$(_gh_api "/repos/$BOUCLE_PROJECT_ID/issues/$iid/comments") || {
    echo "[]"
    return
  }
  # Normalize: GitHub .user.login → .author.username, .user.id → .author.id,
  # add .system=false (GitHub comments are never "system" — system events
  # are in the timeline, not comments).
  # Ordering: the GitHub API returns comments ascending (oldest-first); the
  # contract (common.sh) guarantees newest-first, matching GitLab. Callers
  # that need oldest-first already `reverse` (e.g. triage.sh). Reverse here.
  echo "$comments" | jq -c '[.[] | {
    id: .id,
    body: .body,
    author: { id: .user.id, username: .user.login },
    system: false,
    created_at: .created_at
  }] | reverse' 2> /dev/null || echo "[]"
}

forge_issue_labels_get() {
  local iid="$1"
  _gh_api "/repos/$BOUCLE_PROJECT_ID/issues/$iid/labels" | jq -r '[.[].name] | join(",")' 2> /dev/null || true
}

forge_issue_labels_set() {
  local iid="$1" labels="$2" assignee="${3:-}"
  # GitHub PUT /issues/{n}/labels replaces all labels.
  # Idempotence: GitHub does NOT record a "labeled" event on every PUT
  # if the label set is unchanged (unlike GitLab Resource Label Events).
  # But we still check to avoid unnecessary API calls.
  local current
  current=$(forge_issue_labels_get "$iid")
  # Compare as sorted sets
  local sorted_current sorted_labels
  sorted_current=$(echo "$current" | tr ',' '\n' | sort | tr '\n' ',')
  sorted_labels=$(echo "$labels" | tr ',' '\n' | sort | tr '\n' ',')
  if [ "$sorted_current" != "$sorted_labels" ]; then
    # Build JSON array for GitHub API — the comma-separated list MUST be
    # sent as a real array body. -F "labels[]=$labels" sent the whole CSV
    # as ONE label name (HTTP 422 invalid) — the array was computed but
    # never used. Fail-open like the GitLab backend: a label API hiccup
    # must not kill the calling pipeline under set -e.
    local json_labels
    json_labels=$(echo "$labels" | tr ',' '\n' | jq -R . | jq -s .)
    _gh_api_silent -X PUT "/repos/$BOUCLE_PROJECT_ID/issues/$iid/labels" \
      --input - <<< "$(jq -nc --argjson l "$json_labels" '{labels: $l}')" || true
  fi
  # GitHub's label endpoint cannot carry an assignee: it takes a second
  # request, issued even when the labels did not change (#375).
  [ -n "$assignee" ] && forge_issue_assign "$iid" "$assignee"
}

forge_issue_assign() {
  local iid="$1" user_login="$2"
  [ -z "$user_login" ] && return 0
  # GitHub uses usernames (logins) for assignment, not numeric IDs
  _gh_api_silent -X PATCH "/repos/$BOUCLE_PROJECT_ID/issues/$iid" \
    -f "assignees[]=$user_login" || true
}

forge_issue_close() {
  local iid="$1"
  _gh_api_silent -X PATCH "/repos/$BOUCLE_PROJECT_ID/issues/$iid" \
    -f state=closed || true
}

forge_issue_create() {
  local title="$1" description="$2" labels="${3:-}"
  # Labels must be sent as a JSON array (same lesson as
  # forge_issue_labels_set: -f "labels[]=$labels" 422s on a CSV list).
  local json_labels body
  json_labels=$(printf '%s' "$labels" | tr -d '\n' | jq -R 'split(",") | map(select(length > 0))' 2> /dev/null || echo "[]")
  body=$(jq -nc --arg t "$title" --arg d "$description" --argjson l "$json_labels" \
    '{title: $t, body: $d, labels: $l}')
  # NOTE: _gh_api adds --paginate, which gh rejects for non-GET requests
  # ("the --paginate option is not supported for non-GET requests"). Call
  # gh api directly, same pattern as forge_mr_create below.
  GH_TOKEN="${BOUCLE_TOKEN:-}" gh api -X POST "/repos/$BOUCLE_PROJECT_ID/issues" \
    --input - <<< "$body" 2> /dev/null | jq -r '.number // empty' || true
}

forge_issue_reactions() {
  local iid="$1"
  local resp
  resp=$(_gh_api "/repos/$BOUCLE_PROJECT_ID/issues/$iid/reactions" \
    -H "Accept: application/vnd.github.squirrel-girl-preview+json" 2> /dev/null) || {
    echo "[]"
    return
  }
  # Normalize GitHub .content → canonical .name (contract shape
  # {name, user:{id, username}}); drop reactions outside the canonical set
  # (see forge_reaction_canonical).
  echo "$resp" | jq -r '.[] | [.content, (.user.id // 0), (.user.login // "")] | @tsv' 2> /dev/null \
    | while IFS=$'\t' read -r content uid uname; do
      canon=$(forge_reaction_canonical "$content")
      [ -n "$canon" ] || continue
      jq -nc --arg name "$canon" --arg id "$uid" --arg uname "$uname" \
        '{name: $name, user: {id: ($id | tonumber), username: $uname}}' 2> /dev/null
    done | jq -s '.' 2> /dev/null || echo "[]"
}

forge_issue_add_reaction() {
  local iid="$1" emoji="$2"
  # Map canonical names / emoji aliases / legacy names to GitHub reaction
  # content values via the shared canonical table.
  local content
  case "$(forge_reaction_canonical "$emoji")" in
    thumbsup) content="+1" ;;
    thumbs_down) content="-1" ;;
    smile) content="laugh" ;;
    confused) content="confused" ;;
    heart) content="heart" ;;
    tada) content="hooray" ;;
    rocket) content="rocket" ;;
    eyes) content="eyes" ;;
    *) content="$emoji" ;; # unknown → GitHub rejects (best-effort no-op)
  esac
  _gh_api_silent -X POST "/repos/$BOUCLE_PROJECT_ID/issues/$iid/reactions" \
    -f content="$content" \
    -H "Accept: application/vnd.github.squirrel-girl-preview+json" || true
}

# ── Issue listing ─────────────────────────────────────────────────────────

forge_issue_list_by_label() {
  local label_csv="$1" state="${2:-open}"
  # Map GitLab-style state to GitHub-style
  case "$state" in
    opened) state="open" ;;
    closed) state="closed" ;;
  esac
  _gh_api "/repos/$BOUCLE_PROJECT_ID/issues?state=$state&labels=$label_csv&per_page=100" || echo "[]"
}

forge_issue_list_all() {
  local state="${1:-open}"
  case "$state" in
    opened) state="open" ;;
    closed) state="closed" ;;
  esac
  _gh_api "/repos/$BOUCLE_PROJECT_ID/issues?state=$state&per_page=100" || echo "[]"
}

# forge_issue_list_closed_recent: up to 100 recently closed issues,
# newest-created first, pull requests excluded (contract:
# bin/forge/common.sh). Call gh api directly, one page at a time: _gh_api
# passes --paginate, which would fetch every page and cannot stop at the
# window. At most three pages; stop when 100 issues are gathered or a page
# returns fewer than 100 raw entries. A failure on page 1 prints [] and
# returns non-zero; a failure on page 2 or 3 keeps what was gathered and
# returns 0.
forge_issue_list_closed_recent() {
  local page raw merged collected="[]"
  for page in 1 2 3; do
    raw=$(GH_TOKEN="${BOUCLE_TOKEN:-}" gh api \
      "/repos/${BOUCLE_PROJECT_ID:-}/issues?state=closed&per_page=100&page=${page}&sort=created&direction=desc" 2> /dev/null) || raw=""
    # An API failure, an empty answer and a non-array answer all end up here
    # with an empty $merged.
    merged=$(printf '%s\n%s\n' "$collected" "$raw" | jq -c -s '
      if length == 2 and (.[1] | type) == "array" then
        .[0] + [.[1][] | select(type == "object") | select(has("pull_request") | not) | {
          iid: .number,
          title: (.title // ""),
          description: (.body // ""),
          state: (.state // ""),
          labels: (.labels // []),
          closed_at: (.closed_at // null)
        }] | .[0:100]
      else empty end' 2> /dev/null) || merged=""
    if [ -z "$merged" ]; then
      if [ "$page" -eq 1 ]; then
        echo "[]"
        return 1
      fi
      break
    fi
    collected="$merged"
    if printf '%s\n%s\n' "$collected" "$raw" \
      | jq -e -s '(.[0] | length) >= 100 or (.[1] | length) < 100' > /dev/null 2>&1; then
      break
    fi
  done
  printf '%s\n' "$collected"
}

forge_issue_count_by_label() {
  local label_csv="$1" state="$2"
  local data
  data=$(forge_issue_list_by_label "$label_csv" "$state")
  echo "$data" | jq 'length' 2> /dev/null || echo 0
}

# ── Member listing (onboarding, #339) ─────────────────────────────────────

# forge_member_list — repository collaborators, including outside
# collaborators. Prints one TSV line per collaborator: numeric id, login,
# display name, access level (integer). GitHub exposes no per-collaborator
# state (every collaborator is active); the access level is derived from the
# .permissions booleans: admin/maintain → 40, push → 30, pull → 20, otherwise
# 10. Best-effort like the other list helpers: an API failure prints nothing.
forge_member_list() {
  local out
  out=$(_gh_api "/repos/$BOUCLE_PROJECT_ID/collaborators?affiliation=all&per_page=100") || return 0
  [ -n "$out" ] || return 0
  printf '%s\n' "$out" | jq -r '
    .[] | select((.login // "") != "")
    | [(.id // 0), .login, (.name // ""),
       (if (.permissions.admin // false) then 40
        elif (.permissions.maintain // false) then 40
        elif (.permissions.push // false) then 30
        elif (.permissions.pull // false) then 20
        else 10 end)]
    | @tsv
  ' 2> /dev/null || true
}

# ── Welcome-issue lookup (onboarding dedup, #410) ─────────────────────────

# forge_onboard_issue_lookup [login] — the IID of the welcome issue already
# created for <login> (ANY state), or of any welcome issue when no login is
# given; prints nothing when there is none. Exits non-zero when the search
# itself failed, so the sweep can fail CLOSED instead of mailing a duplicate.
# Contract in bin/forge/common.sh.
#
# Deliberately the ISSUE LIST, not the search API: the search index lags a
# freshly created issue by up to a minute, so a sweep running right after the
# previous one would read "none" and mail the member again — the exact
# duplicate this lookup exists to prevent. The newest page (100, newest
# first) always carries a welcome issue created by this feature; `gh api`
# without --paginate keeps it to one bounded request.
forge_onboard_issue_lookup() {
  local login="${1:-}" resp rc=0 iid b64 desc
  [ -n "${BOUCLE_PROJECT_ID:-}" ] || return 1
  resp=$(GH_TOKEN="${BOUCLE_TOKEN:-}" gh api \
    "/repos/$BOUCLE_PROJECT_ID/issues?state=all&sort=created&direction=desc&per_page=100" 2> /dev/null) || rc=$?
  if [ "$rc" -ne 0 ] || [ -z "$resp" ]; then
    return 1
  fi
  printf '%s' "$resp" | jq -e 'type == "array"' > /dev/null 2>&1 || return 1
  while IFS=$'\t' read -r iid b64; do
    [ -n "$iid" ] || continue
    desc=$(printf '%s' "$b64" | base64 -d 2> /dev/null || true)
    if forge_onboard_marker_matches "$desc" "$login"; then
      printf '%s' "$iid"
      return 0
    fi
  done < <(printf '%s' "$resp" | jq -r \
    '.[] | select(.pull_request == null)
     | [(.number // "" | tostring), ((.body // "") | @base64)] | @tsv' 2> /dev/null)
  return 0
}

# forge_marker_issue_lookup <marker> — see the contract in bin/forge/common.sh.
# Any state, exact whole-line match on the returned body, fail closed on a
# failed search: a non-zero exit, an empty response and a non-array response
# all mean "could not answer", never "the marker is absent". Pull requests are
# never issues and are filtered before the marker is even looked at.
forge_marker_issue_lookup() {
  local marker="${1:-}" resp rc=0 iid b64 desc
  [ -n "$marker" ] || return 1
  [ -n "${BOUCLE_PROJECT_ID:-}" ] || return 1
  resp=$(GH_TOKEN="${BOUCLE_TOKEN:-}" gh api \
    "/repos/$BOUCLE_PROJECT_ID/issues?state=all&sort=created&direction=desc&per_page=100" 2> /dev/null) || rc=$?
  if [ "$rc" -ne 0 ] || [ -z "$resp" ]; then
    return 1
  fi
  printf '%s' "$resp" | jq -e 'type == "array"' > /dev/null 2>&1 || return 1
  while IFS=$'\t' read -r iid b64; do
    [ -n "$iid" ] || continue
    desc=$(printf '%s' "$b64" | base64 -d 2> /dev/null || true)
    if forge_marker_matches "$desc" "$marker"; then
      printf '%s' "$iid"
      return 0
    fi
  done < <(printf '%s' "$resp" | jq -r \
    '.[] | select(.pull_request == null)
     | [(.number // "" | tostring), ((.body // "") | @base64)] | @tsv' 2> /dev/null)
  return 0
}

# ── Issue update ──────────────────────────────────────────────────────────

forge_issue_update() {
  local iid="$1" key="$2" value="$3"
  # GitHub uses "body" for the issue description; the engine's callers
  # (boucle_board_upsert, triage depends-on marker) pass "description"
  # — the GitLab field name. Translate it so callers stay forge-agnostic.
  # Without this, the PATCH returns 200 (GitHub ignores unknown fields)
  # but changes nothing: the board refreshes on paper, never on the forge.
  [ "$key" = "description" ] && key="body"
  _gh_api_silent -X PATCH "/repos/$BOUCLE_PROJECT_ID/issues/$iid" \
    -f "$key=$value" || true
}

# ── Issue links ───────────────────────────────────────────────────────────

forge_issue_links() {
  # GitHub has no direct REST issue-links endpoint for cross-references.
  # Sub-issue relationships are handled by forge_work_item_children.
  echo "[]"
}

forge_issue_link_relates_to() {
  # GitHub sub-issues use a different mechanism handled by
  # forge_work_item_link_parent. No-op.
  return 0
}

# ── Note operations ───────────────────────────────────────────────────────

forge_issue_note_get() {
  local iid="$1" note_id="$2"
  # GitHub issue comments use /issues/comments/:id (note_id = comment id)
  _gh_api "/repos/$BOUCLE_PROJECT_ID/issues/comments/$note_id" || true
}

forge_issue_note_update() {
  local iid="$1" note_id="$2" new_body="$3" rc=0
  new_body=$(stamp_agent_marker "$new_body")
  _gh_api_silent -X PATCH "/repos/$BOUCLE_PROJECT_ID/issues/comments/$note_id" \
    -f body="$new_body" || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "WARN: forge_issue_note_update failed (rc=$rc) for issue #$iid note $note_id" >&2
  fi
  return "$rc"
}

forge_mr_note_update() {
  local mr_iid="$1" note_id="$2" new_body="$3" rc=0
  new_body=$(stamp_agent_marker "$new_body")
  # GitHub PR issue-style comments use the same endpoint as issue comments
  _gh_api_silent -X PATCH "/repos/$BOUCLE_PROJECT_ID/issues/comments/$note_id" \
    -f body="$new_body" || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "WARN: forge_mr_note_update failed (rc=$rc) for PR #$mr_iid note $note_id" >&2
  fi
  return "$rc"
}

forge_note_delete() {
  local kind="$1" object_iid="$2" note_id="$3"
  # GitHub uses the same endpoint for all issue/PR comments
  _gh_api_silent -X DELETE "/repos/$BOUCLE_PROJECT_ID/issues/comments/$note_id" || true
}

# ── MR lookup + approvals + assign + close ────────────────────────────────

forge_mr_lookup_by_branch() {
  local branch="$1" state="${2:-open}"
  # GitHub API has only open/closed/all states — no "merged".
  # A merged PR is a closed PR with .merged == true. Normalize "merged"
  # to "closed" and filter by .merged downstream so the merger's
  # already-merged detection works on GitHub Actions.
  local merged_filter=0
  case "$state" in
    opened) state="open" ;;
    closed) state="closed" ;;
    merged)
      state="closed"
      merged_filter=1
      ;;
  esac
  local encoded
  encoded=$(printf '%s' "$branch" | jq -sRr @uri)
  # GitHub requires "owner:branch" format for the head filter.
  local owner="${BOUCLE_PROJECT_ID%%/*}"
  # Prefix matching for the protocol key "boucle/<digits>": the ACTUAL worker
  # branch is "boucle/<iid>-<slug>" (readable, deterministic), so an exact
  # head match on the bare key would miss it. When the arg is a bare
  # boucle/<digits> key, first try the exact match (backward compat with
  # legacy branches), then fall back to listing PRs and filtering by prefix.
  if printf '%s' "$branch" | grep -qE '^boucle/[0-9]+$'; then
    local exact
    exact=$(_gh_api "/repos/$BOUCLE_PROJECT_ID/pulls?head=$owner:$encoded&state=$state&per_page=1" 2> /dev/null \
      | jq -r '.[0].number // empty' 2> /dev/null || true)
    if [ -n "$exact" ]; then
      # When searching for "merged", verify the PR is actually merged.
      if [ "$merged_filter" -eq 1 ]; then
        local is_merged
        is_merged=$(_gh_api "/repos/$BOUCLE_PROJECT_ID/pulls/$exact" 2> /dev/null \
          | jq -r '.merged // false' 2> /dev/null || echo false)
        [ "$is_merged" = "true" ] && echo "$exact" && return 0
      else
        echo "$exact"
        return 0
      fi
    fi
    # No exact match — list PRs in the requested state and filter by prefix.
    # When merged_filter=1, also filter by merged. FILTER ON .merged_at, not
    # .merged: the GitHub pulls LIST endpoint never populates .merged (it is
    # null even for merged PRs — verified 2026-08 on boucle.dev, every closed
    # PR with merged_at set returned merged:null), only the SINGLE-PR fetch
    # does. Gating the doctor's merged-PR detection on .merged made every
    # merged PR vanish from its scan → false "no open or merged PR found"
    # escalations to boucle:human (issue #113).
    if [ "$merged_filter" -eq 1 ]; then
      _gh_api "/repos/$BOUCLE_PROJECT_ID/pulls?state=$state&per_page=100" 2> /dev/null \
        | jq -r --arg re "^${branch}(-|$)" '[.[] | select(((.head.ref // "") | test($re)) and (.merged_at != null))] | first | .number // empty' 2> /dev/null || true
    else
      _gh_api "/repos/$BOUCLE_PROJECT_ID/pulls?state=$state&per_page=100" 2> /dev/null \
        | jq -r --arg re "^${branch}(-|$)" '[.[] | select((.head.ref // "") | test($re))] | first | .number // empty' 2> /dev/null || true
    fi
    return 0
  fi
  # Non-boucle/<digits> branch — exact head match. Same merged_at rule as
  # the prefix path: list responses leave .merged null even for merged PRs.
  if [ "$merged_filter" -eq 1 ]; then
    _gh_api "/repos/$BOUCLE_PROJECT_ID/pulls?head=$owner:$encoded&state=$state&per_page=1" 2> /dev/null \
      | jq -r '[.[] | select(.merged_at != null)] | first | .number // empty' 2> /dev/null || true
  else
    _gh_api "/repos/$BOUCLE_PROJECT_ID/pulls?head=$owner:$encoded&state=$state&per_page=1" 2> /dev/null \
      | jq -r '.[0].number // empty' 2> /dev/null || true
  fi
}

forge_mr_list() {
  # List open PRs, normalized to the shape consumed by the automerge sweep
  # (lib/boucle.sh boucle_bot_pr_sweep):
  #   [{ iid, author, title, labels (CSV), draft, source_branch, head_sha, body }]
  # --paginate: grouped-bot seasons can briefly exceed 100 open PRs.
  local out
  # Capture FIRST — jq exits 0 on empty input, so a bare `... | jq || echo`
  # would swallow an _gh_api failure and return nothing instead of "[]".
  out=$(_gh_api "/repos/$BOUCLE_PROJECT_ID/pulls?state=open&per_page=100" 2> /dev/null \
    | jq -c 'map({
        iid: .number,
        author: (.user.login // ""),
        title: (.title // ""),
        labels: ((.labels // []) | map(.name // "") | join(",")),
        draft: (.draft // false),
        source_branch: (.head.ref // ""),
        head_sha: (.head.sha // ""),
        body: (.body // "")
      })' 2> /dev/null) || true
  printf '%s\n' "${out:-[]}"
}

forge_mr_merge_status() {
  local mr_iid="$1"
  # GitHub's mergeable_state: "clean" means mergeable with all checks green,
  # "unstable" means mergeable BUT non-required checks are failing or still
  # pending, "dirty" means conflict, "blocked" means branch protection
  # (required checks/reviews) is not satisfied, "unknown" means GitHub is
  # still computing. Normalize to the GitLab-style status the merger expects
  # (mergeable/conflict/blocked/checking) so the forge layer is
  # vocabulary-agnostic.
  # NEVER report "unstable" as mergeable: that merged PRs with red checks
  # into the default branch (2026-08: recurring shfmt failures landed on
  # main because the check job is not a required check). Report it as
  # "checking" so the merger waits for the checks to settle — clean →
  # mergeable, failed → stays unstable until the MWPS/escalation path.
  _gh_api "/repos/$BOUCLE_PROJECT_ID/pulls/$mr_iid" 2> /dev/null \
    | jq -r '
      if .mergeable_state == "clean" then "mergeable"
      elif .mergeable_state == "unstable" then "checking"
      elif .mergeable_state == "dirty" then "conflict"
      elif .mergeable_state == "blocked" then "blocked"
      else (.mergeable_state // "unknown") end
    ' 2> /dev/null || echo "unknown"
}

forge_mr_approvals() {
  local mr_iid="$1"
  local reviews
  reviews=$(_gh_api "/repos/$BOUCLE_PROJECT_ID/pulls/$mr_iid/reviews" 2> /dev/null) || {
    echo "false"
    return
  }
  echo "$reviews" | jq -r '[.[] | select(.state=="APPROVED")] | length > 0' 2> /dev/null || echo "false"
}

forge_mr_assign() {
  local mr_iid="$1" user_login="$2"
  [ -z "$user_login" ] && return 0
  _gh_api_silent -X PATCH "/repos/$BOUCLE_PROJECT_ID/pulls/$mr_iid" \
    -f "assignees[]=$user_login" || true
}

forge_mr_close() {
  local mr_iid="$1"
  _gh_api_silent -X PATCH "/repos/$BOUCLE_PROJECT_ID/pulls/$mr_iid" \
    -f state=closed || true
}

forge_branch_delete() {
  local branch="$1"
  local encoded
  encoded=$(printf '%s' "$branch" | jq -sRr @uri)
  _gh_api_silent -X DELETE "/repos/$BOUCLE_PROJECT_ID/git/refs/heads/$encoded" || true
}

forge_branch_list() {
  local prefix="${1:-}"
  local branches
  branches=$(_gh_api "/repos/$BOUCLE_PROJECT_ID/branches?per_page=100" 2> /dev/null) || return 1
  if [ -n "$prefix" ]; then
    echo "$branches" | jq -r --arg p "$prefix" '.[] | select(.name | startswith($p)) | .name' 2> /dev/null
  else
    echo "$branches" | jq -r '.[].name' 2> /dev/null
  fi
}

# ── Note reactions ────────────────────────────────────────────────────────

forge_note_reactions() {
  local kind="$1" object_iid="$2" note_id="$3"
  local resp
  resp=$(_gh_api -X GET "/repos/$BOUCLE_PROJECT_ID/issues/comments/$note_id/reactions" \
    -H "Accept: application/vnd.github.squirrel-girl-preview+json" 2> /dev/null) || {
    echo "[]"
    return
  }
  # Normalize GitHub .content → canonical .name (contract shape
  # {name, user:{id, username}}); drop reactions outside the canonical set
  # (see forge_reaction_canonical).
  echo "$resp" | jq -r '.[] | [.content, (.user.id // 0), (.user.login // "")] | @tsv' 2> /dev/null \
    | while IFS=$'\t' read -r content uid uname; do
      canon=$(forge_reaction_canonical "$content")
      [ -n "$canon" ] || continue
      jq -nc --arg name "$canon" --arg id "$uid" --arg uname "$uname" \
        '{name: $name, user: {id: ($id | tonumber), username: $uname}}' 2> /dev/null
    done | jq -s '.' 2> /dev/null || echo "[]"
}

# ── Attachment upload ─────────────────────────────────────────────────────

# Cache the numeric repository ID (required by the uploads.github.com
# endpoint). Resolved once per process via the REST API.
_GH_REPO_ID_CACHE=""

forge_attachment_upload() {
  # GitHub's native attachment upload API — the same endpoint the web UI
  # uses for drag-and-drop image attachments in issue/PR comments.
  #
  #   POST https://uploads.github.com/user-attachments/assets
  #     ?name=<filename>&content_type=<mime>&repository_id=<numeric>
  #   Headers: Authorization: Bearer <PAT>, Accept: application/json,
  #            Content-Type: <mime>
  #   Body: raw file bytes
  #   Response: 201 → {"url":"https://github.com/user-attachments/assets/<uuid>"}
  #
  # The returned URL renders in ![alt](url) in issue/PR comments — it is
  # the same URL format GitHub's web UI produces for drag-and-drop
  # attachments. Requires push access to the repo (the bot PAT has `repo`
  # scope). Fail-open: any error → return 0 with no output → caller posts
  # fallback note, never blocks the loop.
  #
  # 4th arg ([embed|full], see the common.sh contract) is accepted and
  # ignored: the GitHub asset URL (https://github.com/user-attachments/
  # assets/<uuid>) is absolute and canonical in both modes — there is no
  # legacy/ID-based route split like GitLab's.
  local iid="$1" file_path="$2" filename="$3"
  [ -z "$file_path" ] || [ ! -s "$file_path" ] && return 0
  [ -z "$filename" ] && filename="$(basename "$file_path")"

  local host="${BOUCLE_FORGE_HOST:-github.com}"

  # Resolve the numeric repository ID (cached per process).
  if [ -z "$_GH_REPO_ID_CACHE" ]; then
    _GH_REPO_ID_CACHE=$(curl -sf -H "Authorization: Bearer ${BOUCLE_TOKEN:-}" \
      "https://api.$host/repos/$BOUCLE_PROJECT_ID" \
      2> /dev/null | jq -r '.id // empty' 2> /dev/null) || return 0
  fi
  [ -z "$_GH_REPO_ID_CACHE" ] && return 0

  # Detect the MIME type from the file extension.
  local mime="application/octet-stream"
  case "$filename" in
    *.png) mime="image/png" ;;
    *.jpg | *.jpeg) mime="image/jpeg" ;;
    *.gif) mime="image/gif" ;;
    *.webp) mime="image/webp" ;;
    *.svg) mime="image/svg+xml" ;;
    *.pdf) mime="application/pdf" ;;
  esac

  # Upload the raw file bytes. --data-binary preserves the exact bytes
  # (no newline mangling like --data would do).
  local response
  response=$(curl -sf -X POST \
    -H "Authorization: Bearer ${BOUCLE_TOKEN:-}" \
    -H "Accept: application/json" \
    -H "Content-Type: $mime" \
    --data-binary "@$file_path" \
    "https://uploads.$host/user-attachments/assets?name=$filename&content_type=$mime&repository_id=$_GH_REPO_ID_CACHE" \
    2> /dev/null) || return 0

  # Extract the asset URL — renders in ![alt](url) in issue/PR comments.
  local asset_url
  asset_url=$(printf '%s' "$response" | jq -r '.url // empty' 2> /dev/null) || return 0

  [ -n "$asset_url" ] && echo "$asset_url"
}

forge_branch_url() {
  local branch="$1"
  [ -z "${BOUCLE_FORGE_HOST:-}" ] && return 0
  [ -z "${BOUCLE_PROJECT_PATH:-}" ] && return 0
  echo "https://$BOUCLE_FORGE_HOST/$BOUCLE_PROJECT_PATH/tree/$branch"
}

# ── MR (PR) operations ────────────────────────────────────────────────────

forge_mr_get() {
  local mr_iid="$1"
  _gh_api "/repos/$BOUCLE_PROJECT_ID/pulls/$mr_iid" || true
}

forge_mr_note() {
  local mr_iid="$1" message="$2" rc=0
  message=$(stamp_agent_marker "$message")
  # PR comments use the same issues/{n}/comments endpoint
  _gh_api_silent -X POST "/repos/$BOUCLE_PROJECT_ID/issues/$mr_iid/comments" \
    -f body="$message" || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "WARN: forge_mr_note failed (rc=$rc) for PR #$mr_iid — the human was NOT notified of this message" >&2
  fi
  return "$rc"
}

forge_mr_notes() {
  local mr_iid="$1"
  forge_issue_notes "$mr_iid"
}

forge_mr_create() {
  local source_branch="$1" target_branch="$2" title="$3" description="$4"
  local out number
  out=$(GH_TOKEN="${BOUCLE_TOKEN:-}" gh api -X POST "/repos/$BOUCLE_PROJECT_ID/pulls" \
    -f head="$source_branch" -f base="$target_branch" \
    -f title="$title" -f body="$description" 2>&1) || {
    echo "ERROR: forge_mr_create failed: $(printf '%s' "$out" | jq -r '.message // empty' 2> /dev/null || printf '%s' "$out")" >&2
    return 1
  }
  number=$(printf '%s' "$out" | jq -r '.number // empty' 2> /dev/null)
  if [ -z "$number" ]; then
    echo "ERROR: forge_mr_create returned no PR number (is BOUCLE_TOKEN a classic PAT with 'repo' scope?)" >&2
    return 1
  fi
  echo "$number"
}

forge_mr_update() {
  local mr_iid="$1" title="$2" description="$3"
  local -a args=(-X PATCH "/repos/$BOUCLE_PROJECT_ID/pulls/$mr_iid")
  [ -n "$title" ] && args+=(-f title="$title")
  [ -n "$description" ] && args+=(-f body="$description")
  _gh_api_silent "${args[@]}" || true
}

forge_mr_merge() {
  local mr_iid="$1"
  # Poll mergeable_state for up to 10 min (60×10s). Poll count and sleep are
  # env-overridable so unit tests can exercise the loop without waiting.
  local i state resp sha err
  local max_polls="${BOUCLE_MERGE_POLL_MAX:-60}" poll_sleep="${BOUCLE_MERGE_POLL_SLEEP:-10}"
  state="unknown"
  for i in $(seq 1 "$max_polls"); do
    state=$(_gh_api "/repos/$BOUCLE_PROJECT_ID/pulls/$mr_iid" | jq -r '.mergeable_state // "unknown"')
    case "$state" in
      clean)
        # mergeable, checks green — squash merge. Echo the merge commit SHA
        # on stdout so the caller (merger.sh) can record it and chain to
        # post-merge. An empty SHA means the PUT failed. Without echoing the
        # SHA, MERGE_SHA was always empty and EVERY successful merge was
        # reported as "merge API call failed".
        #
        # Call gh api DIRECTLY (not _gh_api): _gh_api adds --paginate,
        # which gh rejects for non-GET requests ("the --paginate option is
        # not supported for non-GET requests"). The error goes to stderr
        # which _gh_api discards, so resp is empty and the merge is
        # reported as failed even though the PUT never ran. Same pattern
        # as forge_issue_create (see NOTE above). Capture stderr so real
        # merge failures are diagnosable instead of silent.
        err=$(mktemp)
        resp=$(GH_TOKEN="${BOUCLE_TOKEN:-}" gh api -X PUT \
          "/repos/$BOUCLE_PROJECT_ID/pulls/$mr_iid/merge" \
          -f merge_method=squash 2> "$err") || true
        sha=$(printf '%s' "$resp" | jq -r '.sha // empty' 2> /dev/null)
        if [ -n "$sha" ]; then
          rm -f "$err"
          echo "$sha"
          return 0
        fi
        # Empty SHA — surface the gh api error so the failure is
        # diagnosable instead of a silent "merge API call failed".
        echo "forge_mr_merge: PUT /pulls/$mr_iid/merge returned no SHA." >&2
        [ -s "$err" ] && {
          echo "  gh api stderr:" >&2
          sed 's/^/    /' "$err" >&2
        }
        rm -f "$err"
        ;;
      unstable)
        # Mergeable BUT non-required checks are failing or pending. Wait for
        # them to settle: green flips the state to clean (merged above), red
        # keeps it unstable until the poll window ends (refused below).
        # NEVER merge on unstable — that is how code failing the repo's own
        # check gate lands on the default branch (2026-08: recurring shfmt
        # failures merged through to main).
        sleep "$poll_sleep"
        ;;
      blocked | dirty | unknown)
        # blocked: waiting on required reviews/checks
        # dirty: merge conflict
        if [ "$state" = "dirty" ]; then
          echo "forge_mr_merge: PR #$mr_iid has merge conflicts — cannot merge." >&2
          return 1
        fi
        sleep "$poll_sleep"
        ;;
      *)
        sleep "$poll_sleep"
        ;;
    esac
  done
  # Still unstable after the poll window: the checks stayed red. Refuse —
  # merging would put code that fails the repo's own gate on the default
  # branch. The merger treats the empty SHA as a failed merge and escalates.
  if [ "$state" = "unstable" ]; then
    echo "forge_mr_merge: PR #$mr_iid still has failing status checks after $((max_polls * poll_sleep))s (mergeable_state=unstable) — refusing to merge red checks." >&2
    return 1
  fi
  # Still not mergeable after 10 min — try anyway and report.
  # Call gh api DIRECTLY (not _gh_api): _gh_api adds --paginate, which gh
  # rejects for non-GET requests. See the NOTE in the clean branch
  # above and at forge_issue_create.
  err=$(mktemp)
  resp=$(GH_TOKEN="${BOUCLE_TOKEN:-}" gh api -X PUT \
    "/repos/$BOUCLE_PROJECT_ID/pulls/$mr_iid/merge" \
    -f merge_method=squash 2> "$err") || true
  sha=$(printf '%s' "$resp" | jq -r '.sha // empty' 2> /dev/null)
  if [ -n "$sha" ]; then
    rm -f "$err"
    echo "$sha"
    return 0
  fi
  echo "forge_mr_merge: final PUT /pulls/$mr_iid/merge returned no SHA." >&2
  [ -s "$err" ] && {
    echo "  gh api stderr:" >&2
    sed 's/^/    /' "$err" >&2
  }
  rm -f "$err"
}

forge_mr_approve() {
  local mr_iid="$1"
  _gh_api_silent -X POST "/repos/$BOUCLE_PROJECT_ID/pulls/$mr_iid/reviews" \
    -f event=APPROVE || true
}

forge_mr_rebase() {
  # GitHub doesn't have a direct rebase API via gh; the CI job does
  # git rebase locally and force-pushes. This is a no-op stub.
  return 0
}

# ── MR diff + check suites (review modes) ──────────────────────────────────

forge_mr_diff() {
  local mr_iid="$1"
  GH_TOKEN="${BOUCLE_TOKEN:-}" gh pr diff "$mr_iid" \
    --repo "$BOUCLE_PROJECT_ID" 2> /dev/null || true
}

# forge_mr_changed_paths <mr_iid> — the paths an MR touches, one per line.
# Consumed by the ops MR classification (#192). Fail-open to an empty list:
# the classifier then answers `code` (the stricter class).
forge_mr_changed_paths() {
  local mr_iid="$1"
  _gh_api --paginate "/repos/$BOUCLE_PROJECT_ID/pulls/$mr_iid/files?per_page=100" \
    | jq -r '.[].filename // empty' 2> /dev/null || true
}

# forge_release_body <tag> — the description of the release at <tag>, or
# nothing. Consumed by the ops release gate (#193) to read `ops-skip: <host>`
# lines. Fail-open to empty: no release, no skip granted (the stricter answer).
forge_release_body() {
  local tag="${1:-}"
  [ -n "$tag" ] || return 0
  _gh_api "/repos/$BOUCLE_PROJECT_ID/releases/tags/$tag" 2> /dev/null \
    | jq -r '.body // empty' 2> /dev/null || true
}

# forge_mr_labels_get <mr_iid> — CSV of the MR's labels. On GitHub a PR is an
# issue, so the issues labels endpoint answers for PRs too.
forge_mr_labels_get() {
  forge_issue_labels_get "$1"
}

# forge_mr_labels_set <mr_iid> <labels-csv> — replace the MR's label set.
# Same endpoint as issues on GitHub; the caller owns idempotence.
forge_mr_labels_set() {
  local mr_iid="$1" labels="$2"
  local json_labels
  json_labels=$(echo "$labels" | tr ',' '\n' | jq -R . | jq -s .)
  _gh_api_silent -X PUT "/repos/$BOUCLE_PROJECT_ID/issues/$mr_iid/labels" \
    --input - <<< "$(jq -nc --argjson l "$json_labels" '{labels: $l}')" || true
}

forge_mr_check_suites() {
  local mr_iid="$1" head_sha="$2"
  # Fetch check runs for the head commit of the PR
  local raw_data
  raw_data=$(_gh_api "/repos/$BOUCLE_PROJECT_ID/commits/$head_sha/check-runs" 2> /dev/null) || {
    echo "[boucle] WARN: forge_mr_check_suites API call failed (gh api commits/$head_sha/check-runs)" >&2
    echo "[]"
    return
  }
  echo "$raw_data" \
    | jq -c '.check_runs // [] | map({name: .name, status: .status, conclusion: .conclusion})' 2> /dev/null \
    || {
      echo "[boucle] WARN: forge_mr_check_suites jq parse failed" >&2
      echo "[]"
    }
}

forge_commit_check_suites() {
  local sha="$1"
  local raw_data
  raw_data=$(_gh_api "/repos/$BOUCLE_PROJECT_ID/commits/$sha/check-runs" 2> /dev/null) || {
    echo "[boucle] WARN: forge_commit_check_suites API call failed (gh api commits/$sha/check-runs)" >&2
    echo "[]"
    return
  }
  echo "$raw_data" \
    | jq -c '.check_runs // [] | map({name: .name, status: .status, conclusion: .conclusion})' 2> /dev/null \
    || {
      echo "[boucle] WARN: forge_commit_check_suites jq parse failed" >&2
      echo "[]"
    }
}

# ── Hierarchy / parent-child ──────────────────────────────────────────────

forge_work_item_global_id() {
  # GitHub has no work-items API equivalent. Return empty — callers
  # fall back to body parsing + REST links.
  echo ""
}

forge_work_item_children() {
  local parent_iid="$1"
  # GitHub sub-issues API (if available) or timeline events fallback.
  # Try the sub-issues endpoint first (GitHub added sub-issues in 2025).
  local children
  children=$(_gh_api "/repos/$BOUCLE_PROJECT_ID/issues/$parent_iid/sub_issues" 2> /dev/null) || children=""
  if [ -n "$children" ] && [ "$children" != "[]" ]; then
    # Normalize: .number → .iid, .state → .state, .title → .title
    echo "$children" | jq -c '[.[] | {iid: .number, state: .state, title: .title}]' 2> /dev/null || echo "[]"
    return
  fi
  # Fallback: parse body for "## Parent issue" marker (legacy boucle)
  # and check timeline for cross-references
  echo "[]"
}

forge_work_item_link_parent() {
  local child_iid="$1" parent_iid="$2"
  # GitHub sub-issues API: POST /repos/{owner}/{repo}/issues/{n}/sub_issues
  # body: {"sub_issue_id": <child_number>, ...}
  # sub_issue_id MUST be an integer — -f sends a string (422), -F sends a
  # typed JSON value. If the API fails (not available, 403, etc.), the
  # function returns 0 — the ## Parent issue body section is the final
  # navigation fallback, and the split-parent marker comment is forge-agnostic.
  local child_data child_node_id
  child_data=$(_gh_api "/repos/$BOUCLE_PROJECT_ID/issues/$child_iid") || true
  child_node_id=$(echo "$child_data" | jq -r '.node_id // empty')
  if [ -n "$child_node_id" ]; then
    _gh_api_silent -X POST "/repos/$BOUCLE_PROJECT_ID/issues/$parent_iid/sub_issues" \
      -F sub_issue_id="$child_iid" || true
  fi
}

# ── Attachments ───────────────────────────────────────────────────────────

forge_attachments_extract() {
  local text="$1"
  # GitHub attachment URL formats:
  # 1. https://github.com/user-attachments/assets/<id>
  # 2. https://user-images.githubusercontent.com/<user>/<id>.<ext>
  # 3. Camo URLs: https://camo.githubusercontent.com/<hash> (proxied)
  echo "$text" | grep -oE 'https://(github\.com/user-attachments/assets/[a-zA-Z0-9_-]+|user-images\.githubusercontent\.com/[0-9]+/[a-zA-Z0-9-]+\.[a-zA-Z0-9]+)' || true
}

forge_attachment_download() {
  local url="$1" dest="$2"
  # GitHub attachment URLs are publicly accessible (no auth needed for
  # public repos), but we pass the token for private repos.
  curl -sL -o "$dest" \
    -H "Authorization: Bearer ${BOUCLE_TOKEN:-}" \
    -H "Accept: application/octet-stream" \
    "$url" 2> /dev/null || true
}

# ── Pipeline / workflow triggering ───────────────────────────────────────

forge_trigger_token_status() {
  # GitHub has no separate pipeline trigger token — workflow dispatches use
  # the bot PAT, and forge_trigger_role's WARN covers that failure mode.
  # Contract requires the stub (bin/forge/common.sh).
  echo "skipped"
  return 0
}

forge_trigger_role() {
  local issue_iid="$1" role="$2"
  shift 2
  # GitHub: trigger via workflow_dispatch API
  # POST /repos/{owner}/{repo}/actions/workflows/boucle.yml/dispatches
  # Body: {"ref": "main", "inputs": {"BOUCLE_ISSUE": "...", "BOUCLE_ROLE": "..."}}
  # The inputs field MUST be a JSON object. -f inputs="$inputs" sent the
  # JSON as a STRING (HTTP 422) so every chained trigger (triage
  # chain_to_role, doctor worker re-trigger) silently failed. Build the
  # body with jq and stream it via --input.
  local inputs_json
  inputs_json=$(jq -nc --arg iid "$issue_iid" --arg role "$role" \
    '{BOUCLE_ISSUE: $iid, BOUCLE_ROLE: $role}')
  local kv key val
  for kv in "$@"; do
    key="${kv%%=*}"
    val="${kv#*=}"
    inputs_json=$(printf '%s' "$inputs_json" | jq -c --arg k "$key" --arg v "$val" '.[$k] = $v')
  done
  # Fail-open with a LOUD warning (same contract as bin/forge/gitlab.sh).
  # _gh_api_silent hides the status; a revoked PAT or a renamed workflow
  # would fail every chained re-trigger invisibly. Log the failure so the
  # job log shows it — the status board's trigger-health line surfaces it
  # for humans.
  if ! _gh_api_silent -X POST "/repos/$BOUCLE_PROJECT_ID/actions/workflows/boucle.yml/dispatches" \
    --input - <<< "$(jq -nc --arg ref "${BOUCLE_DEFAULT_BRANCH:-main}" --argjson inputs "$inputs_json" '{ref: $ref, inputs: $inputs}')"; then
    echo "[boucle] WARN: forge_trigger_role issue=$issue_iid role=${role:-none} → workflow dispatch failed" \
      "(role NOT re-triggered — check the gh CLI auth and that the boucle workflow exists)" >&2
  fi
}

# forge_triage_handoff <issue_iid>
#
# A no-op on GitHub. The workflow runs triage in the same run as dispatch:
# the dispatch step publishes the issue as its `issue-iid` output and the
# triage job's `if` consumes it, so a no-op dispatch never starts a triage
# job there. A second, dispatched run would triage the issue twice (#371).
forge_triage_handoff() {
  return 0
}

# forge_intake_counts <since_iso>
# Prints nothing: this backend has no cheap listing of the loop's jobs, so
# the count is unknown and the callers say so (#372).
forge_intake_counts() {
  return 0
}

forge_pipeline_list_active() {
  local issue_iid="$1"
  # "Active" is queued + pending + in_progress: a run waiting for a runner
  # is just as in-flight as a running one (issue #271 — a guard blind to
  # queued runs re-triggers on top of them).
  local st runs result="[]" run_id run_detail match
  for st in in_progress queued pending; do
    runs=$(_gh_api "/repos/$BOUCLE_PROJECT_ID/actions/runs?status=$st&per_page=100") || continue
    # Filter by BOUCLE_ISSUE input — need to fetch each run's details
    # (GitHub doesn't expose inputs in the list endpoint)
    for run_id in $(echo "$runs" | jq -r '.workflow_runs[].id' 2> /dev/null); do
      run_detail=$(_gh_api "/repos/$BOUCLE_PROJECT_ID/actions/runs/$run_id") || continue
      match=$(echo "$run_detail" | jq -r --arg iid "$issue_iid" '.inputs.BOUCLE_ISSUE // empty | select(. == $iid)')
      [ -n "$match" ] && result=$(echo "$result" | jq --arg id "$run_id" --arg s "$st" '. + [{id:($id | tonumber),status:$s}]')
    done
  done
  echo "$result"
}

forge_issue_label_events() {
  # GitHub has no label-events resource: the timeline API is the only
  # source and it needs a special Accept header. Return [] — callers'
  # label-age guards MUST fail open on an empty list.
  echo "[]"
}

forge_pipeline_status_for_ref() {
  local ref="$1" event="${2:-push}"
  # Get the latest workflow run for the given branch/ref
  local runs
  runs=$(_gh_api "/repos/$BOUCLE_PROJECT_ID/actions/runs?branch=$ref&per_page=1&event=$event" 2> /dev/null) || {
    echo "unknown"
    return
  }
  echo "$runs" | jq -r '.workflow_runs[0].conclusion // .workflow_runs[0].status // "unknown"' 2> /dev/null || echo "unknown"
}

# ── User / bot resolution ─────────────────────────────────────────────────

forge_resolve_user_id() {
  local username="$1"
  _gh_api "/users/$username" | jq -r '.id // empty' || true
}

forge_current_user_login() {
  # No --paginate: /user is a single object, and gh api --paginate on a
  # non-array response is a no-op but adds a round trip.
  GH_TOKEN="${BOUCLE_TOKEN:-}" gh api /user 2> /dev/null | jq -r '.login // empty' 2> /dev/null || true
}

# ── Webhook payload parsing ──────────────────────────────────────────────

forge_parse_webhook() {
  local payload="$1"
  # GitHub webhook payloads have different structure per event type.
  # The workflow receives the payload in $GITHUB_EVENT_PATH.
  echo "$payload" | jq -c '{
    event_type: .action,
    action: .action,
    object_iid: (.issue.number // .pull_request.number // .number // empty),
    object_kind: (if .issue then "issue" elif .pull_request then "pull_request" else .action end),
    is_system: false,
    actor: (.sender.login // .comment.user.login // empty),
    body: (.comment.body // .issue.body // .pull_request.body // empty),
    branch: (.pull_request.head.ref // .ref // empty)
  }' 2> /dev/null || echo '{}'
}

forge_webhook_issue_iid() {
  local payload="$1"
  echo "$payload" | jq -r '.issue.number // .pull_request.number // empty' 2> /dev/null || true
}

# ── CI variables (repo variables) ────────────────────────────────────────

forge_ci_var_set() {
  local key="$1" value="$2" masked="${3:-true}" protected="${4:-false}"
  # GitHub Actions Variables (plaintext, readable) — NOT Secrets (write-only).
  # `gh variable set` creates or updates the variable. --body takes the value.
  # Unbound-safe under `set -u`: bin/update runs before the CI shim exports
  # the context (see bin/forge/gitlab.sh for the incident, issue #120).
  local repo="${BOUCLE_PROJECT_ID:-}"
  if [ -z "$repo" ]; then
    echo "forge_ci_var_set: BOUCLE_PROJECT_ID unset — skipping $key write (no forge context yet)" >&2
    return 0
  fi
  echo "$value" | GH_TOKEN="${BOUCLE_TOKEN:-}" gh variable set "$key" --repo "$repo" --body - 2> /dev/null || true
}

forge_ci_var_get() {
  local key="$1"
  local repo="${BOUCLE_PROJECT_ID:-}"
  [ -n "$repo" ] || return 0
  GH_TOKEN="${BOUCLE_TOKEN:-}" gh variable get "$key" --repo "$repo" 2> /dev/null || true
}

forge_ci_var_list() {
  local repo="${BOUCLE_PROJECT_ID:-}"
  [ -n "$repo" ] || return 0
  GH_TOKEN="${BOUCLE_TOKEN:-}" gh variable list --repo "$repo" 2> /dev/null | awk '{print $1}' || true
}

# ── Branch protection ────────────────────────────────────────────────────

forge_branch_protect() {
  local branch="$1" push_level="$2" merge_level="$3"
  # The body is JSON on standard input. gh's -f flags send strings: the API
  # answered 422 to the string "null" on two optional fields and applied
  # nothing. The call's status is this function's status; the caller reports it.
  GH_TOKEN="${BOUCLE_TOKEN:-}" gh api -X PUT "/repos/$BOUCLE_PROJECT_ID/branches/$branch/protection" \
    --input - > /dev/null << 'JSON'
  {
    "required_pull_request_reviews": {"required_approving_review_count": 1, "dismiss_stale_reviews": true},
    "allow_force_pushes": false,
    "required_status_checks": null,
    "enforce_admins": false,
    "restrictions": null
  }
JSON
}

# ── Runner check ─────────────────────────────────────────────────────────

forge_runner_check() {
  local tag="$1"
  local runners
  runners=$(_gh_api "/repos/$BOUCLE_PROJECT_ID/actions/runners") || return 1
  # Check if any runner has the given tag in its labels
  echo "$runners" | jq -r '.runners[] | select(.status == "online") | .labels[].name' 2> /dev/null | grep -qx "$tag"
}

# ── Labels ───────────────────────────────────────────────────────────────

forge_label_create() {
  local name="$1" color="$2"
  # Strip # from color if present (GitHub wants "ffffff" not "#ffffff")
  color="${color#\#}"
  # Check if label exists (idempotent)
  _gh_api "/repos/$BOUCLE_PROJECT_ID/labels/$name" > /dev/null 2>&1 && return 0
  _gh_api_silent -X POST "/repos/$BOUCLE_PROJECT_ID/labels" \
    -f name="$name" -f color="$color" || true
}

forge_label_list() {
  _gh_api "/repos/$BOUCLE_PROJECT_ID/labels?per_page=100" || echo "[]"
}

# ── Project ─────────────────────────────────────────────────────────────

forge_project_get() {
  _gh_api "/repos/$BOUCLE_PROJECT_ID" || true
}

forge_webhook_create() {
  # On GitHub, the workflow IS the webhook receiver (on: issues, on: pull_request, etc.).
  # No need to create a webhook via API — this is a no-op.
  # Only used if a consumer needs a custom webhook for non-workflow events.
  return 0
}

# ── Artifacts (#61) ─────────────────────────────────────────────────────

# forge_job_artifact <iid> [role]
#
# Fetch the agent-output.log artifact of the most recent completed run of
# <role> (or any boucle role if role omitted) on this issue. Streams the file
# to stdout. On any error (no run, no artifact) echoes empty and returns 1 —
# the cmd-log job posts a "no log found" reply, not a failure (fail-open:
# the data is observable in the CI UI anyway).
#
# GitHub: list workflow runs matched to this issue (match BOUCLE_ISSUE from
# the run's .inputs — workflow_dispatch only). Find the run whose
# inputs.BOUCLE_ISSUE == <iid>, most recent first. List artifacts for that
# run, download the zip, extract agent-output.log (the artifact name pattern
# is boucle-agent-log-<role>-<run_id>-<attempt> — match by role or take the
# most recent).
#
# NOTE: GitHub Actions has NO streaming log API — this is POST-COMPLETION
# only. A running job's log is not available as an artifact until the job
# finishes and uploads it. The cmd-log reply documents this asymmetry.
forge_job_artifact() {
  local iid="$1" role="${2:-}"
  local runs run_id run_detail match
  # List workflow runs, most recent first (per_page=100 default).
  runs=$(_gh_api "/repos/$BOUCLE_PROJECT_ID/actions/runs?per_page=100") || return 1
  # GitHub doesn't expose inputs in the list endpoint — fetch each run's detail.
  for run_id in $(printf '%s' "$runs" | jq -r '.workflow_runs[].id' 2> /dev/null); do
    run_detail=$(_gh_api "/repos/$BOUCLE_PROJECT_ID/actions/runs/$run_id") || continue
    match=$(printf '%s' "$run_detail" | jq -r --arg iid "$iid" '.inputs.BOUCLE_ISSUE // empty | select(. == $iid)' 2> /dev/null)
    [ -n "$match" ] && break
    run_detail=""
  done
  [ -n "$run_detail" ] || return 1
  run_id=$(printf '%s' "$run_detail" | jq -r '.id // empty' 2> /dev/null) || return 1
  [ -n "$run_id" ] || return 1

  # List artifacts for this run.
  local artifacts artifact_id
  artifacts=$(_gh_api "/repos/$BOUCLE_PROJECT_ID/actions/runs/$run_id/artifacts") || return 1
  # Match by role (boucle-agent-log-<role>-...) or take the most recent.
  if [ -n "$role" ]; then
    artifact_id=$(printf '%s' "$artifacts" | jq -r --arg r "$role" '[.artifacts[] | select(.name | startswith("boucle-agent-log-\($r)-"))] | sort_by(.id) | reverse | .[0].id // empty' 2> /dev/null) || return 1
  else
    artifact_id=$(printf '%s' "$artifacts" | jq -r '[.artifacts[] | select(.name | startswith("boucle-agent-log-"))] | sort_by(.id) | reverse | .[0].id // empty' 2> /dev/null) || return 1
  fi
  [ -n "$artifact_id" ] || return 1

  # Download the zip and extract agent-output.log.
  local tmpdir
  tmpdir=$(mktemp -d) || return 1
  if ! gh api "/repos/$BOUCLE_PROJECT_ID/actions/artifacts/$artifact_id/zip" > "$tmpdir/artifact.zip" 2> /dev/null; then
    rm -rf "$tmpdir"
    return 1
  fi
  if ! (cd "$tmpdir" && unzip -o -q artifact.zip 2> /dev/null); then
    rm -rf "$tmpdir"
    return 1
  fi
  # The artifact contains .boucle-state/<iid>/agent-output.log (or .boucle/...).
  local logfile
  logfile=$(find "$tmpdir" -name agent-output.log -type f 2> /dev/null | head -n 1)
  if [ -z "$logfile" ]; then
    rm -rf "$tmpdir"
    return 1
  fi
  cat "$logfile"
  rm -rf "$tmpdir"
}

# ── Retro: upstream variants + merged-PR count (#139) ────────────────────

# The retro posts upstream with BOUCLE_UPSTREAM_REPO + BOUCLE_UPSTREAM_TOKEN,
# which is a DIFFERENT repository and a DIFFERENT token from the consumer's
# own (BOUCLE_PROJECT_ID / BOUCLE_TOKEN). Every generic forge_* function
# reads the consumer globals, so these four take the target repo and token as
# explicit arguments and never read BOUCLE_PROJECT_ID / BOUCLE_TOKEN.
#
# Each returns non-zero on API error. That is the contract the retro needs:
# the caller degrades fail-open (issue + plan stays, no upstream post) and
# must be able to tell "the API refused" from "posted, empty output".

# forge_issue_create_in <repo> <token> <title> <body> [labels_csv]
# Print the created issue number. Reuses forge_issue_create's body building
# (labels as a real JSON array — a CSV sent as one string 422s).
forge_issue_create_in() {
  local repo="$1" token="$2" title="$3" description="$4" labels="${5:-}"
  [ -n "$repo" ] && [ -n "$token" ] || return 1
  local json_labels body out number
  json_labels=$(printf '%s' "$labels" | tr -d '\n' | jq -R 'split(",") | map(select(length > 0))' 2> /dev/null || echo "[]")
  body=$(jq -nc --arg t "$title" --arg d "$description" --argjson l "$json_labels" \
    '{title: $t, body: $d, labels: $l}')
  out=$(GH_TOKEN="$token" gh api -X POST "/repos/$repo/issues" \
    --input - <<< "$body" 2>&1) || {
    echo "ERROR: forge_issue_create_in failed: $(printf '%s' "$out" | jq -r '.message // empty' 2> /dev/null || printf '%s' "$out")" >&2
    return 1
  }
  number=$(printf '%s' "$out" | jq -r '.number // empty' 2> /dev/null)
  [ -n "$number" ] || return 1
  printf '%s\n' "$number"
}

# forge_label_create_in <repo> <token> <name> <color>
#
# Idempotent label creation on the upstream (the upstream is always GitHub).
# The retro's anti-loop guard depends on boucle:report EXISTING on the
# upstream — an issue created without it could be triaged there. Best-effort:
# callers fail-open. Same create-if-absent flow as forge_label_create.
forge_label_create_in() {
  local repo="$1" token="$2" name="$3" color="$4"
  [ -n "$repo" ] && [ -n "$token" ] && [ -n "$name" ] || return 1
  color="${color#\#}"
  GH_TOKEN="$token" gh api "/repos/$repo/labels/$name" > /dev/null 2>&1 && return 0
  GH_TOKEN="$token" gh api -X POST "/repos/$repo/labels" \
    -f name="$name" -f color="$color" > /dev/null 2>&1
}

# forge_issue_get_in <repo> <token> <iid>
# Read one upstream issue, normalizing .body → .description like the generic
# forge_issue_get (the T2 chain reads .title and .description from it).
# Returns non-zero on API error.
forge_issue_get_in() {
  local repo="$1" token="$2" iid="$3"
  [ -n "$repo" ] && [ -n "$token" ] && [ -n "$iid" ] || return 1
  local out
  out=$(GH_TOKEN="$token" gh api "/repos/$repo/issues/$iid" 2> /dev/null) || return 1
  printf '%s\n' "$out" | jq -c '. + {description: (.description // .body // "")}' 2> /dev/null || return 1
}

# forge_issue_note_in <repo> <token> <iid> <body>
# No stamp_agent_marker: the retro posts upstream as a CONTRIBUTOR, and the
# agent marker would identify the comment as boucle-authored. Callers scrub
# the body with retro_scrub BEFORE calling this.
forge_issue_note_in() {
  local repo="$1" token="$2" iid="$3" message="$4"
  [ -n "$repo" ] && [ -n "$token" ] && [ -n "$iid" ] || return 1
  GH_TOKEN="$token" gh api -X POST "/repos/$repo/issues/$iid/comments" \
    -f body="$message" > /dev/null 2>&1
}

# forge_issue_list_in <repo> <token> [labels_csv]
# Print one "<number>\t<title>" line per open issue, PRs excluded (the issues
# endpoint returns both). Used to find a similar upstream proposal to enrich
# instead of duplicating.
forge_issue_list_in() {
  local repo="$1" token="$2" labels="${3:-}"
  [ -n "$repo" ] && [ -n "$token" ] || return 1
  local path="/repos/$repo/issues?state=open&per_page=100"
  [ -n "$labels" ] && path="$path&labels=$labels"
  local resp
  resp=$(GH_TOKEN="$token" gh api --paginate "$path" 2> /dev/null) || return 1
  printf '%s\n' "$resp" | forge_merge_pages \
    | jq -r '.[] | select(.pull_request == null) | [.number, .title] | @tsv' 2> /dev/null || return 1
}

# forge_pr_create_in <repo> <token> <title> <head> <base> <body>
# Print the created PR number. Same call pattern as forge_mr_create: gh api
# DIRECTLY (no _gh_api — --paginate is rejected on non-GET requests).
forge_pr_create_in() {
  local repo="$1" token="$2" title="$3" head="$4" base="$5" body="$6"
  [ -n "$repo" ] && [ -n "$token" ] || return 1
  local out number
  out=$(GH_TOKEN="$token" gh api -X POST "/repos/$repo/pulls" \
    -f head="$head" -f base="$base" \
    -f title="$title" -f body="$body" 2>&1) || {
    echo "ERROR: forge_pr_create_in failed: $(printf '%s' "$out" | jq -r '.message // empty' 2> /dev/null || printf '%s' "$out")" >&2
    return 1
  }
  number=$(printf '%s' "$out" | jq -r '.number // empty' 2> /dev/null)
  [ -n "$number" ] || return 1
  printf '%s\n' "$number"
}

# forge_mr_count_merged_since <since_iso>
#
# Print how many pull requests were merged on or after <since_iso>, for the
# retro trigger. Day granularity on purpose: the GitHub search API only
# filters merged PRs by date (`merged:>=YYYY-MM-DD`), so a PR merged later the
# same day can be counted in two windows — a rate-limited retro cannot spam,
# and the extra window is the safe direction.
#
# Returns non-zero on API failure. Callers MUST treat that as "cannot answer",
# never as zero (fail-closed on the trigger).
forge_mr_count_merged_since() {
  local since="${1:-}"
  [ -n "$since" ] || return 1
  local day="${since%%T*}"
  case "$day" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;;
    *) return 1 ;;
  esac
  local q resp count
  q=$(printf 'repo:%s is:pr is:merged merged:>=%s' "$BOUCLE_PROJECT_ID" "$day" | jq -sRr @uri)
  resp=$(_gh_api "/search/issues?q=$q&per_page=1" 2> /dev/null) || return 1
  count=$(printf '%s' "$resp" | jq -r '.total_count // empty' 2> /dev/null) || return 1
  case "$count" in '' | *[!0-9]*) return 1 ;; esac
  printf '%s\n' "$count"
}
