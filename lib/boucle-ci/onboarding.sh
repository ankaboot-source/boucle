#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2154
# lib/boucle-ci/onboarding.sh — new-member onboarding (#339).
#
# A human added to the project at access level >= Developer (30) gets ONE
# welcome issue: a short tutorial (lib/onboarding/tutorial.<lang>.md, or the
# consumer's root ONBOARDING.md) plus a pointer to and an excerpt of the
# project's documentation. The issue is assigned to the newcomer, so the
# forge sends its own "assigned to you" notification.
#
# The welcome issue carries NO boucle label on purpose: BOUCLE_ENTRY_MODE=label
# leaves an unlabelled issue outside the loop, so the newcomer's replies can
# never trigger triage or the worker. The body's trailing
# `<!-- boucle:onboard v=1 user=<login> -->` marker is the forge-side dedup
# SOURCE OF TRUTH: before creating, the sweep asks the forge whether that
# marker already exists, in ANY state. The BOUCLE_ONBOARDED forge CI variable
# is only a CACHE — writing a project CI variable needs the Maintainer role on
# GitLab, so a Developer bot's write fails silently, and a sweep guarded only
# by that variable would mail the same member on every pass. A lookup that
# FAILS creates nothing (fail closed: a duplicate email is worse than a late
# welcome). Neither forge has a member webhook, so the doctor polls the
# member list.
#
# Fail-open throughout: onboarding NEVER fails a doctor pass.
#
# Environment:
#   BOUCLE_ONBOARD_ENABLED       — false (default); true/1/yes/on enables
#   BOUCLE_ONBOARD_LANG          — en (default) | fr
#   BOUCLE_ONBOARD_DOC           — README.md (default), path on the default branch
#   BOUCLE_ONBOARD_EXCERPT_LINES — 40 (default), clamped 1..200
#   BOUCLE_ONBOARD_MAX_PER_RUN   — 5 (default), clamped 1..50: welcome issues
#                                  one sweep creates; the rest wait
#   BOUCLE_ONBOARD_USERS         — comma-separated logins to backfill once
#   BOUCLE_ONBOARDED             — forge CI variable: v1:login,login,... (empty = never run)
#   BOUCLE_HOME, BOUCLE_WORKSPACE, BOUCLE_PROJECT_PATH, BOUCLE_FORGE_HOST,
#   BOUCLE_DEFAULT_BRANCH, BOUCLE_BOT_USERNAME, BOUCLE_BOT_ID, BOUCLE_FORGE

# _onboarding_lc <text> — lowercase (logins are compared case-insensitively).
_onboarding_lc() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

# _onboarding_int <value> <default> <min> <max> — non-numeric input falls back
# to the default, the result is clamped. Always exits 0 (prints last).
_onboarding_int() {
  local v="$1" d="$2" min="$3" max="$4"
  case "$v" in
    '' | *[!0-9]*) v="$d" ;;
  esac
  if [ "$v" -lt "$min" ]; then
    v="$min"
  fi
  if [ "$v" -gt "$max" ]; then
    v="$max"
  fi
  printf '%s' "$v"
}

# _onboarding_contains <comma-csv> <login> — exact, case-insensitive membership.
_onboarding_contains() {
  local csv="$1" login="$2"
  case ",$csv," in
    *",$login,"*) return 0 ;;
  esac
  return 1
}

# _onboarding_list_has <newline-list> <value> — exact line membership.
_onboarding_list_has() {
  local list="$1" value="$2"
  [ -n "$value" ] || return 1
  printf '%s\n' "$list" | grep -qixF -- "$value"
}

# _onboarding_project_base — project web URL (no trailing slash), empty when
# the forge context is incomplete. Mirrors forge_branch_url's URL building so
# the two never disagree about the host/project layout.
_onboarding_project_base() {
  local host="${BOUCLE_FORGE_HOST:-}" path="${BOUCLE_PROJECT_PATH:-}"
  if [ -z "$host" ] || [ -z "$path" ]; then
    return 0
  fi
  printf 'https://%s/%s' "$host" "$path"
}

# _onboarding_issues_url — the project's issue list URL. GitLab nests project
# resources under /-/; GitHub does not.
_onboarding_issues_url() {
  local base
  base=$(_onboarding_project_base)
  [ -n "$base" ] || return 0
  case "${BOUCLE_FORGE:-gitlab}" in
    github) printf '%s/issues' "$base" ;;
    *) printf '%s/-/issues' "$base" ;;
  esac
}

