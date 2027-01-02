#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2154
# bin/forge/gitlab.sh — GitLab forge backend for boucle.
#
# Implements the contract defined in bin/forge/common.sh using the GitLab
# REST API via glab and curl.
#
# All functions are best-effort (set +e, 2>/dev/null, || true) so transient
# API errors never kill the loop.
#
# Environment:
#   BOUCLE_PROJECT_ID     — GitLab project ID (numeric)
#   BOUCLE_PROJECT_PATH   — e.g. "group/project"
#   BOUCLE_FORGE_HOST     — e.g. "gitlab.example.com"
#   BOUCLE_DEFAULT_BRANCH — e.g. "main"
#   BOUCLE_TOKEN          — GitLab PAT (PRIVATE-TOKEN header)
#   BOUCLE_BOT_ID         — bot user ID (numeric)
#   BOUCLE_BOT_USERNAME   — bot username (default "up-bot")
#   BOUCLE_TRIGGER_TOKEN  — pipeline trigger token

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

# ── Issue operations ─────────────────────────────────────────────────────

forge_issue_get() {
  local iid="$1"
  glab api --hostname "$BOUCLE_FORGE_HOST" "/projects/$BOUCLE_PROJECT_ID/issues/$iid" 2> /dev/null || true
}

forge_issue_note() {
  local iid="$1" message="$2" rc=0
  message=$(stamp_agent_marker "$message")
  glab api --hostname "$BOUCLE_FORGE_HOST" -X POST "/projects/$BOUCLE_PROJECT_ID/issues/$iid/notes" \
    -f body="$message" > /dev/null 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "WARN: forge_issue_note failed (rc=$rc) for issue #$iid — the human was NOT notified of this message" >&2
  fi
  return "$rc"
}

forge_issue_notes() {
  local iid="$1"
  # --paginate: notes lists default to 20/page; boucle issues accumulate
  # many bot comments (triage + validation + status), so pagination is
  # mandatory to return ALL notes (the original inline calls used
  # per_page=100 + --paginate).
  # forge_merge_pages: --paginate emits one array PER PAGE. Without the
  # merge every jq filter over this output runs once per page — see the
  # contract note in common.sh.
  local out
  out=$(glab api --hostname "$BOUCLE_FORGE_HOST" --paginate \
    "/projects/$BOUCLE_PROJECT_ID/issues/$iid/notes?per_page=100" 2> /dev/null \
    | forge_merge_pages)
  if [ -n "$out" ]; then printf '%s\n' "$out"; else echo "[]"; fi
}

forge_issue_labels_get() {
  local iid="$1" resp
  resp=$(glab api --hostname "$BOUCLE_FORGE_HOST" "/projects/$BOUCLE_PROJECT_ID/issues/$iid" 2> /dev/null) || true
  echo "$resp" | jq -r '.labels | join(",")' 2> /dev/null || true
}

forge_issue_labels_set() {
  local iid="$1" labels="$2" assignee="${3:-}"
  # Idempotence: skip if all labels already present
  local current_all
  current_all=$(forge_issue_labels_get "$iid")
  local all_present=true lbl
  for lbl in $(echo "$labels" | tr ',' ' '); do
    [ -z "$lbl" ] && continue
    echo "$current_all" | tr ',' '\n' | grep -qx "$lbl" || {
      all_present=false
      break
    }
  done
  if [ "$all_present" = true ]; then
    # The short-circuit is about the labels only: a requested assignee still
    # lands (#375).
    [ -n "$assignee" ] && forge_issue_assign "$iid" "$assignee"
    return 0
  fi
  if [ -n "$assignee" ]; then
    # Labels and assignee ride ONE request (#375). Each issue update is a
    # webhook the router then has to process, and almost every one of them
    # is a no-op: two requests here were two pipelines for nothing.
    #
    # Sent with curl, like forge_issue_assign. `glab api` has no
    # --data-urlencode and rejects the flag before sending anything; the
    # fail-open `|| true` would swallow that rejection, and every transition
    # would silently write nothing.
    curl -s -o /dev/null -X PUT "https://$BOUCLE_FORGE_HOST/api/v4/projects/$BOUCLE_PROJECT_ID/issues/$iid" \
      --header "PRIVATE-TOKEN: $BOUCLE_TOKEN" \
      --data-urlencode "labels=$labels" \
      --data-urlencode "assignee_ids[]=$assignee" 2> /dev/null || true
    return 0
  fi
  glab api --hostname "$BOUCLE_FORGE_HOST" -X PUT "/projects/$BOUCLE_PROJECT_ID/issues/$iid" \
    -f labels="$labels" > /dev/null 2>&1 || true
}

forge_issue_assign() {
  local iid="$1" user_id="$2"
  [ -z "$user_id" ] && return 0
  curl -s -o /dev/null -X PUT "https://$BOUCLE_FORGE_HOST/api/v4/projects/$BOUCLE_PROJECT_ID/issues/$iid" \
    --header "PRIVATE-TOKEN: $BOUCLE_TOKEN" \
    --data-urlencode "assignee_ids[]=$user_id" 2> /dev/null || true
}

forge_issue_close() {
  local iid="$1"
  glab api --hostname "$BOUCLE_FORGE_HOST" -X PUT "/projects/$BOUCLE_PROJECT_ID/issues/$iid" \
    -f state_event=close > /dev/null 2>&1 || true
}

forge_issue_create() {
  local title="$1" description="$2" labels="${3:-}"
  local -a args=(--hostname "$BOUCLE_FORGE_HOST" -X POST "/projects/$BOUCLE_PROJECT_ID/issues" -f title="$title" -f description="$description")
  [ -n "$labels" ] && args+=(-f labels="$labels")
  glab api "${args[@]}" 2> /dev/null | jq -r '.iid // empty' || true
}

forge_issue_reactions() {
  local iid="$1"
  local resp
  resp=$(glab api --hostname "$BOUCLE_FORGE_HOST" "/projects/$BOUCLE_PROJECT_ID/issues/$iid/award_emoji" 2> /dev/null) || {
    echo "[]"
    return
  }
  # Keep only the canonical reaction set (same on every forge, see
  # forge_reaction_canonical) — GitLab also stores non-approval emoji
  # that MUST NOT be reported.
  echo "$resp" | jq -r '.[] | [.name, (.user.id // 0), (.user.username // "")] | @tsv' 2> /dev/null \
    | while IFS=$'\t' read -r name uid uname; do
      canon=$(forge_reaction_canonical "$name")
      [ -n "$canon" ] || continue
      jq -nc --arg name "$canon" --arg id "$uid" --arg uname "$uname" \
        '{name: $name, user: {id: ($id | tonumber), username: $uname}}' 2> /dev/null
    done | jq -s '.' 2> /dev/null || echo "[]"
}

forge_issue_add_reaction() {
  local iid="$1" emoji="$2"
  glab api --hostname "$BOUCLE_FORGE_HOST" -X POST "/projects/$BOUCLE_PROJECT_ID/issues/$iid/award_emoji" \
    -f name="$emoji" > /dev/null 2>&1 || true
}

# ── Issue listing ─────────────────────────────────────────────────────────

# _gl_json_list <api-path>
#
# A JSON array on every exit path, or the reason there is none. glab api
# prints the response body on stdout even when it exits non-zero, so the
# former `glab api … || echo "[]"` appended "[]" AFTER an error body.
# GitLab's throttle page is plain text ("Retry later"): the stream reached
# the caller as `Retry later[]`, jq failed on it, and under `set -euo
# pipefail` the doctor died with jq's exit status on every full sweep (#434).
# Capture, then decide: the body when it is an array, "[]" otherwise, with
# the forge's reason on stderr. The function itself succeeds — an empty list
# is an answer, the skip line is the warning — so a caller piping it into jq
# keeps running.
_gl_json_list() {
  local path="${1:-}" body="" err="" rc=0 reason tmp
  tmp=$(mktemp 2> /dev/null) || tmp=""
  body=$(glab api --hostname "${BOUCLE_FORGE_HOST:-}" "$path" 2> "${tmp:-/dev/null}") || rc=$?
  if [ "$rc" -eq 0 ] && [ -n "$body" ] \
    && printf '%s' "$body" | jq -e 'type == "array"' > /dev/null 2>&1; then
    [ -n "$tmp" ] && rm -f "$tmp"
    printf '%s\n' "$body"
    return 0
  fi
  err=$(head -n 1 "${tmp:-/dev/null}" 2> /dev/null || true)
  [ -n "$tmp" ] && rm -f "$tmp"
  if [ "$rc" -ne 0 ]; then
    reason="glab exited $rc${err:+ — $err}"
  elif [ -z "$body" ]; then
    reason="the forge answered an empty body"
  else
    reason="the body is not a JSON array"
  fi
  echo "[boucle] skip: issue list ($path) — $reason; this list is empty this pass" >&2
  echo "[]"
}