# _onboarding_blob_url <file> <branch> — URL of a file on the default branch.
_onboarding_blob_url() {
  local file="$1" branch="$2" base
  base=$(_onboarding_project_base)
  [ -n "$base" ] || return 0
  case "${BOUCLE_FORGE:-gitlab}" in
    github) printf '%s/blob/%s/%s' "$base" "$branch" "$file" ;;
    *) printf '%s/-/blob/%s/%s' "$base" "$branch" "$file" ;;
  esac
}

# _onboarding_board_url — URL of the open boucle:board issue when one exists,
# else the project's issues URL. Reuses forge_issue_list_by_label exactly the
# way boucle_board_upsert finds the board (sort by IID, take the first); it
# NEVER creates or refreshes the board.
_onboarding_board_url() {
  local base board_iid issue_base
  base=$(_onboarding_project_base)
  if [ -z "$base" ]; then
    printf '%s' "${BOUCLE_PROJECT_PATH:-the project issue tracker}"
    return 0
  fi
  if declare -F forge_issue_list_by_label > /dev/null 2>&1; then
    board_iid=$(forge_issue_list_by_label "boucle:board" opened 2> /dev/null \
      | jq -r 'sort_by(.iid // .number) | .[0] | .iid // .number // empty' 2> /dev/null || echo "")
  fi
  if [ -n "$board_iid" ]; then
    case "${BOUCLE_FORGE:-gitlab}" in
      github) printf '%s/issues/%s' "$base" "$board_iid" ;;
      *) printf '%s/-/issues/%s' "$base" "$board_iid" ;;
    esac
    return 0
  fi
  _onboarding_issues_url
}

# _onboarding_doc_excerpt <path> <max_lines> — first <max_lines> lines of the
# file on the default branch, each prefixed for a blockquote, capped at 4000
# bytes and cut at a line boundary. Returns 1 when the file cannot be read
# (git show on the workspace checkout first, the workspace file as fallback).
_onboarding_doc_excerpt() {
  local path="$1" max_lines="$2"
  local ws="${BOUCLE_WORKSPACE:-}" branch="${BOUCLE_DEFAULT_BRANCH:-main}"
  local content="" found=0
  if [ -n "$ws" ] && [ -d "$ws" ]; then
    if content=$(git -C "$ws" show "$branch:$path" 2> /dev/null); then
      found=1
    elif content=$(git -C "$ws" show "origin/$branch:$path" 2> /dev/null); then
      found=1
    elif [ -f "$ws/$path" ] && content=$(cat "$ws/$path" 2> /dev/null); then
      found=1
    fi
  elif [ -f "$path" ] && content=$(cat "$path" 2> /dev/null); then
    found=1
  fi
  [ "$found" -eq 1 ] || return 1
  printf '%s\n' "$content" | head -n "$max_lines" | awk -v max=4000 '
    {
      line = ($0 == "" ? ">" : "> " $0)
      if (total + length(line) + 1 > max) exit
      total += length(line) + 1
      print line
    }'
}

# _onboarding_doc_section <lang> <path> <branch> — the appended documentation
# section: a link line, then the excerpt (or the not-found sentence naming the
# configured path). Never fails.
_onboarding_doc_section() {
  local lang="$1" path="$2" branch="$3" url excerpt="" rc=0
  url=$(_onboarding_blob_url "$path" "$branch")
  excerpt=$(_onboarding_doc_excerpt "$path" "$(_onboarding_int "${BOUCLE_ONBOARD_EXCERPT_LINES:-40}" 40 1 200)") || rc=$?
  if [ "$lang" = "fr" ]; then
    if [ "$rc" -ne 0 ]; then
      printf '%s\n\n%s' \
        "## La documentation de votre projet" \
        "Le fichier de documentation configuré \`$path\` est introuvable sur la branche \`$branch\`."
      return 0
    fi
    printf '%s\n\n%s\n\n%s\n\n%s' \
      "## La documentation de votre projet" \
      "Lisez $path : $url" \
      "Extrait :" \
      "$excerpt"
    return 0
  fi
  if [ "$rc" -ne 0 ]; then
    printf '%s\n\n%s' \
      "## Your project's documentation" \
      "The configured documentation file \`$path\` was not found on the \`$branch\` branch."
    return 0
  fi
  printf '%s\n\n%s\n\n%s\n\n%s' \
    "## Your project's documentation" \
    "Read $path: $url" \
    "Excerpt:" \
    "$excerpt"
}

# _onboarding_render <login> <project> <board> <loopdoc> <harness> — substitute the
# {{PLACEHOLDER}} tokens line by line. The replacement values are escaped for
# awk's gsub (& = matched text, \ = escape), so a project name or URL can never
# corrupt the body (the template is data, never executed or sed-modified).
_onboarding_render() {
  awk -v login="$1" -v project="$2" -v board="$3" -v loopdoc="$4" -v harness="$5" '
    function esc(s) {
      gsub(/\\/, "\\\\", s)
      gsub(/&/, "\\&", s)
      return s
    }
    BEGIN {
      login = esc(login)
      project = esc(project)
      board = esc(board)
      loopdoc = esc(loopdoc)
      harness = esc(harness)
    }
    {
      out = $0
      gsub(/\{\{LOGIN\}\}/, login, out)
      gsub(/\{\{PROJECT_NAME\}\}/, project, out)
      gsub(/\{\{BOARD_URL\}\}/, board, out)
      gsub(/\{\{LOOP_DOC_URL\}\}/, loopdoc, out)
      gsub(/\{\{HARNESS_GUIDE_URL\}\}/, harness, out)
      print out
    }'
}

# _onboarding_body <login> <project> <lang> — the welcome issue body: the
# tutorial (or ONBOARDING.md override) with placeholders substituted, the
# documentation section, and exactly one `boucle:onboard` marker as the last
# line. A missing template degrades to a one-line welcome — never a failure.
_onboarding_body() {
  local login="$1" project="$2" lang="$3"
  local engine_home="${BOUCLE_HOME:-}" ws="${BOUCLE_WORKSPACE:-}"
  local branch="${BOUCLE_DEFAULT_BRANCH:-main}"
  local doc_path="${BOUCLE_ONBOARD_DOC:-README.md}"
  local source_file="" template="" board="" loopdoc="" harness="" body="" doc_section="" marker=""

  if [ -n "$ws" ] && [ -f "$ws/ONBOARDING.md" ]; then
    source_file="$ws/ONBOARDING.md"
  elif [ -n "$engine_home" ] && [ -f "$engine_home/lib/onboarding/tutorial.$lang.md" ]; then
    source_file="$engine_home/lib/onboarding/tutorial.$lang.md"
  elif [ -n "$engine_home" ] && [ -f "$engine_home/lib/onboarding/tutorial.en.md" ]; then
    echo "onboarding: WARN — lib/onboarding/tutorial.$lang.md is missing — using the English tutorial" >&2
    source_file="$engine_home/lib/onboarding/tutorial.en.md"
  else
    echo "onboarding: WARN — no onboarding tutorial found (BOUCLE_HOME='$engine_home') — sending a minimal welcome" >&2
    template='# Welcome to {{PROJECT_NAME}}, @{{LOGIN}}'
  fi
  if [ -n "$source_file" ]; then
    template=$(cat "$source_file" 2> /dev/null || true)
  fi

  board=$(_onboarding_board_url)
  [ -n "$board" ] || board="${BOUCLE_PROJECT_PATH:-the project issue tracker}"
  loopdoc=$(_onboarding_blob_url "LOOP.md" "$branch")
  [ -n "$loopdoc" ] || loopdoc="LOOP.md"
  # The interactive-mode guide lives in the engine, published upstream so the
  # link works in every consumer whatever its install layout (submodule or
  # vendored tree).
  harness="https://github.com/${BOUCLE_UPSTREAM_REPO:-ankaboot-source/boucle}/blob/main/lib/onboarding/harness-$lang.md"

  body=$(printf '%s\n' "$template" | _onboarding_render "$login" "$project" "$board" "$loopdoc" "$harness")
  doc_section=$(_onboarding_doc_section "$lang" "$doc_path" "$branch")
  # This literal MUST match forge_onboard_marker (bin/forge/common.sh): the
  # dedup lookup parses exactly this. test/onboarding.bats pins the two.
  marker="<!-- boucle:onboard v=1 user=$login -->"
  # Exactly one marker in the final body: drop any line the source already
  # carries (the tutorial's trailing marker, or an ONBOARDING.md copy), then
  # append the canonical one last.
  if printf '%s\n' "$body" | grep -qE '^[[:space:]]*<!-- boucle:onboard v=1 user='; then
    body=$(printf '%s\n' "$body" | awk '!/^[[:space:]]*<!-- boucle:onboard v=1 user=/')
  fi
  printf '%s\n\n%s\n\n%s' "$body" "$doc_section" "$marker"
}