forge_issue_list_by_label() {
  local label_csv="$1" state="${2:-opened}"
  # URL-encode ':' → %3A: boucle:* labels contain a colon, and a raw ':' in the
  # labels= query param makes GitLab return [] (doctor never found spec-review
  # / todo issues — approvals stranded at boucle:spec-review, 2026-08).
  label_csv=$(printf '%s' "$label_csv" | sed 's/:/%3A/g')
  _gl_json_list "/projects/${BOUCLE_PROJECT_ID:-}/issues?state=$state&labels=$label_csv&per_page=100"
}

forge_issue_list_all() {
  local state="${1:-opened}"
  _gl_json_list "/projects/${BOUCLE_PROJECT_ID:-}/issues?state=$state&per_page=100"
}

# forge_issue_list_closed_recent: one page of closed issues, newest-created
# first (contract: bin/forge/common.sh). GitLab's /issues endpoint excludes
# merge requests by nature. One request; on any failure (non-zero exit,
# empty output, non-array JSON) print [] and return non-zero so callers can
# tell an outage from a project without closed issues.
forge_issue_list_closed_recent() {
  local raw rc=0 out
  raw=$(glab api --hostname "${BOUCLE_FORGE_HOST:-}" \
    "/projects/${BOUCLE_PROJECT_ID:-}/issues?state=closed&per_page=100&order_by=created_at&sort=desc" 2> /dev/null) || rc=$?
  if [ "$rc" -ne 0 ] || [ -z "$raw" ]; then
    echo "[]"
    return 1
  fi
  out=$(printf '%s' "$raw" | jq -c '
    if type == "array" then
      .[0:100] | map(select(type == "object") | {
        iid: .iid,
        title: (.title // ""),
        description: (.description // ""),
        state: (.state // ""),
        labels: (.labels // []),
        closed_at: (.closed_at // null)
      })
    else empty end
  ' 2> /dev/null) || out=""
  if [ -z "$out" ]; then
    echo "[]"
    return 1
  fi
  printf '%s\n' "$out"
}

forge_issue_count_by_label() {
  local label_csv="$1" state="$2"
  local data
  data=$(forge_issue_list_by_label "$label_csv" "$state")
  echo "$data" | jq 'length' 2> /dev/null || echo 0
}

# ── Member listing (onboarding, #339) ─────────────────────────────────────

# forge_member_list — project members, including inherited group members.
# Prints one TSV line per member: numeric id, login, display name, access
# level (integer). Skips members that are not active and members with an
# empty username. Best-effort like every other list helper: an API failure
# prints nothing (the caller treats empty as "cannot list").
forge_member_list() {
  local out
  out=$(glab api --hostname "$BOUCLE_FORGE_HOST" --paginate \
    "/projects/$BOUCLE_PROJECT_ID/members/all?per_page=100" 2> /dev/null \
    | forge_merge_pages) || true
  [ -n "$out" ] || return 0
  printf '%s\n' "$out" | jq -r '
    .[] | select((.state // "active") == "active")
    | select((.username // "") != "")
    | [(.id // 0), .username, (.name // ""), (.access_level // 0)] | @tsv
  ' 2> /dev/null || true
}

# ── Welcome-issue lookup (onboarding dedup, #410) ─────────────────────────

# forge_onboard_issue_lookup [login] — the IID of the welcome issue already
# created for <login> (ANY state), or of any welcome issue when no login is
# given; prints nothing when there is none. Exits non-zero when the search
# itself failed, so the sweep can fail CLOSED instead of mailing a duplicate.
# Contract in bin/forge/common.sh.
#
# `search` tokenizes the description, so it only PREFILTERS: the exact
# marker match is decided here, on the returned bodies.
forge_onboard_issue_lookup() {
  local login="${1:-}" resp rc=0 iid b64 desc
  [ -n "${BOUCLE_PROJECT_ID:-}" ] || return 1
  resp=$(glab api --hostname "${BOUCLE_FORGE_HOST:-gitlab}" \
    "/projects/$BOUCLE_PROJECT_ID/issues?search=$(forge_onboard_search_term "$login")&in=description&state=all&per_page=100" 2> /dev/null) || rc=$?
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
    '.[] | [(.iid // "" | tostring), ((.description // "") | @base64)] | @tsv' 2> /dev/null)
  return 0
}

# forge_marker_issue_lookup <marker> — see the contract in bin/forge/common.sh.
# Any state, exact whole-line match on the returned description, fail closed on
# a failed search: a non-zero exit, an empty response and a non-array response
# all mean "could not answer", never "the marker is absent".
forge_marker_issue_lookup() {
  local marker="${1:-}" term resp rc=0 iid b64 desc
  [ -n "$marker" ] || return 1
  [ -n "${BOUCLE_PROJECT_ID:-}" ] || return 1
  term=$(printf '%s' "$marker" | jq -sRr @uri 2> /dev/null || printf '%s' "$marker")
  resp=$(glab api --hostname "${BOUCLE_FORGE_HOST:-gitlab}" \
    "/projects/$BOUCLE_PROJECT_ID/issues?search=$term&in=description&state=all&per_page=100" 2> /dev/null) || rc=$?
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
    '.[] | [(.iid // "" | tostring), ((.description // "") | @base64)] | @tsv' 2> /dev/null)
  return 0
}

# ── Issue update ──────────────────────────────────────────────────────────

forge_issue_update() {
  local iid="$1" key="$2" value="$3"
  glab api --hostname "$BOUCLE_FORGE_HOST" -X PUT "/projects/$BOUCLE_PROJECT_ID/issues/$iid" \
    -f "$key=$value" > /dev/null 2>&1 || true
}

# ── Issue links ───────────────────────────────────────────────────────────

forge_issue_links() {
  local iid="$1"
  local resp
  resp=$(glab api --hostname "$BOUCLE_FORGE_HOST" "/projects/$BOUCLE_PROJECT_ID/issues/$iid/links" 2> /dev/null) || {
    echo "[]"
    return
  }
  # GitLab returns an object with .issue_link or an array; coerce to array
  echo "$resp" | jq -c 'if type == "array" then . else [] end' 2> /dev/null || echo "[]"
}

forge_issue_link_relates_to() {
  local child_iid="$1" parent_iid="$2"
  glab api --hostname "$BOUCLE_FORGE_HOST" -X POST "/projects/$BOUCLE_PROJECT_ID/issues/$child_iid/links" \
    -f target_issue_iid="$parent_iid" -f link_type=relates_to > /dev/null 2>&1 || true
}

# ── Note operations ───────────────────────────────────────────────────────

forge_issue_note_get() {
  local iid="$1" note_id="$2"
  glab api --hostname "$BOUCLE_FORGE_HOST" "/projects/$BOUCLE_PROJECT_ID/issues/$iid/notes/$note_id" 2> /dev/null || true
}

forge_mr_note_get() {
  local mr_iid="$1" note_id="$2"
  glab api --hostname "$BOUCLE_FORGE_HOST" "/projects/$BOUCLE_PROJECT_ID/merge_requests/$mr_iid/notes/$note_id" 2> /dev/null || true
}

# forge_note_write_is_noop <current_json> <new_body>
#
# True when the API's current note JSON already carries <new_body> byte for
# byte. A PUT is not free: the forge records a Note *update* event, so on a
# project whose hook forwards note events the write itself fires a webhook
# and spawns another trigger pipeline — a self-sustaining echo when an
# agent re-posts the same body on every run. The GET is best-effort: an
# empty/failed fetch or a malformed payload is NOT a no-op (the update must
# never be silently dropped).
forge_note_write_is_noop() {
  local current_json="$1" new_body="$2"
  [ -n "$current_json" ] \
    && printf '%s' "$current_json" | jq -e --arg body "$new_body" '.body == $body' > /dev/null 2>&1
}

forge_issue_note_update() {
  local iid="$1" note_id="$2" new_body="$3" rc=0
  new_body=$(stamp_agent_marker "$new_body")
  if forge_note_write_is_noop "$(forge_issue_note_get "$iid" "$note_id")" "$new_body"; then
    echo "note unchanged — skipping write (issue #$iid note $note_id)"
    return 0
  fi
  glab api --hostname "$BOUCLE_FORGE_HOST" -X PUT "/projects/$BOUCLE_PROJECT_ID/issues/$iid/notes/$note_id" \
    -f body="$new_body" > /dev/null 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "WARN: forge_issue_note_update failed (rc=$rc) for issue #$iid note $note_id" >&2
  fi
  return "$rc"
}

forge_mr_note_update() {
  local mr_iid="$1" note_id="$2" new_body="$3" rc=0
  new_body=$(stamp_agent_marker "$new_body")
  if forge_note_write_is_noop "$(forge_mr_note_get "$mr_iid" "$note_id")" "$new_body"; then
    echo "note unchanged — skipping write (MR !$mr_iid note $note_id)"
    return 0
  fi
  glab api --hostname "$BOUCLE_FORGE_HOST" -X PUT "/projects/$BOUCLE_PROJECT_ID/merge_requests/$mr_iid/notes/$note_id" \
    -f body="$new_body" > /dev/null 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "WARN: forge_mr_note_update failed (rc=$rc) for MR !$mr_iid note $note_id" >&2
  fi
  return "$rc"
}

forge_note_delete() {
  local kind="$1" object_iid="$2" note_id="$3"
  local endpoint
  case "$kind" in
    issue) endpoint="issues" ;;
    mr | merge_request) endpoint="merge_requests" ;;
    *) return 0 ;;
  esac
  glab api --hostname "$BOUCLE_FORGE_HOST" -X DELETE \
    "/projects/$BOUCLE_PROJECT_ID/$endpoint/$object_iid/notes/$note_id" > /dev/null 2>&1 || true
}

# ── MR lookup + approvals + assign + close ────────────────────────────────

forge_mr_lookup_by_branch() {
  local branch="$1" state="${2:-opened}"
  # The protocol vocabulary is GitHub's: callers pass "open" (merger.sh did).
  # GitLab's API accepts only opened/closed/locked/merged/all and answers
  # HTTP 400 {"error":"state does not have a valid value"} for "open". The
  # 2>/dev/null below swallowed that, the lookup returned nothing, and the
  # merger escalated "could not find an open MR" on EVERY retry while an
  # approved MR sat open for hours (consumer #454). Translate here, the same
  # way the GitHub backend translates "opened" → "open".
  case "$state" in
    open) state="opened" ;;
  esac
  local encoded
  encoded=$(printf '%s' "$branch" | jq -sRr @uri)

  # Prefix matching for the protocol key "boucle/<digits>": the ACTUAL worker
  # branch is "boucle/<iid>-<slug>" (readable, deterministic), so an exact
  # source_branch match on the bare key would miss it. When the arg is a bare
  # boucle/<digits> key, first try the exact match (backward compat with
  # legacy branches), then fall back to listing MRs and filtering by prefix.
  if printf '%s' "$branch" | grep -qE '^boucle/[0-9]+$'; then
    local exact
    exact=$(glab api --hostname "$BOUCLE_FORGE_HOST" \
      "/projects/$BOUCLE_PROJECT_ID/merge_requests?source_branch=$encoded&state=$state&per_page=1" 2> /dev/null \
      | jq -r '.[0].iid // empty' 2> /dev/null || true)
    if [ -n "$exact" ]; then
      echo "$exact"
      return 0
    fi
    # No exact match — list MRs in the requested state and filter by prefix.
    # forge_merge_pages before jq: `first` over a paginated stream returns
    # the first match ON EACH PAGE, so a two-page list printed two iids and
    # the caller captured both as one string.
    local listed
    listed=$(glab api --hostname "$BOUCLE_FORGE_HOST" --paginate \
      "/projects/$BOUCLE_PROJECT_ID/merge_requests?state=$state&per_page=100" 2> /dev/null) || true
    # Never let a failed list masquerade as "no MR": the caller cannot tell an
    # empty result from a rejected request, and silence is how the 400 above
    # stayed invisible. Say it on stderr (stdout stays the IID contract).
    if [ -z "$listed" ]; then
      echo "[boucle] WARN: forge_mr_lookup_by_branch: listing MRs failed (state=$state) for $branch — reporting no match" >&2
      return 0
    fi
    printf '%s\n' "$listed" \
      | forge_merge_pages \
      | jq -r --arg re "^${branch}(-|$)" '[.[] | select((.source_branch // "") | test($re))] | first | .iid // empty' 2> /dev/null || true
    return 0
  fi
  glab api --hostname "$BOUCLE_FORGE_HOST" \
    "/projects/$BOUCLE_PROJECT_ID/merge_requests?source_branch=$encoded&state=$state&per_page=1" 2> /dev/null \
    | jq -r '.[0].iid // empty' 2> /dev/null || true
}

# forge_mr_count_merged_since <since_iso>
#
# Print how many merge requests were MERGED at or after <since_iso>, for the
# retro trigger (#139). `updated_after` is the coarse server-side filter
# (GitLab has no portable merged_after on older instances), then the exact
# `.merged_at` check runs client-side: an MR merged BEFORE <since> can be
# updated after it, and counting it would over-trigger.
#
# Returns non-zero on API failure. Callers MUST treat that as "cannot answer",
# never as zero (fail-closed on the trigger).
forge_mr_count_merged_since() {
  local since="${1:-}"
  [ -n "$since" ] || return 1
  local encoded raw count
  encoded=$(printf '%s' "$since" | jq -sRr @uri)
  raw=$(glab api --hostname "$BOUCLE_FORGE_HOST" --paginate \
    "/projects/$BOUCLE_PROJECT_ID/merge_requests?state=merged&updated_after=$encoded&per_page=100" 2> /dev/null) || return 1
  # Compare EPOCH seconds, not strings: GitLab can return an offset form
  # (+02:00) or a fractional second, and a lexicographic compare misorders
  # both. _epoch drops the fraction and folds the offset into UTC so
  # fromdateiso8601 can parse it (jq has no offset-aware parser).
  count=$(printf '%s\n' "$raw" \
    | forge_merge_pages \
    | jq --arg s "$since" '
      def _epoch:
        capture("^(?<d>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(?:\\.[0-9]+)?(?<tz>Z|[+-][0-9]{2}:[0-9]{2})$")
        | (.tz // "Z") as $tz
        | (.d + "Z" | fromdateiso8601)
          - (if $tz == "Z" then 0
             else (($tz[1:3] | tonumber) * 3600 + ($tz[4:6] | tonumber) * 60)
               * (if $tz[0:1] == "-" then -1 else 1 end)
             end);
      [.[] | select(.merged_at != null)
       | select((.merged_at | _epoch) >= ($s | _epoch))] | length' 2> /dev/null) || return 1
  case "$count" in '' | *[!0-9]*) return 1 ;; esac
  printf '%s\n' "$count"
}

forge_mr_list() {
  # List open MRs, normalized to the shape consumed by the automerge sweep
  # (see bin/forge/github.sh forge_mr_list for the contract).
  # forge_merge_pages: --paginate emits one array PER PAGE — merge before jq.
  local out
  out=$(glab api --hostname "$BOUCLE_FORGE_HOST" --paginate \
    "/projects/$BOUCLE_PROJECT_ID/merge_requests?state=opened&per_page=100" 2> /dev/null \
    | forge_merge_pages \
    | jq -c 'map({
        iid: .iid,
        author: (.author.username // ""),
        title: (.title // ""),
        labels: ((.labels // []) | join(",")),
        draft: (.draft // false),
        source_branch: (.source_branch // ""),
        head_sha: (.sha // ""),
        body: (.description // "")
      })' 2> /dev/null)
  if [ -n "$out" ]; then printf '%s\n' "$out"; else echo "[]"; fi
}

forge_mr_merge_status() {
  local mr_iid="$1"
  glab api --hostname "$BOUCLE_FORGE_HOST" "/projects/$BOUCLE_PROJECT_ID/merge_requests/$mr_iid" 2> /dev/null \
    | jq -r '.["detailed_merge_status"] // .merge_status // "unknown"' 2> /dev/null || echo "unknown"
}

forge_mr_approvals() {
  local mr_iid="$1"
  local resp
  resp=$(glab api --hostname "$BOUCLE_FORGE_HOST" "/projects/$BOUCLE_PROJECT_ID/merge_requests/$mr_iid/approvals" 2> /dev/null) || {
    echo "false"
    return
  }
  echo "$resp" | jq -r '.approved // false' 2> /dev/null || echo "false"
}

forge_mr_assign() {
  local mr_iid="$1" user_login="$2"
  [ -z "$user_login" ] && return 0
  # glab array-param is broken for assignee_ids[] — use curl directly
  curl -s -o /dev/null -X PUT "https://$BOUCLE_FORGE_HOST/api/v4/projects/$BOUCLE_PROJECT_ID/merge_requests/$mr_iid" \
    --header "PRIVATE-TOKEN: $BOUCLE_TOKEN" \
    --data-urlencode "assignee_ids[]=$user_login" 2> /dev/null || true
}

forge_mr_close() {
  local mr_iid="$1"
  glab api --hostname "$BOUCLE_FORGE_HOST" -X PUT "/projects/$BOUCLE_PROJECT_ID/merge_requests/$mr_iid" \
    -f state_event=close > /dev/null 2>&1 || true
}

forge_branch_delete() {
  local branch="$1"
  local encoded
  encoded=$(printf '%s' "$branch" | jq -sRr @uri)
  glab api --hostname "$BOUCLE_FORGE_HOST" -X DELETE \
    "/projects/$BOUCLE_PROJECT_ID/repository/branches/$encoded" > /dev/null 2>&1
}

forge_branch_list() {
  local prefix="${1:-}"
  local encoded=""
  [ -n "$prefix" ] && encoded=$(printf '%s' "$prefix" | jq -sRr @uri)
  local branches
  if [ -n "$encoded" ]; then
    branches=$(glab api --hostname "$BOUCLE_FORGE_HOST" "/projects/$BOUCLE_PROJECT_ID/repository/branches?search=$encoded&per_page=100" 2> /dev/null) || return 1
  else
    branches=$(glab api --hostname "$BOUCLE_FORGE_HOST" "/projects/$BOUCLE_PROJECT_ID/repository/branches?per_page=100" 2> /dev/null) || return 1
  fi
  echo "$branches" | jq -r '.[].name' 2> /dev/null
}

# ── Note reactions ────────────────────────────────────────────────────────

forge_note_reactions() {
  local kind="$1" object_iid="$2" note_id="$3"
  local endpoint resp
  case "$kind" in
    issue) endpoint="issues" ;;
    mr | merge_request) endpoint="merge_requests" ;;
    *)
      echo "[]"
      return
      ;;
  esac
  resp=$(glab api --hostname "$BOUCLE_FORGE_HOST" \
    "/projects/$BOUCLE_PROJECT_ID/$endpoint/$object_iid/notes/$note_id/award_emoji" 2> /dev/null) || {
    echo "[]"
    return
  }
  # Keep only the canonical reaction set (same on every forge, see
  # forge_reaction_canonical).
  echo "$resp" | jq -r '.[] | [.name, (.user.id // 0), (.user.username // "")] | @tsv' 2> /dev/null \
    | while IFS=$'\t' read -r name uid uname; do
      canon=$(forge_reaction_canonical "$name")
      [ -n "$canon" ] || continue
      jq -nc --arg name "$canon" --arg id "$uid" --arg uname "$uname" \
        '{name: $name, user: {id: ($id | tonumber), username: $uname}}' 2> /dev/null
    done | jq -s '.' 2> /dev/null || echo "[]"
}

# ── Attachment upload ─────────────────────────────────────────────────────

forge_attachment_upload() {
  local iid="$1" file_path="$2" filename="$3" url_mode="${4:-embed}"
  [ ! -f "$file_path" ] && return 0
  local resp
  # curl multipart, NOT glab: glab api encodes -F values as JSON (glab
  # 1.121: `${glab} api -X POST .../uploads -F "file=@x"` → HTTP 400),
  # so the previous call failed on every upload and the fail-open contract
  # (empty stdout, no stderr) hid it completely. The bot PAT is already in
  # CI as BOUCLE_TOKEN. On failure: WARN to stderr + empty stdout — the
  # contract's fail-open return is preserved, but the silent part stops.
  if [ -z "${BOUCLE_TOKEN:-}" ]; then
    echo "[boucle] WARN: forge_attachment_upload file=$filename skipped — BOUCLE_TOKEN not set" >&2
    return 0
  fi
  resp=$(curl -sS --max-time 60 \
    -H "PRIVATE-TOKEN: $BOUCLE_TOKEN" \
    -F "file=@$file_path" \
    "https://$BOUCLE_FORGE_HOST/api/v4/projects/$BOUCLE_PROJECT_ID/uploads" 2> /dev/null) || {
    echo "[boucle] WARN: forge_attachment_upload file=$filename failed (HTTP error — upload NOT attached)" >&2
    return 0
  }
  # Two URL shapes, two uses. Since GitLab 19 (ID-based upload paths,
  # Upload#version >= 2) new uploads are served ONLY on the canonical route
  # /-/project/<id>/uploads/<secret>/<file>; the legacy route
  # <project>/uploads/<secret>/<file> answers a deliberate 404
  # (Projects::UploadsController#disallow_new_uploads!).
  #   - embed (default): .url (/uploads/<secret>/<file>) — the ONLY shape to
  #     put inside note/MR markdown (![alt](<url>)): Banzai rewrites this
  #     relative path to the canonical route at render time. Do NOT embed the
  #     full shape in a note: with a project GFM context Banzai resolves
  #     /-/... against the repo root and produces a broken
  #     <project>/-/blob/<branch>/-/project/... link.
  #   - full: .full_path (/-/project/<id>/uploads/<secret>/<file>) — the ONLY
  #     shape that works as an absolute clickable URL (prefix https://<host>).
  #     An absolute URL built from .url is never rewritten by Banzai and 404s
  #     for every user; the 404 is invisible to unauthenticated probes
  #     (302 → sign-in) and to the API download route (200 — different
  #     endpoint, no version check). Falls back to .url when .full_path is
  #     absent (GitLab < 19, where the legacy route still serves everything).
  local out
  if [ "$url_mode" = "full" ]; then
    out=$(echo "$resp" | jq -r '.full_path // .url // empty' 2> /dev/null || true)
  else
    out=$(echo "$resp" | jq -r '.url // .full_path // empty' 2> /dev/null || true)
  fi
  if [ -z "$out" ]; then
    echo "[boucle] WARN: forge_attachment_upload file=$filename — no .url/.full_path in the response (upload NOT attached)" >&2
  fi
  echo "$out"
}

forge_branch_url() {
  local branch="$1"
  [ -z "${BOUCLE_FORGE_HOST:-}" ] && return 0
  [ -z "${BOUCLE_PROJECT_PATH:-}" ] && return 0
  echo "https://$BOUCLE_FORGE_HOST/$BOUCLE_PROJECT_PATH/-/tree/$branch"
}

# ── MR operations ─────────────────────────────────────────────────────────

forge_mr_get() {
  local mr_iid="$1"
  glab api --hostname "$BOUCLE_FORGE_HOST" "/projects/$BOUCLE_PROJECT_ID/merge_requests/$mr_iid" 2> /dev/null || true
}

forge_mr_note() {
  local mr_iid="$1" message="$2" rc=0
  message=$(stamp_agent_marker "$message")
  glab api --hostname "$BOUCLE_FORGE_HOST" -X POST "/projects/$BOUCLE_PROJECT_ID/merge_requests/$mr_iid/notes" \
    -f body="$message" > /dev/null 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "WARN: forge_mr_note failed (rc=$rc) for MR !$mr_iid — the human was NOT notified of this message" >&2
  fi
  return "$rc"
}

forge_mr_notes() {
  local mr_iid="$1"
  # --paginate + forge_merge_pages: see forge_issue_notes.
  local out
  out=$(glab api --hostname "$BOUCLE_FORGE_HOST" --paginate \
    "/projects/$BOUCLE_PROJECT_ID/merge_requests/$mr_iid/notes?per_page=100" 2> /dev/null \
    | forge_merge_pages)
  if [ -n "$out" ]; then printf '%s\n' "$out"; else echo "[]"; fi
}

forge_mr_create() {
  local source_branch="$1" target_branch="$2" title="$3" description="$4"
  glab api --hostname "$BOUCLE_FORGE_HOST" -X POST "/projects/$BOUCLE_PROJECT_ID/merge_requests" \
    -f source_branch="$source_branch" -f target_branch="$target_branch" \
    -f title="$title" -f description="$description" 2> /dev/null | jq -r '.iid // empty' || true
}

forge_mr_update() {
  local mr_iid="$1" title="$2" description="$3"
  local -a args=(--hostname "$BOUCLE_FORGE_HOST" -X PUT "/projects/$BOUCLE_PROJECT_ID/merge_requests/$mr_iid")
  [ -n "$title" ] && args+=(-f title="$title")
  [ -n "$description" ] && args+=(-f description="$description")
  glab api "${args[@]}" > /dev/null 2>&1 || true
}

forge_mr_merge() {
  local mr_iid="$1"
  # Poll detailed_merge_status for up to 10 min (60×10s)
  local i status resp sha
  for i in $(seq 1 60); do
    status=$(glab api --hostname "$BOUCLE_FORGE_HOST" "/projects/$BOUCLE_PROJECT_ID/merge_requests/$mr_iid" 2> /dev/null | jq -r '.detailed_merge_status // "unknown"')
    case "$status" in
      mergeable)
        # Echo the merge commit SHA on stdout so the caller (merger.sh) can
        # record it and chain to post-merge. An empty SHA means the PUT
        # failed. Without echoing the SHA, MERGE_SHA was always empty and
        # EVERY successful merge was reported as "merge API call failed".
        resp=$(glab api --hostname "$BOUCLE_FORGE_HOST" -X PUT "/projects/$BOUCLE_PROJECT_ID/merge_requests/$mr_iid/merge" \
          -f should_remove_source_branch=true 2> /dev/null) || true
        sha=$(printf '%s' "$resp" | jq -r '.merge_commit_sha // .sha // empty' 2> /dev/null)
        if [ -n "$sha" ]; then
          echo "$sha"
          return 0
        fi
        ;;
      checking | pipeline_status_must_pass | pipeline_blocked)
        sleep 10
        ;;
      *)
        # Try immediate merge, fall back to MWPS
        resp=$(glab api --hostname "$BOUCLE_FORGE_HOST" -X PUT "/projects/$BOUCLE_PROJECT_ID/merge_requests/$mr_iid/merge" \
          -f should_remove_source_branch=true 2> /dev/null) || true
        sha=$(printf '%s' "$resp" | jq -r '.merge_commit_sha // .sha // empty' 2> /dev/null)
        if [ -n "$sha" ]; then
          echo "$sha"
          return 0
        fi
        sleep 10
        ;;
    esac
  done
  # Still not mergeable after 10 min — use MWPS
  glab api --hostname "$BOUCLE_FORGE_HOST" -X PUT "/projects/$BOUCLE_PROJECT_ID/merge_requests/$mr_iid/merge" \
    -f merge_when_pipeline_succeeds=true > /dev/null 2>&1 || true
}

forge_mr_approve() {
  local mr_iid="$1"
  glab api --hostname "$BOUCLE_FORGE_HOST" -X POST "/projects/$BOUCLE_PROJECT_ID/merge_requests/$mr_iid/approve" > /dev/null 2>&1 || true
}

forge_mr_rebase() {
  # GitLab doesn't have a direct rebase API; the CI job does git rebase
  # locally and force-pushes. This is a no-op stub — the actual rebase
  # is handled by the worker/merger job's git commands.
  return 0
}

# ── MR diff + check suites (review modes) ──────────────────────────────────

forge_mr_diff() {
  local mr_iid="$1"
  glab api --hostname "$BOUCLE_FORGE_HOST" \
    "/projects/$BOUCLE_PROJECT_ID/merge_requests/$mr_iid/diff" 2> /dev/null \
    | jq -r '.[].diff // empty' 2> /dev/null || true
}

# forge_mr_changed_paths <mr_iid> — the paths an MR touches, one per line.
# Consumed by the ops MR classification (#192). Fail-open to an empty list:
# the classifier then answers `code` (the stricter class).
forge_mr_changed_paths() {
  local mr_iid="$1"
  glab api --hostname "$BOUCLE_FORGE_HOST" --paginate \
    "/projects/$BOUCLE_PROJECT_ID/merge_requests/$mr_iid/diffs?per_page=100" 2> /dev/null \
    | forge_merge_pages \
    | jq -r '.[].new_path // empty' 2> /dev/null || true
}

# forge_release_body <tag> — the description of the release at <tag>, or
# nothing. Consumed by the ops release gate (#193) to read `ops-skip: <host>`
# lines. Fail-open to empty: no release, no skip granted (the stricter answer).
forge_release_body() {
  local tag="${1:-}"
  [ -n "$tag" ] || return 0
  glab api --hostname "$BOUCLE_FORGE_HOST" \
    "/projects/$BOUCLE_PROJECT_ID/releases/$tag" 2> /dev/null \
    | jq -r '.description // empty' 2> /dev/null || true
}

# forge_mr_labels_get <mr_iid> — CSV of the MR's labels.
forge_mr_labels_get() {
  local mr_iid="$1"
  forge_mr_get "$mr_iid" | jq -r '(.labels // []) | join(",")' 2> /dev/null || true
}

# forge_mr_labels_set <mr_iid> <labels-csv> — replace the MR's label set.
# The caller owns idempotence (lesson: GitLab records a Resource Label Event
# on every PUT, even unchanged).
forge_mr_labels_set() {
  local mr_iid="$1" labels="$2"
  glab api --hostname "$BOUCLE_FORGE_HOST" -X PUT \
    "/projects/$BOUCLE_PROJECT_ID/merge_requests/$mr_iid" \
    -f labels="$labels" > /dev/null 2>&1 || true
}

forge_mr_check_suites() {
  local mr_iid="$1" head_sha="$2"
  # GitLab: fetch pipelines for the MR
  local raw_data
  raw_data=$(glab api --hostname "$BOUCLE_FORGE_HOST" \
    "/projects/$BOUCLE_PROJECT_ID/merge_requests/$mr_iid/pipelines" 2> /dev/null) || {
    echo "[boucle] WARN: forge_mr_check_suites API call failed (glab api merge_requests/$mr_iid/pipelines)" >&2
    echo "[]"
    return
  }
  echo "$raw_data" \
    | jq -c '[.[] | {
        name: (.ref // "pipeline"),
        status: (if .status == "pending" then "queued" elif .status == "running" then "in_progress" else .status end),
        conclusion: (if .status == "success" then "success"
                     elif .status == "failed" then "failure"
                     elif .status == "canceled" then "cancelled"
                     elif .status == "running" or .status == "pending" then null
                     else .status end)
      }]' 2> /dev/null || {
    echo "[boucle] WARN: forge_mr_check_suites jq parse failed" >&2
    echo "[]"
  }
}

forge_commit_check_suites() {
  local sha="$1"
  # GitLab: fetch statuses for a commit
  local raw_data
  raw_data=$(glab api --hostname "$BOUCLE_FORGE_HOST" \
    "/projects/$BOUCLE_PROJECT_ID/repository/commits/$sha/statuses" 2> /dev/null) || {
    echo "[boucle] WARN: forge_commit_check_suites API call failed (glab api commits/$sha/statuses)" >&2
    echo "[]"
    return
  }
  echo "$raw_data" \
    | jq -c '[.[] | {
        name: (.name // .ref // "pipeline"),
        status: (if .status == "pending" then "queued" elif .status == "running" then "in_progress" else .status end),
        conclusion: (if .status == "success" then "success"
                     elif .status == "failed" then "failure"
                     elif .status == "canceled" then "cancelled"
                     elif .status == "running" or .status == "pending" then null
                     else .status end)
      }]' 2> /dev/null || {
    echo "[boucle] WARN: forge_commit_check_suites jq parse failed" >&2
    echo "[]"
  }
}

# ── Hierarchy / parent-child ──────────────────────────────────────────────

forge_work_item_global_id() {
  local iid="$1" wi_data
  wi_data=$(glab api --hostname "$BOUCLE_FORGE_HOST" "/projects/$BOUCLE_PROJECT_ID/-/work_items/$iid" 2> /dev/null) || {
    echo ""
    return
  }
  printf '%s' "$wi_data" | jq -r 'if (type == "object" and has("id")) then .id else empty end' 2> /dev/null || true
}

forge_work_item_children() {
  local parent_iid="$1" children
  children=$(glab api --hostname "$BOUCLE_FORGE_HOST" "/projects/$BOUCLE_PROJECT_ID/-/work_items/$parent_iid/children" 2> /dev/null) || {
    echo "[]"
    return
  }
  printf '%s' "$children" | jq -c 'if type == "array" then . else [] end' 2> /dev/null || echo "[]"
}

forge_work_item_link_parent() {
  local child_iid="$1" parent_iid="$2"
  local parent_gid
  parent_gid=$(forge_work_item_global_id "$parent_iid")
  if [ -n "$parent_gid" ] && [ "$parent_gid" != "null" ]; then
    # Hierarchy API first (creates the real "Child items" relationship
    # visible in the UI). Requires the parent's GLOBAL work-item ID (not its
    # project-scoped IID). The PATCH response carries the work item's .id on
    # success — empty means the hierarchy API is unavailable (403, disabled
    # work_item_rest_api flag on self-managed GitLab), so fall back below.
    local patched
    patched=$(glab api --hostname "$BOUCLE_FORGE_HOST" -X PATCH \
      "/projects/$BOUCLE_PROJECT_ID/-/work_items/$child_iid" \
      -H "Content-Type: application/json" \
      -d "{\"features\":{\"hierarchy\":{\"parent_id\":$parent_gid}}}" 2> /dev/null \
      | jq -r '.id // empty' 2> /dev/null || true)
    [ -n "$patched" ] && return 0
  fi
  # Fall back to the REST relates_to issue link (visible under "Linked items"
  # on the parent). Best-effort — the `## Parent issue` body section remains
  # the final navigation fallback.
  echo "forge_work_item_link_parent: hierarchy API unavailable (or no global id for #$parent_iid) — falling back to relates_to issue link" >&2
  glab api --hostname "$BOUCLE_FORGE_HOST" -X POST "/projects/$BOUCLE_PROJECT_ID/issues/$child_iid/links" \
    -f target_issue_iid="$parent_iid" -f link_type=relates_to > /dev/null 2>&1 || true
}

# ── Attachments ───────────────────────────────────────────────────────────

forge_attachments_extract() {
  local text="$1"
  # GitLab uploads: /uploads/<secret>/<filename>
  echo "$text" | grep -oE '/uploads/[a-zA-Z0-9]+/[^" )]+' || true
}

forge_attachment_download() {
  local url="$1" dest="$2"
  # Extract secret + filename from /uploads/<secret>/<filename>
  local secret filename
  secret=$(echo "$url" | sed -n 's|.*/uploads/\([a-zA-Z0-9]*\)/.*|\1|p')
  filename=$(echo "$url" | sed -n 's|.*/uploads/[a-zA-Z0-9]*/\(.*\)|\1|p')
  if [ -n "$secret" ] && [ -n "$filename" ]; then
    glab api --hostname "$BOUCLE_FORGE_HOST" --method GET "/projects/$BOUCLE_PROJECT_ID/uploads/$secret/$filename" \
      -H "Accept: application/octet-stream" > "$dest" 2> /dev/null
  fi
}

# ── Pipeline / workflow triggering ────────────────────────────────────────

# forge_trigger_fingerprint — stdin, first 12 hex of SHA-256 on stdout.
# Used only by redacted trigger-health diagnostics. The token value travels
# through this pipe and NEVER reaches argv or a log line.
forge_trigger_fingerprint() {
  sha256sum 2> /dev/null | cut -c1-12
}

# forge_trigger_probe_diagnostic <listed-json> <reason>
# Emit ONE redacted stderr line explaining a non-match trigger-health verdict.
# It carries the project id, the trigger/full-length counts and 12-hex
# SHA-256 fingerprints only — never a token value or prefix, so it is safe
# in a CI trace. `reason` is a fixed tag supplied by the caller.
forge_trigger_probe_diagnostic() {
  local listed="$1" reason="$2" total full local_fp listed_fp
  total=$(printf '%s' "$listed" \
    | jq -r '(if type == "array" then . else [] end) | length' 2> /dev/null || echo "?")
  full=$(printf '%s' "$listed" \
    | jq -r '[(if type == "array" then . else [] end)[] | .token? | strings | select(length >= 20)] | length' 2> /dev/null || echo "?")
  local_fp=$(printf '%s' "${BOUCLE_TRIGGER_TOKEN:-}" | forge_trigger_fingerprint)
  listed_fp=$(printf '%s' "$listed" \
    | jq -r '(if type == "array" then . else [] end)[]? | .token? | strings' 2> /dev/null \
    | while IFS= read -r _tok; do
      printf '%s' "$_tok" | forge_trigger_fingerprint
    done \
    | paste -sd, -)
  [ -n "$listed_fp" ] || listed_fp="none"
  echo "[boucle] trigger health probe (redacted): project_id=${BOUCLE_PROJECT_ID:-unset} triggers=$total full_length=$full local_token_fp=$local_fp listed_token_fps=$listed_fp reason=$reason" >&2
}

forge_trigger_token_status() {
  # stdout: ok | missing | skipped | unknown (contract: bin/forge/common.sh)
  # GET /projects/:id/triggers lists pipeline trigger tokens. A deleted
  # "boucle-loop" trigger is the exact incident pattern that silently froze a
  # consumer for weeks (webhook → HTTP 404, dispatch never ran, issues stuck
  # in boucle:triage).
  #
  # "missing" is loud and prescribes a DESTRUCTIVE remediation (rotate the
  # trigger), so positive controls must hold first (#254). Without them the
  # check returns the fail-open "unknown":
  #   - the project actually queried is the running project
  #     (BOUCLE_PROJECT_ID == BOUCLE_CI_PROJECT_ID when both are set);
  #   - the listing settles the question. Redaction is PER TOKEN, not per
  #     list: GitLab displays a trigger token in full only for the user who
  #     created it and shortens every other one to four characters. "At
  #     least one full-length token" therefore does NOT prove the list is
  #     unredacted — concluding "missing" on that basis raised a DEAD alarm
  #     on every doctor pass of a healthy consumer. Only a listing with NO
  #     truncated entry can convict. Otherwise exercise the token itself
  #     with a non-destructive probe: a trigger request for a ref that has
  #     no commit is refused with 400 when the token is valid and creates
  #     nothing, and answered 404 when the token is not. Any other outcome
  #     → "unknown" (fail open).
  #
  # When the runner-reported project id is present (BOUCLE_CI_PROJECT_ID,
  # the production CI context), non-match verdicts also emit a redacted
  # stderr diagnostic (counts and fingerprints only) so a human can tell a
  # dead token from a broken probe.
  if [ -z "${BOUCLE_TRIGGER_TOKEN:-}" ]; then
    echo "unknown"
    return 0
  fi
  local listed verdict
  listed=$(glab api --hostname "${BOUCLE_FORGE_HOST}" \
    "/projects/${BOUCLE_PROJECT_ID}/triggers" 2> /dev/null) || {
    echo "unknown"
    return 0
  }
  verdict=$(printf '%s' "$listed" | jq -r --arg t "${BOUCLE_TRIGGER_TOKEN}" '
    (if type == "array" then . else [] end) as $list |
    if ($list | length) == 0 then
      "unknown"
    elif ([$list[].token] | index($t)) != null then
      "ok"
    elif ([$list[].token | select(length < 20)] | length) > 0 then
      "probe"
    else
      "missing"
    end' 2> /dev/null) || verdict="unknown"
  case "$verdict" in
    ok | missing | probe) ;;
    *) verdict="unknown" ;;
  esac
  if [ "$verdict" = "ok" ]; then
    echo "ok"
    return 0
  fi

  # Positive control: the queried project is the running project whenever
  # the runner reported its id. A mismatch can never conclude "missing".
  if [ -n "${BOUCLE_CI_PROJECT_ID:-}" ] && [ "${BOUCLE_PROJECT_ID:-}" != "${BOUCLE_CI_PROJECT_ID}" ]; then
    forge_trigger_probe_diagnostic "$listed" "project-id-mismatch"
    echo "unknown"
    return 0
  fi

  if [ "$verdict" = "missing" ]; then
    # The jq decision above already required every listed token to be
    # full-length; assert a readable listing again as a named control so a
    # future refactor cannot drop it unnoticed.
    local full_count
    full_count=$(printf '%s' "$listed" \
      | jq -r '[(if type == "array" then . else [] end)[] | .token? | strings | select(length >= 20)] | length' 2> /dev/null || echo 0)
    case "$full_count" in
      '' | *[!0-9]*) full_count=0 ;;
    esac
    if [ "$full_count" -lt 1 ]; then
      if [ -n "${BOUCLE_CI_PROJECT_ID:-}" ]; then
        forge_trigger_probe_diagnostic "$listed" "no-readable-token"
      fi
      echo "unknown"
      return 0
    fi
    if [ -n "${BOUCLE_CI_PROJECT_ID:-}" ]; then
      forge_trigger_probe_diagnostic "$listed" "no-match"
    fi
    echo "missing"
    return 0
  fi

  # verdict == "probe" (partly redacted listing): settle the token itself
  # with a non-destructive trigger request for a ref that cannot resolve to a
  # commit. 400 = valid token ("Reference not found"), 404 = dead token; any
  # other outcome is inconclusive.
  local resp http_code
  resp=$(curl -s -o /dev/null -X POST \
    -F "token=${BOUCLE_TRIGGER_TOKEN}" \
    -F "ref=boucle-token-probe-no-such-ref" \
    -w '%{http_code}' \
    "https://${BOUCLE_FORGE_HOST}/api/v4/projects/${BOUCLE_PROJECT_ID}/trigger/pipeline" 2> /dev/null) || true
  http_code="${resp##*$'\n'}"
  case "$http_code" in
    400) echo "ok" ;;
    404)
      if [ -n "${BOUCLE_CI_PROJECT_ID:-}" ]; then
        forge_trigger_probe_diagnostic "$listed" "probe-rejected"
      fi
      echo "missing"
      ;;
    *)
      if [ -n "${BOUCLE_CI_PROJECT_ID:-}" ]; then
        forge_trigger_probe_diagnostic "$listed" "probe-inconclusive"
      fi
      echo "unknown"
      ;;
  esac
}

forge_trigger_role() {
  local issue_iid="$1" role="$2"
  shift 2
  # An empty role is a triage launch: the doctor's recoveries and triage's
  # sub-issue launch call chain_to_role "$IID" "". A role-less trigger
  # request creates an intake-only pipeline whose dispatch aborts — a
  # request sent by a job carries no webhook body, so there is no payload to
  # route (#371). Target the triage role instead, which is what the same
  # call already means on GitHub.
  [ -n "$role" ] || role="triage"
  local -a args=(
    -s -X POST "https://$BOUCLE_FORGE_HOST/api/v4/projects/$BOUCLE_PROJECT_ID/trigger/pipeline"
    -F "token=$BOUCLE_TRIGGER_TOKEN" -F "ref=${BOUCLE_DEFAULT_BRANCH:-${CI_DEFAULT_BRANCH:-master}}"
    -F "variables[BOUCLE_ISSUE]=$issue_iid"
  )
  if [ -n "$role" ]; then
    args+=(-F "variables[BOUCLE_ROLE]=$role")
  fi
  local kv key val
  for kv in "$@"; do
    key="${kv%%=*}"
    val="${kv#*=}"
    args+=(-F "variables[$key]=$val")
  done
  # Fail-open with a LOUD warning. A dead/deleted trigger token returns
  # HTTP 404 here; every chained role transition and every webhook
  # delivery (the webhook URL embeds the same token) then fails silently
  # and the loop appears frozen with zero log evidence. Swallowing the
  # response kept that failure invisible for weeks on a consumer (issues
  # sat in boucle:triage for a month). Log the HTTP status so the job log
  # shows it; the doctor's trigger-health sweep + status board surface it
  # for humans (lib/boucle.sh:boucle_trigger_health).
  local resp http_code
  resp=$(curl "${args[@]}" -w $'\n%{http_code}' 2> /dev/null) || true
  http_code="${resp##*$'\n'}"
  if [ "${http_code:-000}" != "201" ]; then
    echo "[boucle] WARN: forge_trigger_role issue=$issue_iid role=${role:-none} → HTTP ${http_code:-000}" \
      "(trigger pipeline NOT created — dead/revoked trigger token would also kill the webhook; check the doctor trigger-health line on the status board)" >&2
  fi
}