# _onboarding_verify_assignment <iid> <login> — say loudly when the welcome
# issue does not show <login> among its assignees. The assignment is what
# makes the forge send its "assigned to you" email, and forge_issue_assign
# returns 0 unconditionally, so without this check a failed assignment loses
# the notification in silence. An unreadable assignee list is NOT a failure:
# nothing is printed when the answer cannot be checked.
_onboarding_verify_assignment() {
  local iid="$1" login="$2" want list
  declare -F forge_issue_get > /dev/null 2>&1 || return 0
  want=$(_onboarding_lc "$login")
  list=$(forge_issue_get "$iid" 2> /dev/null \
    | jq -r '(.assignees // [])[] | (.username // .login // "")' 2> /dev/null || true)
  [ -n "$list" ] || return 0
  if ! printf '%s\n' "$list" | grep -qixF -- "$want"; then
    echo "WARN: onboarding: welcome issue #$iid for @$login is not assigned to them — the forge notification email was not sent; assign the issue by hand" >&2
  fi
}

# _onboarding_backfill — BOUCLE_ONBOARD_USERS as a newline list of lowercase
# logins, one per line, empty entries dropped (whitespace around entries is
# tolerated: "alice, bob").
_onboarding_backfill() {
  local login
  printf '%s\n' "${BOUCLE_ONBOARD_USERS:-}" | tr ',' '\n' | while IFS= read -r login; do
    login=$(printf '%s' "$login" | tr -d '[:space:]')
    [ -n "$login" ] || continue
    printf '%s\n' "$(_onboarding_lc "$login")"
  done
}

# onboarding_any_welcome_issue — true when the project already carries at
# least one welcome issue, in ANY state. bin/doctor --audit uses it to tell
# "onboarding never ran" from "its state variable does not persist", which is
# what a silent CI-variable write failure looks like from the config. Answers
# NO on every uncertainty (no forge context, no lookup helper, a failed
# search): an advisory is only worth raising on evidence.
onboarding_any_welcome_issue() {
  declare -F forge_onboard_issue_lookup > /dev/null 2>&1 || return 1
  [ -n "${BOUCLE_PROJECT_ID:-}" ] || return 1
  local iid
  iid=$(forge_onboard_issue_lookup "" 2> /dev/null) || return 1
  [ -n "$iid" ]
}

# boucle_onboarding_run — the doctor-time onboarding sweep. Never exits
# non-zero: every failure is a WARN and the next sweep retries.
boucle_onboarding_run() {
  local enabled
  enabled=$(_onboarding_lc "${BOUCLE_ONBOARD_ENABLED:-false}")
  case "$enabled" in
    true | 1 | yes | on) ;;
    *)
      echo "onboarding: off (BOUCLE_ONBOARD_ENABLED unset or not true)"
      return 0
      ;;
  esac

  if ! declare -F forge_member_list > /dev/null 2>&1; then
    echo "onboarding: WARN — forge_member_list is unavailable — skipping this sweep" >&2
    return 0
  fi
  # The forge marker is the dedup authority: without the lookup the sweep
  # cannot tell "never welcomed" from "already welcomed", and a lost state
  # write then floods the member. Refuse to act rather than guess.
  if ! declare -F forge_onboard_issue_lookup > /dev/null 2>&1; then
    echo "onboarding: WARN — forge_onboard_issue_lookup is unavailable — skipping this sweep (a duplicate welcome email is worse than a late one)" >&2
    return 0
  fi

  local lang
  lang=$(_onboarding_lc "${BOUCLE_ONBOARD_LANG:-en}")
  case "$lang" in
    en | fr) ;;
    *)
      echo "onboarding: WARN — unknown BOUCLE_ONBOARD_LANG='${BOUCLE_ONBOARD_LANG:-}' — falling back to en" >&2
      lang=en
      ;;
  esac

  # ── Eligible members ────────────────────────────────────────────────────
  # Human, active, access level >= Developer (30), non-empty login, and never
  # the bot (login and, when set, numeric ID — case-insensitive on the login).
  # An empty or failed listing is fail-open with NO state write: baselining an
  # empty membership on an API hiccup would welcome the whole project on the
  # next sweep.
  local members
  members=$(forge_member_list 2> /dev/null || true)
  if [ -z "$(printf '%s' "$members" | tr -d '[:space:]')" ]; then
    echo "onboarding: WARN — could not list project members (empty or failed) — skipping this sweep" >&2
    return 0
  fi

  local bot_login bot_id eligible
  bot_login=$(_onboarding_lc "${BOUCLE_BOT_USERNAME:-up-bot}")
  bot_id="${BOUCLE_BOT_ID:-}"
  eligible=$(printf '%s\n' "$members" | awk -F'\t' -v bot="$bot_login" -v botid="$bot_id" '
    {
      login = $2
      level = $4 + 0
      if (login == "") next
      if (tolower(login) == bot) next
      if (botid != "" && $1 == botid) next
      if (level < 30) next
      print login
    }')
  if [ -z "$eligible" ]; then
    echo "onboarding: WARN — no eligible project members found (human, active, access level >= 30) — skipping this sweep" >&2
    return 0
  fi

  # ── Dedup state ─────────────────────────────────────────────────────────
  # BOUCLE_ONBOARDED holds "v1:<login>,<login>,...", logins lowercased. An
  # empty value means "never run": the current eligible members become the
  # baseline so an existing team is not welcomed retroactively.
  local state_raw recorded prev_recorded first_run=0 baseline=0
  state_raw=$(forge_ci_var_get BOUCLE_ONBOARDED 2> /dev/null || true)
  state_raw=$(printf '%s' "$state_raw" | tr -d '[:space:]')
  case "$state_raw" in
    v1:*) recorded="${state_raw#v1:}" ;;
    *) recorded="$state_raw" ;;
  esac
  recorded=$(_onboarding_lc "$recorded")
  prev_recorded="$recorded"
  # An empty state — missing variable OR an empty "v1:" — means "never run":
  # the current eligible members become the baseline so an existing team is
  # not welcomed retroactively.
  if [ -z "$recorded" ]; then
    first_run=1
    recorded=$(printf '%s\n' "$eligible" | tr '[:upper:]' '[:lower:]' | paste -sd, -)
    baseline=$(printf '%s\n' "$eligible" | wc -l | tr -d ' ')
    echo "onboarding: baseline recorded ($baseline members) — nothing sent"
  fi

  # ── Candidates ──────────────────────────────────────────────────────────
  # New eligible members (only once a baseline exists), plus the one-off
  # backfill logins. The backfill works on the first run too (the baseline
  # just recorded them, so it is compared against the PRE-run recorded set)
  # and is ignored once that login is recorded.
  local candidates="" candidate_keys="" login actual key
  if [ "$first_run" -eq 0 ]; then
    while IFS= read -r login; do
      [ -n "$login" ] || continue
      key=$(_onboarding_lc "$login")
      _onboarding_contains "$prev_recorded" "$key" && continue
      candidates="${candidates}${login}
"
      candidate_keys="${candidate_keys}${key}
"
    done <<< "$eligible"
  fi
  while IFS= read -r login; do
    [ -n "$login" ] || continue
    actual=$(printf '%s\n' "$eligible" | grep -ixF -- "$login" | head -n 1 || true)
    [ -n "$actual" ] || continue
    key=$(_onboarding_lc "$actual")
    _onboarding_contains "$prev_recorded" "$key" && continue
    _onboarding_list_has "$candidate_keys" "$key" && continue
    candidates="${candidates}${actual}
"
    candidate_keys="${candidate_keys}${key}