# forge_triage_handoff <issue_iid>
#
# Hand an issue from the webhook router to the triage stage. A webhook
# pipeline on GitLab is intake only: it contains dispatch and nothing else,
# so a no-op costs one job and not two (#371). Triage runs in its own role
# pipeline, like every other role.
forge_triage_handoff() {
  local issue_iid="${1:?forge_triage_handoff <issue_iid>}"
  forge_trigger_role "$issue_iid" "triage"
}

forge_pipeline_list_active() {
  local issue_iid="$1"
  # "Active" is created + pending + running: a pipeline waiting for a
  # runner is just as in-flight as a running one, and re-triggering on
  # top of it duplicates the role run. Querying only `running` made the
  # guard blind to a pipeline still being scheduled.
  local st pipelines result="[]" pid vars
  for st in created pending running; do
    pipelines=$(glab api --hostname "$BOUCLE_FORGE_HOST" "/projects/$BOUCLE_PROJECT_ID/pipelines?status=$st" 2> /dev/null) || continue
    for pid in $(echo "$pipelines" | jq -r '.[].id' 2> /dev/null); do
      vars=$(glab api --hostname "$BOUCLE_FORGE_HOST" "/projects/$BOUCLE_PROJECT_ID/pipelines/$pid/variables" 2> /dev/null) || continue
      # Direct match: pipelines chained through the loop always propagate
      # BOUCLE_ISSUE.
      if echo "$vars" | jq -e --arg iid "$issue_iid" 'any(.[]; .key == "BOUCLE_ISSUE" and .value == $iid)' > /dev/null 2>&1; then
        result=$(echo "$result" | jq --arg id "$pid" --arg s "$st" '. + [{id:($id | tonumber),status:$s}]')
        continue
      fi
      # Webhook pipelines carry no BOUCLE_ISSUE — their only variable is
      # the raw event (TRIGGER_PAYLOAD). Match an ISSUE event about
      # $issue_iid: issue events have .object_attributes.iid, note events
      # on issues have .issue.iid. NEVER match merge_request events (or
      # notes on one): an MR iid is a different sequence and must not
      # masquerade as in-flight issue work.
      if echo "$vars" | jq -r '.[] | select(.key == "TRIGGER_PAYLOAD") | .value // empty' 2> /dev/null \
        | jq -e --arg iid "$issue_iid" '
            (if (.object_kind // "") == "issue" then (.object_attributes.iid // empty)
             elif (.object_kind // "") == "note" and ((.object_attributes.noteable_type // "") == "Issue") then (.issue.iid // empty)
             else empty end) as $ev_iid
            | ($ev_iid | tostring) == $iid
          ' > /dev/null 2>&1; then
        result=$(echo "$result" | jq --arg id "$pid" --arg s "$st" '. + [{id:($id | tonumber),status:$s}]')
      fi
    done
  done
  echo "$result"
}

forge_issue_label_events() {
  local issue_iid="$1"
  # Oldest first BY CONSTRUCTION: never rely on the API's default sort
  # order. Callers read the newest add event (`last`) — e.g. the doctor's
  # label-age guard.
  glab api --hostname "$BOUCLE_FORGE_HOST" \
    "/projects/$BOUCLE_PROJECT_ID/issues/$issue_iid/resource_label_events" 2> /dev/null \
    | jq -c 'sort_by(.created_at)' 2> /dev/null \
    || echo "[]"
}

forge_pipeline_status_for_ref() {
  local ref="$1" event="${2:-push}"
  local pipelines
  pipelines=$(glab api --hostname "$BOUCLE_FORGE_HOST" \
    "/projects/$BOUCLE_PROJECT_ID/pipelines?ref=$(printf '%s' "$ref" | jq -sRr @uri)&order_by=id&sort=desc&per_page=1" 2> /dev/null) || {
    echo "unknown"
    return
  }
  echo "$pipelines" | jq -r '.[0].status // "unknown"' 2> /dev/null || echo "unknown"
}

# forge_intake_counts <since_iso>
#
# Counts, among the project's jobs created since <since_iso> (RFC 3339), the
# `dispatch` jobs — one per webhook event — and the role jobs — one per role
# pipeline. Reads the job list newest first, page by page, and stops on the
# first page whose oldest job predates the window. After
# BOUCLE_INTAKE_MAX_PAGES pages (default 20) it stops anyway and reports
# complete=0: the counts are then lower bounds. An unreadable first listing
# prints nothing — the count is unknown, never zero (#372).
forge_intake_counts() {
  local since="${1:-}" page=1 max_pages="${BOUCLE_INTAKE_MAX_PAGES:-20}"
  local webhook=0 role=0 complete=1 jobs page_counts page_w page_r oldest
  [ -n "$since" ] || return 0
  case "$max_pages" in '' | *[!0-9]*) max_pages=20 ;; esac
  while [ "$page" -le "$max_pages" ]; do
    jobs=$(glab api --hostname "${BOUCLE_FORGE_HOST:-}" \
      "/projects/${BOUCLE_PROJECT_ID:-}/jobs?per_page=100&page=$page" 2> /dev/null) || jobs=""
    if [ -z "$jobs" ]; then
      # Nothing readable at all is "unknown", not "zero jobs".
      [ "$page" -eq 1 ] && return 0
      break
    fi
    page_counts=$(printf '%s' "$jobs" | jq -r --arg since "$since" '
      ([.[] | select((.created_at // "") >= $since and .name == "dispatch")] | length) as $w
      | ([.[] | select((.created_at // "") >= $since
          and (.name as $n | ["triage", "worker", "reviewer", "merger", "automerge", "post-merge",
                             "catchup", "e2e", "retro", "cmd-log", "cmd-status", "cmd-help"] | index($n) != null))]
         | length) as $r
      | (if length > 0 then ([.[].created_at] | min) else "" end) as $oldest
      | "\($w) \($r) \($oldest)"' 2> /dev/null) || page_counts=""
    if [ -z "$page_counts" ]; then
      return 0
    fi
    read -r page_w page_r oldest <<< "$page_counts"
    case "$page_w$page_r" in '' | *[!0-9]*) return 0 ;; esac
    webhook=$((webhook + page_w))
    role=$((role + page_r))
    # An empty page is the end of the list; a page that already reaches
    # before the window has counted everything the window holds.
    if [ -z "$oldest" ] || [[ "$oldest" < "$since" ]]; then
      break
    fi
    page=$((page + 1))
  done
  [ "$page" -le "$max_pages" ] || complete=0
  printf 'webhook=%d role=%d total=%d complete=%d\n' \
    "$webhook" "$role" "$((webhook + role))" "$complete"
}

# ── User / bot resolution ─────────────────────────────────────────────────

forge_resolve_user_id() {
  local username="$1"
  curl -s "https://$BOUCLE_FORGE_HOST/api/v4/users?username=$username" \
    --header "PRIVATE-TOKEN: $BOUCLE_TOKEN" 2> /dev/null | jq -r '.[0].id // empty' || true
}

forge_current_user_login() {
  curl -s "https://$BOUCLE_FORGE_HOST/api/v4/user" \
    --header "PRIVATE-TOKEN: $BOUCLE_TOKEN" 2> /dev/null | jq -r '.username // empty' 2> /dev/null || true
}

# ── Webhook payload parsing ──────────────────────────────────────────────

forge_parse_webhook() {
  local payload="$1"
  # GitLab webhook payload is in $TRIGGER_PAYLOAD (JSON string)
  echo "$payload" | jq -c '{
    event_type: .object_kind,
    action: .object_attributes.action,
    object_iid: (.object_attributes.iid // .issue.iid // .merge_request.iid // empty),
    object_kind: .object_kind,
    is_system: (.object_attributes.system // false),
    actor: (.user.username // empty),
    body: (.object_attributes.description // .object_attributes.note // .object_attributes.content // empty),
    branch: (.object_attributes.source_branch // .object_attributes.ref // empty)
  }' 2> /dev/null || echo '{}'
}

forge_webhook_issue_iid() {
  local payload="$1"
  # Extract issue IID from various GitLab webhook event types
  echo "$payload" | jq -r '
    .object_attributes.iid //
    .issue.iid //
    .merge_request.iid //
    (if .object_kind == "note" then
      (.object_attributes.noteable_id | tostring)
    else empty end) //
    empty
  ' 2> /dev/null || true
}

# ── CI variables ─────────────────────────────────────────────────────────

forge_ci_var_set() {
  local key="$1" value="$2" masked="${3:-false}" protected="${4:-false}"
  # bin/update runs under `set -u` and is invoked by the before_script BEFORE
  # the forge context is exported (observed on a consumer, issue
  # #120: the expansion below died on an unset BOUCLE_PROJECT_ID, so the
  # self-update commit+push never ran and the consumer stayed frozen on an
  # old engine while each job logged only the generic "self-update failed"
  # fallback). The variable write is best-effort bookkeeping — unset context
  # ⇒ skip with a message, never die.
  local project_id="${BOUCLE_PROJECT_ID:-}"
  if [ -z "$project_id" ]; then
    echo "forge_ci_var_set: BOUCLE_PROJECT_ID unset — skipping $key write (no forge context yet)" >&2
    return 0
  fi
  local host="${BOUCLE_FORGE_HOST:-gitlab}"
  local -a args=(-X POST "/projects/$project_id/variables" -f key="$key" -f value="$value")
  [ "$masked" = true ] && args+=(-f masked=true)
  [ "$protected" = true ] && args+=(-f protected=true)
  # Upsert: a POST on an existing key is rejected ("key has already been
  # taken") and the plain `|| true` swallowed it — the version pointer then
  # never advanced past the first write (observed: BOUCLE_VERSION stuck on a
  # tag while the engine tracked a dev SHA, so every run re-extracted the
  # engine tarball). Fall through to PUT (update) when the POST fails.
  if ! glab api --hostname "$host" "${args[@]}" > /dev/null 2>&1; then
    local -a put_args=(-X PUT "/projects/$project_id/variables/$key" -f value="$value")
    [ "$masked" = true ] && put_args+=(-f masked=true)
    [ "$protected" = true ] && put_args+=(-f protected=true)
    glab api --hostname "$host" "${put_args[@]}" > /dev/null 2>&1 || true
  fi
}

forge_ci_var_get() {
  local key="$1"
  local project_id="${BOUCLE_PROJECT_ID:-}"
  [ -n "$project_id" ] || return 0
  glab api --hostname "${BOUCLE_FORGE_HOST:-gitlab}" "/projects/$project_id/variables/$key" 2> /dev/null | jq -r '.value // empty' || true
}

forge_ci_var_list() {
  local project_id="${BOUCLE_PROJECT_ID:-}"
  if [ -z "$project_id" ]; then
    return 0
  fi
  glab api --hostname "${BOUCLE_FORGE_HOST:-gitlab}" "/projects/$project_id/variables" 2> /dev/null | jq -r '.[].key' 2> /dev/null || true
}

# ── Branch protection ────────────────────────────────────────────────────

forge_branch_protect() {
  local branch="$1" push_level="$2" merge_level="$3"
  glab api --hostname "$BOUCLE_FORGE_HOST" -X PUT "/projects/$BOUCLE_PROJECT_ID/protected_branches/$branch" \
    -f push_access_level="$push_level" -f merge_access_level="$merge_level" > /dev/null 2>&1 || true
}

# ── Runner check ─────────────────────────────────────────────────────────

forge_runner_check() {
  local tag="$1"
  local runners
  runners=$(glab api --hostname "$BOUCLE_FORGE_HOST" "/projects/$BOUCLE_PROJECT_ID/runners" 2> /dev/null) || return 1
  echo "$runners" | jq -r '.[].tag_list[]' 2> /dev/null | grep -qx "$tag"
}

# ── Labels ───────────────────────────────────────────────────────────────

forge_label_create() {
  local name="$1" color="$2"
  # Check if label exists first (idempotent)
  glab api --hostname "$BOUCLE_FORGE_HOST" "/projects/$BOUCLE_PROJECT_ID/labels?search=$name" 2> /dev/null | jq -e ".[] | select(.name == \"$name\")" > /dev/null 2>&1 && return 0
  glab api --hostname "$BOUCLE_FORGE_HOST" -X POST "/projects/$BOUCLE_PROJECT_ID/labels" \
    -f name="$name" -f color="$color" > /dev/null 2>&1 || true
}

forge_label_list() {
  _gl_json_list "/projects/${BOUCLE_PROJECT_ID:-}/labels"
}

# ── Project ─────────────────────────────────────────────────────────────

forge_project_get() {
  glab api --hostname "$BOUCLE_FORGE_HOST" "/projects/$BOUCLE_PROJECT_ID" 2> /dev/null || true
}

forge_webhook_create() {
  local url="$1"
  shift
  local -a args=(-X POST "/projects/$BOUCLE_PROJECT_ID/hooks" -f url="$url")
  local ev
  for ev in "$@"; do
    args+=(-f "${ev}=true")
  done
  glab api --hostname "$BOUCLE_FORGE_HOST" "${args[@]}" > /dev/null 2>&1 || true
}

# ── Artifacts (#61) ─────────────────────────────────────────────────────

# forge_job_artifact <iid> [role]
#
# Fetch the agent-output.log artifact of the most recent completed run of
# <role> (or any boucle role if role omitted) on this issue. Streams the file
# to stdout. On any error (no pipeline, no job, no artifact) echoes empty and
# returns 1 — the cmd-log job posts a "no log found" reply, not a failure
# (fail-open: the data is observable in the CI UI anyway).
#
# GitLab: find the most recent pipeline for this issue (matched by the
# BOUCLE_ISSUE variable), list its jobs, find the job whose name matches
# <role> (or any of triage/worker/reviewer/e2e if role omitted) and whose
# status is success/failed (completed) — prefer the most recent. Then fetch
# the artifact at the path segment .boucle-state/<iid>/agent-output.log.
forge_job_artifact() {
  local iid="$1" role="${2:-}"
  local pipelines pid jobs job_id
  # Most recent pipeline for this issue (order_by=id&sort=desc).
  pipelines=$(glab api --hostname "$BOUCLE_FORGE_HOST" \
    "/projects/$BOUCLE_PROJECT_ID/pipelines?variables%5BBOUCLE_ISSUE%5D=$iid&order_by=id&sort=desc&per_page=1" 2> /dev/null) || return 1
  pid=$(printf '%s' "$pipelines" | jq -r '.[0].id // empty' 2> /dev/null) || return 1
  [ -n "$pid" ] || return 1

  jobs=$(glab api --hostname "$BOUCLE_FORGE_HOST" "/projects/$BOUCLE_PROJECT_ID/pipelines/$pid/jobs" 2> /dev/null) || return 1
  # Select the most recent completed job matching the role (or any boucle role).
  local filter
  if [ -n "$role" ]; then
    filter=".name == \"$role\""
  else
    filter='(.name == "triage" or .name == "worker" or .name == "reviewer" or .name == "e2e")'
  fi
  job_id=$(printf '%s' "$jobs" | jq -r "[.[] | select(.status == \"success\" or .status == \"failed\") | select($filter)] | sort_by(.id) | reverse | .[0].id // empty" 2> /dev/null) || return 1
  [ -n "$job_id" ] || return 1

  # Fetch the artifact at the path segment (not query param).
  glab api --hostname "$BOUCLE_FORGE_HOST" \
    "/projects/$BOUCLE_PROJECT_ID/jobs/$job_id/artifacts/.boucle-state/$iid/agent-output.log" 2> /dev/null || return 1
}