"
  done <<< "$(_onboarding_backfill)"

  # ── Per-run cap ─────────────────────────────────────────────────────────
  # One sweep never creates more than BOUCLE_ONBOARD_MAX_PER_RUN welcome
  # issues (default 5, clamped 1..50): a burst of newcomers would otherwise
  # open a burst of issues and emails at once. The leftover candidates are
  # NOT recorded, so the next sweep picks them up.
  local cap candidate_count
  cap=$(_onboarding_int "${BOUCLE_ONBOARD_MAX_PER_RUN:-5}" 5 1 50)
  candidate_count=$(printf '%s\n' "$candidates" | grep -c '[^[:space:]]' || true)
  if [ "$candidate_count" -gt "$cap" ]; then
    echo "onboarding: capping this sweep at $cap welcome issue(s) — $((candidate_count - cap)) candidate(s) wait for a later sweep"
    candidates=$(printf '%s\n' "$candidates" | grep '[^[:space:]]' | head -n "$cap")
  fi

  # ── Create, assign, record ───────────────────────────────────────────────
  local changed=0 lookup_failed=0 existing project_name="${BOUCLE_PROJECT_PATH:-}" row m_id title body iid assignee
  project_name="${project_name##*/}"
  [ -n "$project_name" ] || project_name="the project"
  while IFS= read -r login; do
    [ -n "$login" ] || continue
    key=$(_onboarding_lc "$login")
    # ── Forge-side dedup ─────────────────────────────────────────────────
    # Ask the forge BEFORE creating, in ANY issue state. The marker in the
    # body outlives a failed state write, so a lost BOUCLE_ONBOARDED costs
    # one lookup per sweep instead of one more email per member.
    if ! existing=$(forge_onboard_issue_lookup "$login" 2> /dev/null); then
      # Fail CLOSED: a failed search is not "no welcome issue exists". Create
      # nothing for this login and leave it unrecorded so the next sweep
      # retries it.
      echo "WARN: onboarding: could not look up an existing welcome issue for @$login — creating nothing this sweep (a duplicate email is worse than a late welcome)" >&2
      lookup_failed=1
      continue
    fi
    if [ -n "$existing" ]; then
      existing=$(printf '%s' "$existing" | tr -d '[:space:]')
      echo "onboarding: @$login already has welcome issue #$existing — recording, not re-sending"
      if ! _onboarding_contains "$recorded" "$key"; then
        recorded="${recorded:+$recorded,}$key"
      fi
      changed=1
      continue
    fi
    row=$(printf '%s\n' "$members" | awk -F'\t' -v login="$login" 'tolower($2) == tolower(login) { print; exit }')
    m_id=$(printf '%s' "$row" | cut -f1)
    # The title follows the tutorial language; the issue list is the first
    # thing the newcomer reads, in the forge's own notification email.
    title="Welcome to $project_name, @$login"
    if [ "$lang" = "fr" ]; then
      title="Bienvenue dans $project_name, @$login"
    fi
    body=$(_onboarding_body "$login" "$project_name" "$lang")
    iid=$(forge_issue_create "$title" "$body" 2> /dev/null || echo "")
    if [ -z "$iid" ]; then
      echo "onboarding: WARN — could not create the welcome issue for @$login" >&2
      continue
    fi
    # GitLab assigns by numeric user ID, GitHub by login (see forge_issue_assign).
    if [ "${BOUCLE_FORGE:-gitlab}" = "github" ]; then
      assignee="$login"
    else
      assignee="$m_id"
    fi
    if ! forge_issue_assign "$iid" "$assignee"; then
      echo "onboarding: WARN — welcome issue #$iid created but could not be assigned to @$login" >&2
    fi
    _onboarding_verify_assignment "$iid" "$login"
    echo "onboarding: welcome issue #$iid for @$login"
    key=$(_onboarding_lc "$login")
    if ! _onboarding_contains "$recorded" "$key"; then
      recorded="${recorded:+$recorded,}$key"
    fi
    changed=1
  done <<< "$candidates"

  # ── Persist, then read back ──────────────────────────────────────────────
  # forge_ci_var_set is fire-and-forget by contract, so the write is a LEASE:
  # read it back, and name the likely cause when the bot token cannot write
  # forge variables — that silence is what the forge-marker lookup above
  # stands behind, so it costs lookups, never duplicate emails.
  if [ "$first_run" -eq 1 ] || [ "$changed" -eq 1 ]; then
    if [ "$lookup_failed" -eq 1 ]; then
      # A failed lookup leaves the state UNTOUCHED: writing now would record
      # members that were never checked, and the next sweep could not retry
      # them.
      echo "onboarding: WARN — a welcome-issue lookup failed this sweep — BOUCLE_ONBOARDED left untouched, the next sweep retries" >&2
    else
      local new_state="v1:$recorded" readback
      forge_ci_var_set BOUCLE_ONBOARDED "$new_state" false false || true
      readback=$(forge_ci_var_get BOUCLE_ONBOARDED 2> /dev/null || true)
      readback=$(printf '%s' "$readback" | tr -d '[:space:]')
      if [ -z "$readback" ] || [ "$readback" != "$new_state" ]; then
        echo "WARN: onboarding: BOUCLE_ONBOARDED did not persist — the bot token cannot write project CI variables, which requires the Maintainer role on GitLab (a Developer bot's write fails silently). The forge marker still prevents a duplicate welcome, but the state stays a cache re-checked on every sweep." >&2
      fi
    fi
  fi
  return 0
}
