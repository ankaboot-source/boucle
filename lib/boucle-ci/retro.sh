#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2154,SC1091,SC2250
# lib/boucle-ci/retro.sh — retro stage (#139).
#
# The retro is boucle's return path to itself: a periodic, bounded analysis of
# the loops it already measured (health.jsonl rows on the metrics branch, the
# terminal state of every issue, the lessons) that proposes improvements
# UPSTREAM — anonymised, as a contributor, never as an automatic merge.
#
# This file carries three layers:
#
#   1. POST HELPERS (retro_post_*) — the ONLY way the retro agent is allowed
#      to touch a forge. Every body passes through retro_scrub, and every
#      write is a no-op under BOUCLE_RETRO_DRY_RUN. bin/retro-post is the thin
#      CLI the agent invokes; enforcing this in code (not in the prompt) is
#      the whole point (LESSONS.yml lesson #38).
#   2. THE STAGE (boucle_ci_retro) — guards, window, digest, agent, summary
#      parse, record, anti-accumulation, optional T2 contribution chain.
#   3. THE DOCTOR HOOK (boucle_retro_doctor_chain) — the periodic trigger.
#
# Exit semantics: a retro failure must NEVER block the next loop run, so every
# step is fail-open (log + exit 0) — EXCEPT the agent invocation itself, whose
# exit 3 (silent failure) / 4 (provider down) is bin/jc's own contract and is
# propagated so the job is visibly red.

# First-ever retro window, in days. A CONSTANT, not a knob: a first run must
# be bounded, and a wider window is never more useful than the next run.
_RETRO_FIRST_WINDOW_DAYS=60
# Per-run bounds. The digest is fed to a 30-step model, not archived.
_RETRO_MAX_ISSUES=40
_RETRO_MAX_CLOSED=30
_RETRO_MAX_LESSONS=10
# How many of the issues the window could not measure are NAMED in the
# metrics_coverage line. The count is always exact; the names are bounded so
# the line stays one line.
_RETRO_MAX_MISSING_IDS=8

# ── Post helpers (agent-facing) ───────────────────────────────────────────

# _retro_upstream <fn> [args...]
#
# Call an upstream (= GitHub) forge helper with explicit repo+token. The
# upstream helpers live in bin/forge/github.sh even on a GitLab consumer (the
# upstream is always GitHub, BOUCLE_UPSTREAM_TOKEN is always a GitHub PAT), so
# when the active backend does not define them, load the GitHub backend in a
# SUBSHELL — sourcing it in-process would overwrite the consumer's own
# forge_* functions with GitHub implementations.
_retro_upstream() {
  local fn="$1"
  shift
  if type "$fn" > /dev/null 2>&1; then
    "$fn" "$@"
    return $?
  fi
  (
    # shellcheck source=/dev/null
    source "${BOUCLE_HOME:-.}/bin/forge/github.sh" 2> /dev/null || exit 1
    "$fn" "$@"
  )
}

# _retro_upstream_creds <what>
#
# Resolve repo+token once for a post helper; fail with a message (never
# silently post somewhere else) when no token is available.
_retro_upstream_creds() {
  local what="$1"
  RETRO_UPSTREAM_REPO="${BOUCLE_UPSTREAM_REPO:-ankaboot-source/boucle}"
  RETRO_UPSTREAM_TOKEN=$(retro_upstream_token 2> /dev/null || echo "")
  if [ -z "$RETRO_UPSTREAM_TOKEN" ]; then
    echo "ERROR: no upstream token for $what (set BOUCLE_UPSTREAM_TOKEN — a GitHub PAT with public_repo scope)" >&2
    return 1
  fi
  return 0
}

# retro_post_report <title> <body>
#
# Create the LOCAL retro report issue (label boucle:retro — the dispatch guard
# skips it). Prints "report=<iid>". The body is scrubbed: even the local
# report may later be quoted upstream, and the agent must never handle an
# unsanitized string in the first place.
retro_post_report() {
  local title="$1" body="$2"
  if [ -z "$title" ]; then
    echo "ERROR: retro_post_report needs a title" >&2
    return 1
  fi
  # The TITLE is agent free-text too — scrub it like the body (B3). The
  # digest carries consumer issue titles, so a title is a real leak surface.
  local scrubbed scrubbed_title
  scrubbed=$(printf '%s' "$body" | retro_scrub)
  scrubbed_title=$(printf '%s' "$title" | retro_scrub)
  if retro_dry_run; then
    echo "[retro] dry-run: skip local report issue"
    return 0
  fi
  # The dispatch guard keys on the label; create it lazily (idempotent,
  # best-effort — bin/setup provisions it on fresh installs).
  forge_label_create "boucle:retro" "#5319E7" > /dev/null 2>&1 || true
  local iid
  iid=$(forge_issue_create "$scrubbed_title" "$scrubbed" "boucle:retro" 2> /dev/null) || iid=""
  if [ -z "$iid" ]; then
    echo "ERROR: could not create the local report issue" >&2
    return 1
  fi
  echo "[retro-post] report=$iid"
}

# retro_post_create <title> <body>
# Create an UPSTREAM proposal issue (label boucle:report — never dispatched
# there either). Prints "created=<iid>".
retro_post_create() {
  local title="$1" body="$2"
  if [ -z "$title" ]; then
    echo "ERROR: retro_post_create needs a title" >&2
    return 1
  fi
  local scrubbed scrubbed_title
  scrubbed=$(printf '%s' "$body" | retro_scrub)
  scrubbed_title=$(printf '%s' "$title" | retro_scrub)
  if retro_dry_run; then
    echo "[retro] dry-run: skip upstream proposal issue"
    return 0
  fi
  _retro_upstream_creds "the upstream proposal" || return 1
  # The upstream anti-loop guard keys on boucle:report EXISTING there. Create
  # it lazily (best-effort: if it already exists the create below still works,
  # if creation is denied the create fails loud instead of posting without
  # the guard).
  _retro_upstream forge_label_create_in "$RETRO_UPSTREAM_REPO" "$RETRO_UPSTREAM_TOKEN" \
    "boucle:report" "#1D76DB" > /dev/null 2>&1 || true
  local iid
  iid=$(_retro_upstream forge_issue_create_in "$RETRO_UPSTREAM_REPO" "$RETRO_UPSTREAM_TOKEN" \
    "$scrubbed_title" "$scrubbed" "boucle:report") || iid=""
  if [ -z "$iid" ]; then
    echo "ERROR: could not create the upstream proposal issue" >&2
    return 1
  fi
  echo "[retro-post] created=$iid"
}

# retro_post_enrich <upstream_iid> <body>
# Comment an anonymised case on an existing upstream proposal. Prints
# "enriched=<iid>". Enrichment is the default over creation (anti-noise).
retro_post_enrich() {
  local iid="$1" body="$2"
  if [ -z "$iid" ]; then
    echo "ERROR: retro_post_enrich needs an upstream issue number" >&2
    return 1
  fi
  local scrubbed
  scrubbed=$(printf '%s' "$body" | retro_scrub)
  if retro_dry_run; then
    echo "[retro] dry-run: skip upstream enrichment comment on #$iid"
    return 0
  fi
  _retro_upstream_creds "the upstream comment" || return 1
  if ! _retro_upstream forge_issue_note_in "$RETRO_UPSTREAM_REPO" "$RETRO_UPSTREAM_TOKEN" \
    "$iid" "$scrubbed"; then
    echo "ERROR: could not comment on upstream issue #$iid" >&2
    return 1
  fi
  echo "[retro-post] enriched=$iid"
}

# retro_post_pr <title> <head> <base> <body>
# Open the T2 contributor PR upstream. Prints "pr=<iid>".
retro_post_pr() {
  local title="$1" head="$2" base="$3" body="$4"
  if [ -z "$title" ] || [ -z "$head" ] || [ -z "$base" ]; then
    echo "ERROR: retro_post_pr needs a title, a head branch and a base branch" >&2
    return 1
  fi
  # head/base are not free text — validate the branch charset instead of
  # scrubbing them (a branch name is structural; a scrub would corrupt it).
  case "$head" in
    *[!A-Za-z0-9._/-]*)
      echo "ERROR: invalid head branch name '$head'" >&2
      return 1
      ;;
  esac
  case "$base" in
    *[!A-Za-z0-9._/-]*)
      echo "ERROR: invalid base branch name '$base'" >&2
      return 1
      ;;
  esac
  local scrubbed scrubbed_title
  scrubbed=$(printf '%s' "$body" | retro_scrub)
  scrubbed_title=$(printf '%s' "$title" | retro_scrub)
  if retro_dry_run; then
    echo "[retro] dry-run: skip upstream pull request"
    return 0
  fi
  _retro_upstream_creds "the upstream pull request" || return 1
  local iid
  iid=$(_retro_upstream forge_pr_create_in "$RETRO_UPSTREAM_REPO" "$RETRO_UPSTREAM_TOKEN" \
    "$scrubbed_title" "$head" "$base" "$scrubbed") || iid=""
  if [ -z "$iid" ]; then
    echo "ERROR: could not open the upstream pull request" >&2
    return 1
  fi
  echo "[retro-post] pr=$iid"
}

# ── Digest (pre-anonymisation build) ──────────────────────────────────────

# _retro_build_digest <out-file> <since-iso>
#
# Assemble the window digest the retro agent reads: one JSON line per issue
# (bounded), window aggregates, closed-issue titles, recent lesson titles and
# the open upstream proposals (dedup/enrichment candidates). The file is
# scrubbed with retro_scrub as it is written — unsanitized consumer identity
# MUST NOT reach the disk, let alone the model.
#
# The data source is the metrics branch, fetched through the working repo's
# own remote (same credential reason as boucle_metrics_git_append): raw
# health rows carry runs/verdicts/setup_failures/models/tokens/cost, the
# metrics rows carry the terminal state.
#
# The digest cross-checks its own completeness: a window with closed issues but
# ZERO metrics rows is a HOLLOW retro (the primary evidence layer is missing and
# the digest would otherwise render clean), so it carries an explicit, greppable
# `WARNING: metrics blackout` banner. A failed fetch and a fetch that returned no
# rows are reported with distinct wording — different root causes. When the
# branch is readable, the banner also names the collector's liveness state from
# the persisted publish events and the branch's liveness signal (unwired |
# wired-mid-window | wired-failing | wired-ok, rows lost) instead of offering a
# disjunction — see _retro_blackout_cause.
#
# Heartbeats are counted, never conflated with rows: `event=heartbeat` lines
# prove the push path works and MUST NOT make a window with zero issue rows
# look populated. The separate count is what lets the digest say "the branch is
# alive but its measurement layer has never produced a row" — the state that
# used to be indistinguishable from a quiet window.
#
# Returns non-zero only when nothing could be assembled at all.
# _retro_renumber_map — stdin: one consumer IID per line, in order of first
# appearance; stdout: "<old>\t#<new>" lines. Deterministic per window. The
# digest must never carry a raw consumer issue number (S3): the renumbering
# is the code-enforced part, retro_scrub cannot know which integers are IIDs.
_retro_renumber_map() {
  awk 'NF && !seen[$0]++ { printf "%s\t#%d\n", $0, ++n }'
}

# _retro_blackout_cause <publish-events> <last-ok> <last-reason> <fetched> \
#                       [branch-issue-rows] [window-heartbeats] [hook-defined] \
#                       [previous-blackout]
#
# Name WHY a window has closed issues and zero metrics rows, from the outcome
# events the collector now records on every terminal transition
# (boucle_metrics_publish_event: event=metrics_publish, ok, reason). Absence
# alone cannot tell the failures apart, and they have different fixes:
#
#   unwired           no metrics_publish event anywhere — the terminal
#                     transition never invoked the collector.
#   wired-mid-window  no event anywhere, yet the push path is demonstrably
#                     alive (a heartbeat IN the window) and the terminal hook
#                     IS defined at the synced engine tip. The wiring landed
#                     after every terminal transition in this window: the
#                     collector is fixed in code, the window is simply older
#                     than the fix. Needs one more window, not a human.
#   wired-failing     events exist and the last one failed, OR a previous
#                     window already spent the wired-mid-window grace and
#                     this one is again row-less — the collector ran (or was
#                     wired before the window opened) and its last publish
#                     failed / never fired. The reason (disabled |
#                     no_health_data | git_append_failed) names what broke.
#   wired-ok, rows lost
#                     events exist and reported success, yet no row is in the
#                     window — the row was written and lost after the fact.
#   disabled          an explicit BOUCLE_METRICS_ENABLED opt-out, or an event
#                     with reason=disabled — deliberate, not a defect.
#
# The mid-window signature is deliberately narrow: branch-issue-rows MUST be 0
# (a branch that already carries a row proves the hook ran before, so zero rows
# now is not "the wiring came too late"), a heartbeat MUST be IN the window to
# GRANT the grace (an old heartbeat does not prove the push path still works),
# and the hook MUST be defined at the engine tip (the digest runs after
# lib/boucle.sh is sourced, so the function table IS the synced engine).
#
# The watch is BOUNDED and its state is durable: once any earlier blackout was
# classified wired-mid-window, every later row-less window with the hook still
# defined is wired-failing, even if the immediately preceding window was quiet
# (its record has blackout=null) or already escalated. Content convergence —
# the hook present at the engine tip — is what ends the grace, never a
# heartbeat: a heartbeat proves the push path, not that the terminal publisher
# fired. Without the bound, a regression in the issue-row path after a correct
# wiring would be masked forever by alternating grace windows.
#
# When the branch itself could not be fetched and no event is available, the
# digest says so rather than guessing. An event CAN still be available in that
# case: the last outcome is mirrored to a CI variable, which is the only
# signal that survives a run whose metrics push failed.
_retro_blackout_cause() {
  local events="${1:-0}" last_ok="${2:-}" last_reason="${3:-unknown}" fetched="${4:-no}"
  local branch_rows="${5:-0}" window_heartbeats="${6:-0}" hook_defined="${7:-no}" prev_blackout="${8:-}"
  case "$events" in '' | *[!0-9]*) events=0 ;; esac
  case "$branch_rows" in '' | *[!0-9]*) branch_rows=0 ;; esac
  case "$window_heartbeats" in '' | *[!0-9]*) window_heartbeats=0 ;; esac
  if [ "$fetched" != yes ] && [ "$events" -eq 0 ]; then
    echo "unclassified — the metrics branch could not be fetched, so neither rows nor publish events are visible"
    return 0
  fi
  if [ "$events" -eq 0 ]; then
    if ! boucle_metrics_enabled; then
      echo "disabled — BOUCLE_METRICS_ENABLED opted out of the branch write: the blackout is deliberate, not a defect"
    elif [ "$branch_rows" -eq 0 ] && [ "$hook_defined" = yes ]; then
      case "$prev_blackout" in
        wired-mid-window | wired-failing)
          echo "wired-failing — a previous window was classified wired-mid-window and this one again carries no metrics row: the engine content at this tip defines the terminal publish hook (content convergence, not heartbeat presence), yet no metrics_publish event exists (the terminal hook is defined but not firing); the bounded watch is over"
          ;;
        *)
          if [ "$window_heartbeats" -gt 0 ]; then
            echo "wired-mid-window — the terminal publish hook is defined at the synced engine tip, but it landed after every terminal transition in this window: the push path works (heartbeat present), the wiring was simply too late"
          else
            echo "unwired — no metrics_publish event anywhere for the window: the terminal transition never invoked the collector"
          fi
          ;;
      esac
    else
      echo "unwired — no metrics_publish event anywhere for the window: the terminal transition never invoked the collector"
    fi
  elif [ "$last_ok" = false ]; then
    if [ "$last_reason" = disabled ]; then
      echo "disabled — BOUCLE_METRICS_ENABLED opted out of the branch write: the blackout is deliberate, not a defect"
    else
      echo "wired-failing — the collector ran and its last publish failed (reason: ${last_reason:-unknown})"
    fi
  else
    echo "wired-ok, rows lost — the collector reported a successful publish, but no row is visible in the window"
  fi
}

# _retro_publish_hook_defined
# yes when the engine this job sourced defines the terminal publish hook. The
# digest runs after lib/boucle.sh has been sourced, so the function table IS
# the synced engine tip: an engine that predates the wiring has no such
# function, and a defined one is exactly the code this job executes. Used only
# to tell "never wired" from "wired after the window's terminals".
_retro_publish_hook_defined() {
  declare -F boucle_metrics_publish > /dev/null 2>&1 && echo yes || echo no
}

# _retro_lesson_title <id>
#
# The title of lesson <id> in the file its prefix names: e<N> the engine file
# (${BOUCLE_HOME}/LESSONS.yml), l<N> this repository's own file
# (${BOUCLE_WORKSPACE}/LESSONS.yml) when that is a DIFFERENT file — the same
# number in the two files is two unrelated entries. Prints nothing when no
# title is found; the caller falls back to the id alone.
_retro_lesson_title() {
  local id="$1" num file
  local engine_file="${BOUCLE_HOME:-}/LESSONS.yml"
  local repo_file="${BOUCLE_WORKSPACE:-}/LESSONS.yml"
  case "$id" in
    e*)
      num="${id#e}"
      file="$engine_file"
      ;;
    l*)
      num="${id#l}"
      [ -n "${BOUCLE_WORKSPACE:-}" ] || return 0
      file="$repo_file"
      [ -f "$file" ] || return 0
      if [ "$(readlink -f "$file" 2> /dev/null)" = "$(readlink -f "$engine_file" 2> /dev/null)" ]; then
        return 0
      fi
      ;;
    *) return 0 ;;
  esac
  [ -f "$file" ] || return 0
  awk -v want="$num" '
    /^[0-9]+:/ { num = $0; sub(/:.*/, "", num); next }
    num == want && /^  title:/ { sub(/^  title:[[:space:]]*/, ""); print; exit }
  ' "$file" 2> /dev/null
}

_retro_build_digest() {
  local out="$1" since="$2"
  local tmp
  tmp=$(mktemp -d 2> /dev/null) || return 1
  local until
  until=$(date -u +%Y-%m-%dT%H:%M:%SZ)

  # ── Metrics snapshot ────────────────────────────────────────────────
  # THREE states, not two, because "the collector wrote nothing" and "the fetch
  # failed" have different root causes and the digest MUST say which one. A
  # hollow window renders clean otherwise (the blackout banner below is what
  # makes it loud):
  #   metrics_fetch=no            → branch / credential / remote missing
  #   metrics_fetch=yes, 0 rows   → no summary row; the publish events decide
  #                                 whether the collector was unwired, failed,
  #                                 or succeeded and lost its row
  #   metrics_fetch=yes, N rows   → normal
  local metrics_fetch=no metrics_rows=0 metrics_window_rows=0 metrics_last_ts=""
  # Heartbeats are liveness rows, not measurements. They are counted
  # separately and NEVER enter metrics_rows / metrics_window_rows: a heartbeat
  # that counted as a row would make an empty evidence layer look populated,
  # which is the exact blindness this digest exists to report.
  # metrics_window_heartbeats is the subset with a timestamp at or after
  # `since`: only that subset proves the push path was alive DURING this
  # window. An older heartbeat proves only that it once worked, and must not
  # turn a blackout into "the wiring landed mid-window".
  local metrics_heartbeats=0 metrics_window_heartbeats=0 metrics_last_issue_ts=""
  # `measurements` are issue rows that carry run facts: not a coverage row
  # (`coverage: no-data` / a `no_health_data` gap) and not a degenerate shell
  # row (`runs = 0` / a `no_runs` gap). The digest legend has always called the
  # last issue row "the newest measurement"; counting coverage and shell rows
  # there made the line claim a measurement the window did not have, and put a
  # window-internal timestamp beside `issue rows: 0` (#399).
  local metrics_window_measurements=0
  : > "$tmp/metrics.jsonl"
  : > "$tmp/raw-list"
  if git rev-parse --git-dir > /dev/null 2>&1 \
    && git remote get-url origin > /dev/null 2>&1 \
    && git fetch -q --depth 1 origin "$BOUCLE_METRICS_BRANCH" 2> /dev/null; then
    git cat-file -p "FETCH_HEAD:$BOUCLE_METRICS_FILE" > "$tmp/metrics.jsonl" 2> /dev/null || : > "$tmp/metrics.jsonl"
    git ls-tree -r --name-only FETCH_HEAD -- "$BOUCLE_METRICS_RAW_DIR" > "$tmp/raw-list" 2> /dev/null || : > "$tmp/raw-list"
    metrics_fetch=yes
  fi
  # The LAST NON-NULL blackout class in retros.jsonl, not merely the last
  # line: a quiet window records blackout=null and would otherwise reset the
  # grace and let a broken issue-row path alternate grace/escalation forever.
  # wired-mid-window means "the hook landed after the terminals"; from then on
  # zero rows with the hook present are a real failure. Missing history is
  # unknown, never a failure (the digest simply has no grace to grant).
  local prev_blackout=""
  if [ "$metrics_fetch" = yes ]; then
    prev_blackout=$(git cat-file -p "FETCH_HEAD:${BOUCLE_RETRO_FILE:-retros.jsonl}" 2> /dev/null \
      | jq -R -s -r '
          split("\n") | map(fromjson? // empty) | map(select(type == "object"))
          | map(.blackout // empty) | map(select(. != "")) | last // empty' \
        2> /dev/null || true)
  fi
  if [ -s "$tmp/metrics.jsonl" ]; then
    # `fromjson? // empty` per line: one truncated line (a crash mid-append)
    # must not discard the rows that DID parse and turn a measured window into
    # a blackout. One pass yields every figure the digest needs, so the three
    # counts can never disagree with each other.
    local _mstats
    _mstats=$(jq -R -s -r --arg since "$since" '
      split("\n") | map(fromjson? // empty) | map(select(type == "object")) as $rows
      | ($rows | map(select(.issue != null and .issue != ""))) as $issues
      | ($issues
          | map(select(.coverage != "no-data"))
          | map(select(((.telemetry_gap // []) | index("no_health_data")) == null))
          | map(select(((.telemetry_gap // []) | index("no_runs")) == null))
          | map(select(.runs != 0))) as $measured
      | ($rows | map(select(.event == "heartbeat"))) as $hb
      | [ ($issues | length),
          ([$issues[] | select((.timestamp // "") >= $since)] | length),
          (([$rows[] | .timestamp // empty] | max) // ""),
          (([$measured[] | .timestamp // empty] | max) // ""),
          ($hb | length),
          ([$hb[] | select((.timestamp // "") >= $since)] | length),
          ([$measured[] | select((.timestamp // "") >= $since)] | length)
        ] | @tsv' "$tmp/metrics.jsonl" 2> /dev/null || echo "")
    if [ -n "$_mstats" ]; then
      metrics_rows=$(printf '%s' "$_mstats" | cut -f1)
      metrics_window_rows=$(printf '%s' "$_mstats" | cut -f2)
      metrics_last_ts=$(printf '%s' "$_mstats" | cut -f3)
      metrics_last_issue_ts=$(printf '%s' "$_mstats" | cut -f4)
      metrics_heartbeats=$(printf '%s' "$_mstats" | cut -f5)
      metrics_window_heartbeats=$(printf '%s' "$_mstats" | cut -f6)
      metrics_window_measurements=$(printf '%s' "$_mstats" | cut -f7)
    fi
    # A jq parse error can still emit partial output, so coerce the counts back
    # to integers: a count is compared with -eq, never trusted as text (the
    # `grep -c` "0\n0" class of bug).
    case "$metrics_rows" in '' | *[!0-9]*) metrics_rows=0 ;; esac
    case "$metrics_window_rows" in '' | *[!0-9]*) metrics_window_rows=0 ;; esac
    case "$metrics_heartbeats" in '' | *[!0-9]*) metrics_heartbeats=0 ;; esac
    case "$metrics_window_heartbeats" in '' | *[!0-9]*) metrics_window_heartbeats=0 ;; esac
    case "$metrics_window_measurements" in '' | *[!0-9]*) metrics_window_measurements=0 ;; esac
  fi
  # A tolerant array of the metrics log for every LATER consumer. `--slurpfile`
  # parses every line or dies, and the real branch carries stray non-JSON
  # lines: slurping the raw log emptied the per-issue rows while the summary
  # counts above (parsed per line) saw them — the contradiction this cross-check
  # exists to catch (#399). One tolerant pass, one file, shared by the row
  # assembly and the coverage reconciliation.
  jq -R -s -c '
    split("\n") | map(fromjson? // empty) | map(select(type == "object"))' \
    "$tmp/metrics.jsonl" > "$tmp/metrics-rows.json" 2> /dev/null \
    || printf '[]' > "$tmp/metrics-rows.json"
  # The ids that MUST have a per-issue file: in-window issue rows that carry
  # run facts. A coverage/shell row has no health log by construction, so its
  # absent raw file is explained by the coverage line — never counted as a
  # failed fetch.
  jq -r --arg since "$since" '
    map(select(.issue != null and .issue != ""))
    | map(select((.timestamp // "") >= $since))
    | map(select(.coverage != "no-data"))
    | map(select(((.telemetry_gap // []) | index("no_health_data")) == null))
    | map(select(((.telemetry_gap // []) | index("no_runs")) == null))
    | map(select(.runs != 0))
    | .[].issue | tostring' "$tmp/metrics-rows.json" 2> /dev/null \
    | sort -u > "$tmp/measurement-ids" || : > "$tmp/measurement-ids"

  # Which issues are in the window? Newest _RETRO_MAX_ISSUES by terminal
  # timestamp when the summary rows exist. Without them (an old consumer, or a
  # window the summary query cannot answer), fall back to the raw file names —
  # bounded, not ordered by recency, and the digest names the fallback.
  #
  # The query is parsed PER LINE (`fromjson?`), never with `jq -s`: slurp mode
  # fails on the first malformed line, and the real metrics branch carries
  # stray non-JSON lines. That failure used to empty the window list, silently
  # switch to the raw scan and read zero per-issue rows while the summary rows
  # were present — the digest then printed `issue rows: 0` beside a
  # window-internal `last issue row` (#399).
  local issue_list="" issue_list_source=metrics
  local issue_list_query=skipped issue_list_matched=0 issue_list_fallback=none
  if [ -s "$tmp/metrics.jsonl" ]; then
    local _window_list
    if _window_list=$(jq -R -s -r --arg since "$since" --argjson max "$_RETRO_MAX_ISSUES" '
        split("\n") | map(fromjson? // empty) | map(select(type == "object"))
        | map(select(.issue != null and .issue != "") | .issue |= tostring)
        | map(select((.timestamp // "") >= $since))
        | sort_by(.timestamp) | reverse
        | reduce .[] as $row ({seen: [], ids: []};
            if (.seen | index($row.issue)) != null then .
            else {seen: (.seen + [$row.issue]), ids: (.ids + [$row.issue])}
            end)
        | "\(.ids | length)\t" + (.ids[0:$max] | join("\t"))' \
      "$tmp/metrics.jsonl" 2> /dev/null); then
      issue_list_query=ok
      issue_list_matched=$(printf '%s\n' "$_window_list" | cut -f1)
      issue_list=$(printf '%s\n' "$_window_list" | cut -f2- | tr '\t' '\n' | sed '/^$/d')
      case "$issue_list_matched" in '' | *[!0-9]*) issue_list_matched=0 ;; esac
      [ "$issue_list_matched" -gt 0 ] || issue_list_query=empty
    else
      issue_list_query=error
    fi
  fi
  # Only a measurement needs a per-issue file: a coverage/shell row has no
  # health log by construction, and reading (then reporting missing) a file for
  # it manufactures a fetch failure out of a non-measurement. When the window
  # query DID answer, intersect with the measurement ids; an empty intersection
  # is a query/measurement mismatch to flag, never a reason to fall back.
  if [ "$issue_list_query" = ok ]; then
    if [ -s "$tmp/measurement-ids" ]; then
      issue_list=$(printf '%s\n' "$issue_list" | grep -Fxf "$tmp/measurement-ids" 2> /dev/null || true)
    else
      issue_list=""
    fi
  fi
  if [ -z "$issue_list" ] && [ "$issue_list_query" != ok ]; then
    issue_list_source=raw
    issue_list=$(sed -n 's|^.*/\([^/]*\)\.jsonl$|\1|p' "$tmp/raw-list" 2> /dev/null \
      | head -n "$_RETRO_MAX_ISSUES" || echo "")
    if [ -n "$issue_list" ]; then
      issue_list_fallback=raw-scan
    else
      issue_list_fallback=raw-scan-empty
    fi
  fi
  local issue_list_selected=0
  [ -z "$issue_list" ] || issue_list_selected=$(printf '%s\n' "$issue_list" | grep -c . 2> /dev/null || true)
  case "$issue_list_selected" in '' | *[!0-9]*) issue_list_selected=0 ;; esac

  # Tag every raw line with its issue (the file name carries it, the lines do
  # not) and jq-assemble one row per issue. Each row also carries `gaps`: what
  # it could NOT measure, in the same vocabulary as the row's telemetry_gap on
  # the metrics branch. Without it the reader cannot tell an empty `verdicts`
  # array (no gate outcome recorded — the gates are invisible) from a `cost_usd`
  # null (no pricing configured — the money is unknown), and both read as
  # findings about the loop when neither is one.
  : > "$tmp/raw.jsonl"
  # The bounded fetch is OBSERVABLE: every selected issue ends up counted as
  # read (at least one parsable object reached raw.jsonl), empty (the file
  # exists and carries no parsable object) or missing (the file is absent). A
  # zero read used to be indistinguishable from "the window had no issues",
  # which is how the digest silently compensated for a failed raw fetch (#399).
  local iid
  local raw_issues_read=0 raw_issues_missing=0 raw_issues_empty=0
  local raw_issues_expected=0 raw_expected_read=0 raw_expected_missing=0 raw_expected_empty=0
  local raw_issue_in="$tmp/raw-issue.in" raw_issue_out="$tmp/raw-issue.out"
  while IFS= read -r iid; do
    [ -n "$iid" ] || continue
    local expected=no
    if grep -qxF -- "$iid" "$tmp/measurement-ids" 2> /dev/null; then
      expected=yes
      raw_issues_expected=$((raw_issues_expected + 1))
    fi
    if git cat-file -p "FETCH_HEAD:${BOUCLE_METRICS_RAW_DIR}/${iid}.jsonl" \
      > "$raw_issue_in" 2> /dev/null; then
      # Per line, tolerant: a truncated health line (a crash mid-append) MUST
      # NOT discard the rows that DID parse.
      if jq -R -c --arg iid "$iid" 'fromjson? | select(type == "object") | . + {issue: $iid}' \
        "$raw_issue_in" > "$raw_issue_out" 2> /dev/null && [ -s "$raw_issue_out" ]; then
        raw_issues_read=$((raw_issues_read + 1))
        [ "$expected" = no ] || raw_expected_read=$((raw_expected_read + 1))
        cat "$raw_issue_out" >> "$tmp/raw.jsonl" 2> /dev/null || true
      else
        raw_issues_empty=$((raw_issues_empty + 1))
        [ "$expected" = no ] || raw_expected_empty=$((raw_expected_empty + 1))
      fi
    else
      raw_issues_missing=$((raw_issues_missing + 1))
      [ "$expected" = no ] || raw_expected_missing=$((raw_expected_missing + 1))
    fi
  done <<< "$issue_list"
  # Why did the bounded fetch read nothing (or not everything)? A closed
  # vocabulary, so the digest line and the machine marker name the same cause:
  # no-measurement = the selected issues are coverage/shell rows (no health log
  # by construction); source-unavailable = no metrics branch; empty-window =
  # nothing in window; query-miss/query-error/bound = the window query selected
  # no measurement id;
  # raw-missing/raw-empty/raw-unusable = the selected files were absent, empty
  # or unparsable; partial = some read, some not.
  local issue_fetch_reason=ok
  if [ "$issue_list_selected" -gt 0 ]; then
    if [ "$raw_issues_expected" -gt 0 ]; then
      if [ "$raw_expected_read" -gt 0 ]; then
        if [ $((raw_expected_read + raw_expected_missing + raw_expected_empty)) -gt "$raw_expected_read" ]; then
          issue_fetch_reason=partial
        fi
      elif [ "$raw_expected_missing" -gt 0 ]; then
        issue_fetch_reason=raw-missing
      elif [ "$raw_expected_empty" -gt 0 ]; then
        issue_fetch_reason=raw-empty
      else
        issue_fetch_reason=raw-unusable
      fi
    elif [ "$raw_issues_read" -gt 0 ]; then
      # The raw fallback named the files and they read: no summary measurement
      # exists to compare against, but the fetch itself succeeded.
      issue_fetch_reason=ok
    elif [ "$metrics_window_measurements" -gt 0 ]; then
      issue_fetch_reason=query-miss
    else
      # Every selected issue is a coverage/shell row: no health log was ever
      # written for it, so there is nothing to fetch. Naming this apart from
      # `ok` keeps `0 read of N selected` from reading as a failed fetch.
      issue_fetch_reason=no-measurement
    fi
  elif [ "$issue_list_query" = error ]; then
    issue_fetch_reason=query-error
  elif [ "$metrics_fetch" != yes ]; then
    issue_fetch_reason=source-unavailable
  elif [ "$metrics_window_rows" -eq 0 ]; then
    issue_fetch_reason=empty-window
  elif [ "$metrics_window_measurements" -eq 0 ]; then
    issue_fetch_reason=no-measurement
  elif [ "$issue_list_matched" -gt 0 ] && [ "$_RETRO_MAX_ISSUES" -eq 0 ]; then
    issue_fetch_reason=bound
  else
    issue_fetch_reason=query-miss
  fi

  # ── Collector liveness (publish outcome events) ─────────────────────
  # Every terminal transition records what the publish attempt did:
  # {"event":"metrics_publish","iid":...,"ok":true|false,"reason":...}.
  # Those events are the only signal that separates "never called" from
  # "called and failed" — both leave zero rows, and the blackout warning must
  # state which one happened. Scan the WHOLE raw tree, not `$tmp/raw.jsonl`:
  # that slice is bounded to $_RETRO_MAX_ISSUES, so a consumer with a longer
  # history would misread a failing collector as unwired whenever the event
  # fell outside the first 40 file names. `git grep` reads committed blobs
  # from the fetched tree without a checkout.
  local publish_events=0 publish_last_ok="" publish_last_reason="unknown"
  : > "$tmp/publish-events.jsonl"
  if [ "$metrics_fetch" = yes ]; then
    git grep -h -E '"event"[[:space:]]*:[[:space:]]*"metrics_publish"' \
      FETCH_HEAD -- "$BOUCLE_METRICS_RAW_DIR" \
      > "$tmp/publish-events.jsonl" 2> /dev/null \
      || : > "$tmp/publish-events.jsonl"
  fi
  # The last outcome is also mirrored outside git. This is the ONLY signal
  # that survives the failure the diagnosis exists to name: when every push
  # fails, the branch does not exist, the fetch above fails, and no raw event
  # can be read. Without this line the digest would answer `unclassified`
  # forever for a consumer whose collector is wired and failing.
  if type forge_ci_var_get > /dev/null 2>&1 && [ -n "${BOUCLE_PROJECT_ID:-}" ]; then
    local _last_publish
    _last_publish=$(forge_ci_var_get "$BOUCLE_METRICS_LAST_PUBLISH_VAR" 2> /dev/null || true)
    if [ -n "$_last_publish" ]; then
      printf '%s\n' "$_last_publish" >> "$tmp/publish-events.jsonl" 2> /dev/null || true
    fi
  fi
  if [ -s "$tmp/publish-events.jsonl" ]; then
    local event_stats
    # fromjson? per line: one truncated health line (a crash mid-append) must
    # not discard the events that DID parse and turn a real failure into a
    # false "unwired".
    event_stats=$(jq -R -s -r '
      split("\n") | map(fromjson? // empty)
      | map(select(.event == "metrics_publish")) as $e
      | ($e | length) as $n
      | ($e | sort_by(.timestamp // "") | last // {}) as $last
      | (if $last.ok == true then "true"
         elif $last.ok == false then "false"
         else "unknown" end) as $last_ok
      | "\($n)\t\($last_ok)\t\($last.reason // "unknown")"
    ' "$tmp/publish-events.jsonl" 2> /dev/null || echo "")
    if [ -n "$event_stats" ]; then
      publish_events=$(printf '%s' "$event_stats" | cut -f1)
      publish_last_ok=$(printf '%s' "$event_stats" | cut -f2)
      publish_last_reason=$(printf '%s' "$event_stats" | cut -f3)
      [ -n "$publish_last_reason" ] || publish_last_reason=unknown
    fi
    case "$publish_events" in '' | *[!0-9]*) publish_events=0 ;; esac
  fi

  : > "$tmp/rows.jsonl"
  if [ -s "$tmp/raw.jsonl" ]; then
    jq -s -c --slurpfile m "$tmp/metrics-rows.json" '
      group_by(.issue)
      | map(
          (.[0].issue) as $iid
          | ([.[] | select(.iteration != null)] | length) as $runs
          | ([.[] | select(.model != null and .model != "") | .model] | unique) as $models
          | ([.[] | select(.role == "reviewer" or .role == "e2e")
              | select(.outcome != null) | .outcome] | unique) as $verdicts
          # The gate status the reviewer was given (health row `gate`): a
          # review that ran behind a deterministic gate is not the same
          # evidence as an ungated one, and the counts say which a window had.
          | ([.[] | select(.role == "reviewer")] | length) as $reviews
          | ([.[] | select(.role == "reviewer" and .gate == "pass")]
              | length) as $gated_reviews
          # `tonumber?` takes a number or a numeric string and drops the
          # "n/a" the health writer records for a value nobody reported.
          | ([.[] | select(has("tokens")) | (.tokens | tonumber? // empty)] | add) as $tokens
          | ([.[] | select(has("cost_usd")) | (.cost_usd | tonumber? // empty)] | add) as $cost
          | ((($m[0] // []) | map(select(.issue == $iid)) | last | .terminal) // "unknown") as $terminal
          | [
              (if $runs == 0 then "no_runs" else empty end),
              (if ($models | length) == 0 then "model_unavailable" else empty end),
              (if $tokens == null then "tokens_unavailable" else empty end),
              (if $cost == null then "cost_unavailable" else empty end),
              (if ($verdicts | length) == 0 and $runs > 0 then "verdict_missing" else empty end),
              (if $terminal == "unknown" then "terminal_unknown" else empty end)
            ] as $gaps
          | {
              issue: $iid,
              runs: $runs,
              iterations: ([.[] | select(.iteration != null) | .iteration] | max // 0),
              terminal: $terminal,
              models: $models,
              verdicts: $verdicts,
              outcomes: ([.[] | select(.outcome != null) | .outcome] | unique),
              setup_failures: ([.[] | select(.setup_fail != null and .setup_fail != "")] | length),
              # What the reviewer DECLARED violated (the verdict Violated
              # lessons line): only declared rows count, so an issue whose
              # reviewer never declared is unmeasured, not clean.
              violations: ([.[] | select(.role == "reviewer" and .violations_declared == true) | (.violated // [])[]] | unique),
              violations_declared: ([.[] | select(.role == "reviewer" and .violations_declared == true)] | length),
              tokens: $tokens,
              cost_usd: $cost,
              gaps: $gaps,
              first_ts: ([.[] | .timestamp // empty] | min),
              last_ts: ([.[] | .timestamp // empty] | max),
              reviews: $reviews,
              gated_reviews: $gated_reviews
            }
        )
      | sort_by(.last_ts // "")
      | .[]' "$tmp/raw.jsonl" > "$tmp/rows.jsonl" 2> /dev/null \
      || : > "$tmp/rows.jsonl"
  fi

  : > "$tmp/aggregates.json"
  if [ -s "$tmp/rows.jsonl" ]; then
    jq -s -c '
      {
        issues: length,
        terminals: (group_by(.terminal)
          | map({key: (.[0].terminal // "unknown"), value: length}) | from_entries),
        verdicts: (map(.verdicts[]) | group_by(.)
          | map({key: .[0], value: length}) | from_entries),
        escalations: (map(.outcomes[]) | unique
          | map(select(. as $o
              | ["PASS", "FAIL", "UNCERTAIN", "committed", "amended-in-flight", "merged"]
              | index($o) | not))
          | group_by(.) | map({key: .[0], value: length}) | from_entries),
        setup_failures: (map(.setup_failures) | add // 0),
        tokens: (map(.tokens) | add),
        cost_usd: (map(.cost_usd) | add),
        # The window-level version of what the per-row gaps say, because an
        # aggregate hides exactly this: `verdicts: {}` alone cannot tell "no
        # gate ever ran" from "no gate outcome was ever recorded".
        issues_with_verdicts: (map(select((.verdicts // []) | length > 0)) | length),
        rows_with_gaps: (map(select((.gaps // []) | length > 0)) | length),
        gap_counts: (map(.gaps // []) | add // [] | group_by(.)
                     | map({key: .[0], value: length}) | from_entries)
      }' "$tmp/rows.jsonl" > "$tmp/aggregates.json" 2> /dev/null \
      || : > "$tmp/aggregates.json"
  fi

  # ── Closed issues in the window (titles only) ────────────────────────
  # closed_window keeps the WHOLE window; closed_items is the bounded slice
  # the digest prints (#156): the coverage reconciliation needs the full
  # denominator — a ratio computed against a truncated one would report a gap
  # that is an artefact of the bound. closed_count is the UNBOUNDED in-window
  # count (#153): the blackout banner needs the true size of the window, not
  # the bounded slice.
  #
  # Labels stay in the projection so the coverage denominator can exclude the
  # loop's OWN bookkeeping issues (#175): a boucle:report / boucle:retro /
  # boucle:board issue is closed by the loop's machinery and no collector row
  # can exist for it (nothing was dispatched). Both forge payloads expose
  # labels — GitHub as objects, GitLab as bare strings — so normalise the two
  # forms before matching.
  #
  # The same labels separate the closes the loop never finished (#376). An
  # issue with no boucle label was never the loop's — interactive-mode work, or
  # a manual close — and an issue still carrying an in-flight label was closed
  # before its terminal transition. Neither can have a row, by construction.
  local closed_block="" closed_items="[]" closed_window="[]" closed_count=0
  local closed_json
  closed_json=$(forge_issue_list_all closed 2> /dev/null || echo "[]")
  closed_window=$(printf '%s' "$closed_json" | jq -c --arg since "$since" '
    [.[] | select((.pull_request // null) == null)
     | {iid: ((.iid // .number) | tostring),
        title: (.title // ""),
        closed: (.closed_at // ""),
        labels: ((.labels // [])
                 | map(if type == "string" then . else (.name // "") end))}
     | select(.closed >= $since)
     | . + {bookkeeping: (([.labels[]
                            | select(. == "boucle:report"
                                     or . == "boucle:retro"
                                     or . == "boucle:board")]
                           | length) > 0),
            # The loop finished it: it reached a terminal state, where the
            # terminal publish hook runs. done and human are the only two.
            delivered: (([.labels[]
                           | select(. == "boucle:done" or . == "boucle:human")]
                          | length) > 0),
            # The loop never owned it: no boucle label at close.
            unowned: (([.labels[] | select(startswith("boucle:"))] | length) == 0)}]
    | sort_by(.closed) | reverse' 2> /dev/null || echo "[]")
  closed_items=$(printf '%s' "$closed_window" | jq -c --argjson max "$_RETRO_MAX_CLOSED" '.[0:$max]' 2> /dev/null || echo "[]")
  closed_count=$(printf '%s' "$closed_json" | jq -r --arg since "$since" '
    [.[] | select((.pull_request // null) == null) | select((.closed_at // "") >= $since)] | length' \
    2> /dev/null || echo 0)
  case "$closed_count" in '' | *[!0-9]*) closed_count=0 ;; esac

  # Delivery vs the rest (#175, #376): the coverage denominator is DELIVERY
  # only — an issue the loop brought to a terminal state. Every other close can
  # have no row by construction, so counting it reported a gap where nothing was
  # lost: a bookkeeping issue pinned a blackout-report-only window at 0/1
  # forever and hid the recovery; a close outside the loop read, window after
  # window, as a coverage collapse the retro then filed upstream.
  local delivery_ids bookkeeping_ids unowned_ids inflight_ids
  local delivery_count bookkeeping_count unowned_count inflight_count
  delivery_ids=$(printf '%s' "$closed_window" | jq -c '[.[] | select(.bookkeeping != true and .delivered == true) | .iid]' 2> /dev/null || echo "[]")
  bookkeeping_ids=$(printf '%s' "$closed_window" | jq -c '[.[] | select(.bookkeeping == true) | .iid]' 2> /dev/null || echo "[]")
  unowned_ids=$(printf '%s' "$closed_window" | jq -c '[.[] | select(.bookkeeping != true and .unowned == true) | .iid]' 2> /dev/null || echo "[]")
  inflight_ids=$(printf '%s' "$closed_window" | jq -c '[.[] | select(.bookkeeping != true and .unowned != true and .delivered != true) | .iid]' 2> /dev/null || echo "[]")
  delivery_count=$(printf '%s' "$delivery_ids" | jq -r 'length' 2> /dev/null || echo 0)
  bookkeeping_count=$(printf '%s' "$bookkeeping_ids" | jq -r 'length' 2> /dev/null || echo 0)
  unowned_count=$(printf '%s' "$unowned_ids" | jq -r 'length' 2> /dev/null || echo 0)
  inflight_count=$(printf '%s' "$inflight_ids" | jq -r 'length' 2> /dev/null || echo 0)
  case "$delivery_count" in '' | *[!0-9]*) delivery_count=0 ;; esac
  case "$bookkeeping_count" in '' | *[!0-9]*) bookkeeping_count=0 ;; esac
  case "$unowned_count" in '' | *[!0-9]*) unowned_count=0 ;; esac
  case "$inflight_count" in '' | *[!0-9]*) inflight_count=0 ;; esac

  # ── Anonymise consumer IIDs (S3) ─────────────────────────────────────
  # Renumber #1..#N in order of first appearance (per-issue rows
  # oldest→newest, then closed issues newest→oldest). Deterministic, and the
  # digest can no longer claim an anonymisation it does not perform.
  local map_tsv map_json
  map_tsv=$(
    {
      jq -r '.issue // empty' "$tmp/rows.jsonl" 2> /dev/null || true
      printf '%s' "$closed_window" | jq -r '.[].iid // empty' 2> /dev/null || true
    } | _retro_renumber_map
  )
  map_json=$(printf '%s' "$map_tsv" | jq -Rn '[inputs | split("\t")] | map({key: .[0], value: .[1]}) | from_entries' 2> /dev/null || echo "{}")
  # ── Metrics coverage reconciliation ──────────────────────────────────
  # Coverage is the digest's own blind spot, quantified instead of inferred.
  # The denominator is DELIVERY issues only (#175): closed issues whose labels
  # carry none of boucle:report / boucle:retro / boucle:board. Those labels
  # mark the loop's own bookkeeping — a retro report is closed by the retro
  # itself and nothing was ever dispatched for it, so a collector row cannot
  # exist by construction; counting it pinned a blackout-report-only window at
  # 0/1 forever. Bookkeeping is reported on its own line.
  #
  # A row is USABLE only when it carries run facts (#251/#253): the coverage
  # row a terminal transition writes without a health log (coverage: no-data)
  # AND a present-but-degenerate "shell" row (runs == 0, or a no_runs
  # telemetry gap) are both the gap, not a measurement. A shell row used to
  # read healthier than a missing one; it is now its own counter, never
  # covered.
  local coverage_line="" bookkeeping_line="" coverage_warning_line=""
  local coverage_out
  # Parse per line with `fromjson?` like the counts above: one truncated/corrupt
  # line (the real engine branch carries a stray non-JSON line) MUST NOT turn
  # the whole reconciliation into "unavailable". `--slurpfile` requires every
  # line to parse, so write an already-tolerant array and slurp THAT.
  #
  # The array goes through a file, never through an argument. The whole metrics
  # log — thousands of heartbeat rows on a real consumer — handed over as one
  # `--argjson` exceeds what the kernel allows a single argument to carry; the
  # exec then fails, the call is fail-open, and every real window read
  # `metrics_coverage: unavailable` while byte-sized test fixtures stayed green
  # (#376).
  coverage_out=$(jq -n -r \
    --arg since "$since" \
    --arg fetched "$metrics_fetch" \
    --argjson map "$map_json" \
    --argjson named_max "$_RETRO_MAX_MISSING_IDS" \
    --argjson delivery "$delivery_ids" \
    --slurpfile rows "$tmp/metrics-rows.json" '
    # Issue rows only: a heartbeat has no issue and is not coverage of one.
    ($rows[0]
        | map(select(.issue != null and .issue != ""))
        | map(select((.timestamp // "") >= $since))) as $window
    # A usable row carries run facts: not a coverage:no-data row, and not a
    # shell row (explicit runs == 0 or a no_runs gap). A row predating the
    # run-fact fields has neither marker and stays usable: the shell class is
    # an EXPLICIT absence of runs, not an old schema.
    | ($window
       | map(select(((.telemetry_gap // []) | index("no_health_data")) == null))
       | map(select(((.telemetry_gap // []) | index("no_runs")) == null))
       | map(select(.runs != 0))
       | map(.issue | tostring)) as $usable
    | ($window | map(select(((.telemetry_gap // []) | index("no_health_data")) != null))
       | length) as $nodata
    | ($window
       | map(select(((.telemetry_gap // []) | index("no_health_data")) == null))
       | map(select((((.telemetry_gap // []) | index("no_runs")) != null) or (.runs == 0)))
       | map(.issue | tostring)) as $shell_issues
    # Dedupe WITHOUT `unique`, which sorts: the closed list is newest-first and
    # the named gaps must keep that order, or the reader has to re-sort them to
    # find the recent ones.
    | (reduce $delivery[] as $i ([]; if index($i) then . else . + [$i] end)) as $d
    | ($d | map(select(. as $i | ($usable | index($i)) != null))) as $covered
    | ($d | map(select(. as $i | ($usable | index($i)) == null))) as $missing
    | ($missing | map(select(. as $i | ($shell_issues | index($i)) != null)) | length) as $shell_missing
    # Only RENUMBERED ids are ever printed: an unmapped integer is a consumer
    # IID and the digest must never carry one (S3).
    | ($missing | map($map[.]) | map(select(. != null))) as $named
    | (($named[0:$named_max] | join(" "))
       + (if ($missing | length) > $named_max
          then " (+\(($missing | length) - $named_max) more)" else "" end)) as $named_str
    | [
        ("metrics_coverage: \($covered | length)/\($d | length)"
         + " (usable metrics rows / delivery issues in the window; without a row: "
         + (if ($missing | length) == 0 then "none"
            elif ($named | length) == 0 then "\($missing | length) (unmapped, omitted)"
            else $named_str end)
         + (if $nodata > 0 then "; coverage rows: \($nodata)" else "" end)
         + (if ($shell_issues | length) > 0 then "; shell rows: \($shell_issues | length) (not counted)" else "" end)
         + (if $fetched == "yes" then ")" else "; metrics branch NOT fetched)" end)),
        # A PARTIAL collapse (1/6, 2/100) used to be silent: the banner only
        # fired on zero rows (#224). This line names how many DELIVERIES lack a
        # usable row. It deliberately does NOT reuse the `WARNING: metrics`
        # prefix and never says "blackout": that prefix/word is the exclusive
        # signal of the total-blackout banner, so a grep for either can never
        # false-positive on a partial window (LOOP.md invariant).
        (if (($d | length) > 0) and (($missing | length) > 0)
         then ("coverage_warning: \($missing | length) of \($d | length) delivery issue(s) lack a usable metrics row: "
               + (if ($named | length) == 0 then "\($missing | length) (unmapped, omitted)"
                  else $named_str end)
               + (if $shell_missing > 0
                  then "; \($shell_missing) shell row(s) present but not counted"
                  else "" end))
         else "" end)
      ] | @tsv' \
    2> /dev/null || echo "")
  if [ -n "$coverage_out" ]; then
    coverage_line=$(printf '%s' "$coverage_out" | cut -f1)
    coverage_warning_line=$(printf '%s' "$coverage_out" | cut -f2)
  fi
  bookkeeping_line="bookkeeping: $bookkeeping_count of $closed_count closed issue(s) excluded from coverage (boucle:report, boucle:retro, boucle:board)."
  # The other closes the denominator leaves out, and why (#376). The unowned
  # count is always printed: an absent line cannot be told from a window that
  # was never examined. A close before a terminal state is exceptional, so its
  # line appears only when there is one.
  local unowned_line="" inflight_line=""
  unowned_line="unowned: $unowned_count of $closed_count closed issue(s) never carried a boucle label — closed outside the loop (interactive-mode work, or a manual close). The loop never ran them, so no metrics row is expected: this is not a coverage gap."
  if [ "$inflight_count" -gt 0 ]; then
    inflight_line="in-flight: $inflight_count of $closed_count closed issue(s) were closed before a loop terminal state (a non-terminal boucle label at close). The loop never finished them, so no metrics row is expected: this is not a coverage gap."
  fi
  if [ -z "$coverage_line" ]; then
    coverage_line="metrics_coverage: unavailable (the reconciliation could not be computed — treat EVERY number below as an undercount)"
    coverage_warning_line=""
  fi

  : > "$tmp/rows.out.jsonl"
  if [ -s "$tmp/rows.jsonl" ]; then
    jq -c --argjson map "$map_json" '.issue = ($map[.issue] // .issue)' \
      "$tmp/rows.jsonl" > "$tmp/rows.out.jsonl" 2> /dev/null \
      || cp "$tmp/rows.jsonl" "$tmp/rows.out.jsonl" 2> /dev/null || true
  fi
  # A close that is not a delivery says so on its line, so the reader does not
  # have to reconcile the closed list against the coverage line by hand.
  closed_block=$(printf '%s' "$closed_items" | jq -r --argjson map "$map_json" \
    '.[] | "- \($map[.iid] // "#\(.iid)") \(.title)"
           + (if (.bookkeeping == true) then ""
              elif (.unowned == true) then " — closed outside the loop"
              elif (.delivered != true) then " — closed before a loop terminal state"
              else "" end)' 2> /dev/null || echo "")

  # ── Recent lesson titles ──────────────────────────────────────────────
  local lessons_block="" lessons_file=""
  local f
  for f in "${BOUCLE_WORKSPACE:-.}/LESSONS.yml" "${BOUCLE_HOME:-}/LESSONS.yml"; do
    if [ -f "$f" ]; then
      lessons_file="$f"
      break
    fi
  done
  if [ -n "$lessons_file" ]; then
    lessons_block=$(awk '
      /^[0-9]+:/ { num = $0; sub(/:.*/, "", num) }
      /^  title:/ { sub(/^  title:[[:space:]]*/, ""); print num ": " $0 }
    ' "$lessons_file" 2> /dev/null | tail -n "$_RETRO_MAX_LESSONS" || echo "")
  fi

  # ── Lessons declared violated by reviewers ───────────────────────────
  # The reviewer verdict names the lessons the work violated (#390). Count,
  # per lesson id, the issues whose reviewer declared it — most issues first —
  # and resolve each title from the file its prefix names (e<N> engine,
  # l<N> this repository's own file). The per-issue rows are already
  # renumbered (S3): only the lesson ids are consumer-agnostic facts here.
  local violations_block="" violations_tsv=""
  if [ -s "$tmp/rows.out.jsonl" ]; then
    violations_tsv=$(jq -s -r '
      [.[] | (.violations // [])[]] | group_by(.)
      | map({id: .[0], n: length})
      | sort_by([-.n, .id])
      | .[] | "\(.id)\t\(.n)"' "$tmp/rows.out.jsonl" 2> /dev/null || echo "")
  fi
  if [ -n "$violations_tsv" ]; then
    local vid vn vtitle vsep=""
    while IFS=$'\t' read -r vid vn; do
      [ -n "$vid" ] || continue
      vtitle=$(_retro_lesson_title "$vid")
      violations_block+="${vsep}- $vid — $vn issues — ${vtitle:-$vid}"
      vsep=$'\n'
    done <<< "$violations_tsv"
  fi

  # ── Open upstream proposals (enrichment candidates) ──────────────────
  local upstream_block=""
  if retro_upstream_ready; then
    local upstream_token
    upstream_token=$(retro_upstream_token 2> /dev/null || echo "")
    upstream_block=$(forge_issue_list_in \
      "${BOUCLE_UPSTREAM_REPO:-ankaboot-source/boucle}" "$upstream_token" \
      "boucle:report" 2> /dev/null || echo "")
  fi

  # ── Assemble + scrub ──────────────────────────────────────────────────
  # A blackout is `delivery issues in the window` with `0 metrics rows in the
  # same window`. Bookkeeping-only windows stay silent: the retro's own report
  # issues have no row by construction, so they are NOT evidence the collector
  # is blind (#175). Genuinely inactive consumers stay silent too: both sides
  # zero is not a blackout, it is a quiet window.
  local blackout=no
  if [ "$delivery_count" -gt 0 ] && [ "$metrics_window_rows" -eq 0 ]; then
    blackout=yes
  fi
  # Classify once: the banner and the machine marker MUST agree, and the class
  # decides whether the stage escalates or only watches.
  local blackout_cause="" publish_hook_defined
  if [ "$blackout" = yes ]; then
    publish_hook_defined=$(_retro_publish_hook_defined)
    blackout_cause=$(_retro_blackout_cause "$publish_events" "$publish_last_ok" \
      "$publish_last_reason" "$metrics_fetch" "$metrics_rows" \
      "$metrics_window_heartbeats" "$publish_hook_defined" "$prev_blackout")
  fi
  # Machine-readable escalation for the blackouts prose cannot fix. Four
  # values, because they have different fixes and conflating them sends the
  # human to the wrong place:
  #   never-populated  the branch was read and holds no issue row: the terminal
  #                    publish hook has never run (or never landed).
  #   unreachable      the branch could not be read at all: credentials,
  #                    remote or branch missing.
  #   wired-mid-window the hook landed after every terminal transition in this
  #                    window: NOT an escalation. The stage watches for one
  #                    more window instead of re-paging a human for a defect
  #                    that is already fixed in code.
  #   wired-failing    the previous window was wired-mid-window and this one is
  #                    again row-less: the grace period is over, escalate.
  # A deliberate opt-out escalates NOTHING — the blackout is the operator's
  # documented choice, not a defect (the digest still reports it).
  local blackout_marker=""
  if [ "$blackout" = yes ] && boucle_metrics_enabled; then
    if [ "$metrics_fetch" != yes ]; then
      blackout_marker="unreachable"
    elif [ "$metrics_rows" -eq 0 ]; then
      case "$blackout_cause" in
        wired-mid-window*) blackout_marker="wired-mid-window" ;;
        wired-failing*) blackout_marker="wired-failing" ;;
        *) blackout_marker="never-populated" ;;
      esac
    fi
  fi
  # Published to the caller in the PARENT shell (this function is called
  # directly, not in a subshell) and printed to stdout: a signal that lives
  # only in a file the agent reads is not a signal any CI step can act on.
  _RETRO_METRICS_BLACKOUT="$blackout_marker"
  [ -z "$blackout_marker" ] || echo "metrics_blackout=$blackout_marker"
  local digest_rows fetch_label last_label last_issue_label list_label
  digest_rows=$(wc -l < "$tmp/rows.out.jsonl" 2> /dev/null | tr -d ' ')
  case "$digest_rows" in '' | *[!0-9]*) digest_rows=0 ;; esac
  case "$metrics_fetch" in
    yes)
      if [ "$metrics_rows" -gt 0 ]; then
        # Distinguish "fetched with rows" from "fetched, 0 rows": the first is
        # normal, the second needs the blackout-cause diagnosis below — it is
        # NOT necessarily "unwired" any more.
        fetch_label="fetched: yes"
      else
        fetch_label="fetched: yes, 0 issue rows on the branch"
      fi
      ;;
    *)
      fetch_label="fetch failed — $BOUCLE_METRICS_BRANCH unavailable (branch, credential or remote missing)"
      ;;
  esac
  last_label="${metrics_last_ts:-never}"
  last_issue_label="${metrics_last_issue_ts:-never}"
  case "$issue_list_source" in
    metrics)
      list_label="metrics window ($issue_list_matched id(s) matched, bound $_RETRO_MAX_ISSUES)"
      ;;
    raw)
      if [ "$issue_list_fallback" = raw-scan ]; then
        list_label="raw file names — fallback raw-scan (window query $issue_list_query, 0 id(s); $issue_list_selected file(s) scanned)"
      else
        list_label="raw file names — fallback raw-scan-empty (window query $issue_list_query, 0 id(s); raw scan empty)"
      fi
      ;;
    *)
      list_label="none (window query $issue_list_query; no issue id to fetch)"
      ;;
  esac
  # The digest's own cross-check (#399): the summary backing a window with
  # measurement rows and a per-issue fetch that read zero is a contradiction,
  # not a quiet window. Flag it in the line and machine-readably on stdout, so
  # CI sees a degraded digest instead of a contradictory one.
  local issue_rows_inconsistent=no digest_reason="" digest_marker="" inconsistency_note=""
  if [ "$digest_rows" -eq 0 ] && [ "$metrics_window_measurements" -gt 0 ]; then
    issue_rows_inconsistent=yes
    digest_reason="empty-backed-fetch"
  else
    case "$issue_fetch_reason" in
      query-miss | query-error | bound | raw-missing | raw-empty | raw-unusable | partial)
        digest_reason="$issue_fetch_reason"
        ;;
      *)
        if [ "$issue_list_fallback" != none ] \
          && { [ "$issue_list_query" = error ] || [ "$metrics_window_rows" -gt 0 ]; }; then
          digest_reason="list-fallback"
        fi
        ;;
    esac
  fi
  if [ -n "$digest_reason" ]; then
    digest_marker="degraded reason=$digest_reason fetch=$issue_fetch_reason fallback=$issue_list_fallback"
    if [ "$issue_rows_inconsistent" = yes ]; then
      inconsistency_note=" — INCONSISTENT: $metrics_window_measurements measurement row(s) in this window back a per-issue fetch that read 0 ($issue_fetch_reason); the row detail is unavailable, never absent"
    else
      inconsistency_note=" — DEGRADED: the per-issue fetch is incomplete (fetch: $issue_fetch_reason; list: $issue_list_fallback); treat the per-issue rows as an undercount, not an absence"
    fi
  fi
  _RETRO_METRICS_DIGEST="$digest_marker"
  [ -z "$digest_marker" ] || echo "metrics_digest=$digest_marker"
  {
    echo "# Retro window digest"
    echo
    echo "Window: $since → $until"
    echo "Data source: $BOUCLE_METRICS_BRANCH ($fetch_label; metrics rows: $metrics_window_rows in window, $metrics_rows on branch; measurements: $metrics_window_measurements in window; heartbeats: $metrics_heartbeats on branch; issue rows: $digest_rows read ($issue_list_matched id(s) matched, bound $_RETRO_MAX_ISSUES); per-issue files: $raw_issues_read read of $issue_list_selected selected ($raw_issues_missing missing, $raw_issues_empty empty; $raw_issues_expected required); fetch: $issue_fetch_reason; list: $list_label; last metrics row: $last_label; last issue row: $last_issue_label)$inconsistency_note"
    echo "$coverage_line"
    echo "$bookkeeping_line"
    echo "$unowned_line"
    if [ -n "$inflight_line" ]; then
      echo "$inflight_line"
    fi
    if [ "$blackout" = yes ]; then
      echo "WARNING: metrics blackout — 0 metrics rows for $delivery_count closed issue(s) in window; the retro evidence layer is missing: ${blackout_cause}."
    fi
    # Partial coverage gets its own line, never the banner's prefix (see the
    # jq comment above). A total blackout already prints the louder banner, so
    # the partial line is suppressed there to avoid saying the same thing twice.
    if [ "$blackout" != yes ] && [ -n "$coverage_warning_line" ]; then
      echo "$coverage_warning_line"
    fi
    echo "Anonymisation: every consumer identifier is ALREADY replaced by retro_scrub — [consumer], [host], [user], [email], boucle/N-. Do not try to de-anonymise; the generics are the data."
    echo
    echo "## Per-issue rows (oldest → newest)"
    if [ -s "$tmp/rows.jsonl" ]; then
      cat "$tmp/rows.out.jsonl"
    elif [ "$issue_rows_inconsistent" = yes ]; then
      echo "(none — the metrics summary carries $metrics_window_measurements measurement row(s) in this window, but the per-issue fetch read zero ($issue_fetch_reason); the INCONSISTENT data-source line above is the finding — the detail is unavailable, not absent)"
    elif [ "$blackout" = yes ]; then
      echo "(none — metrics blackout: no metrics rows for this window; the WARNING above is the finding)"
    else
      echo "(none — no metrics data in this window)"
    fi
    echo
    echo "## Window aggregates"
    if [ -s "$tmp/aggregates.json" ]; then
      cat "$tmp/aggregates.json"
    else
      echo "{}"
    fi
    echo
    echo "## Closed issues in the window (titles only)"
    if [ -n "$closed_block" ]; then
      echo "$closed_block"
    else
      echo "(none)"
    fi
    echo
    echo "## Recent lesson titles (last $_RETRO_MAX_LESSONS)"
    if [ -n "$lessons_block" ]; then
      echo "$lessons_block"
    else
      echo "(none)"
    fi
    echo
    echo "## Lessons carried and violated (reviewer-declared)"
    if [ -n "$violations_block" ]; then
      echo "$violations_block"
    else
      echo "(none)"
    fi
    echo
    echo "## Open upstream proposals (boucle:report — enrich these instead of duplicating)"
    if [ -n "$upstream_block" ]; then
      echo "$upstream_block"
    else
      echo "(none)"
    fi
    echo
    echo "## Legend"
    echo "- terminal: done | human (from the metrics row); unknown when no metrics row exists."
    echo "- verdicts: reviewer/e2e outcomes. escalations: the non-verdict outcome signals (build-fail, no-changes, not-mergeable, ...)."
    echo "- gaps (per row): what that row could NOT measure — no_runs, model_unavailable, tokens_unavailable, cost_unavailable, verdict_missing, terminal_unknown. An empty verdicts array with runs > 0 IS a gap: the gates either did not run or their outcome was lost, and neither is a pass."
    echo "- metrics_coverage: usable metrics rows / delivery issues in the window. A delivery is an issue the loop brought to a terminal state (boucle:done or boucle:human at close). Bookkeeping issues (closed issues labelled boucle:report, boucle:retro or boucle:board) are excluded from the denominator and counted on the bookkeeping line, as are the closes the unowned and in-flight lines count. A row is usable only when it carries run facts: a coverage row (coverage: no-data) and a shell row (runs = 0) are the gap, never a measurement. A delivery with no usable row is delivery this digest cannot see at all — report the gap, never read the absence as a zero."
    echo "- unowned / in-flight: closed issues that are not deliveries. unowned: the issue never carried a boucle label — interactive-mode (harness) work, or a manual close; the loop never ran it. in-flight: the issue was closed before a loop terminal state; the loop never finished it. Neither can have a metrics row, so neither is missing evidence: do not report them as a coverage, row or telemetry gap, and do not propose one upstream."
    echo "- coverage_warning: when some delivery issues lack a usable row, this line names how many (with their per-window renumbered ids) and how many of those are shell rows. It is the partial-coverage finding; the total-evidence banner is the only line carrying the machine banner prefix."
    echo "- tokens / cost_usd: null when no run reported a number — never a fake zero; gaps names which fields are missing and why."
    echo "- issue numbers are renumbered per window (#1..#N in order of first appearance); branch prefixes are anonymized by the scrub."
    echo "- data source: metrics rows are the collector's per-ISSUE rows in the window; on branch = all of them. measurements = issue rows that carry run facts (coverage and shell rows excluded). heartbeats are liveness rows with no issue data — they prove the push path works and never count as evidence. The last metrics row is the newest row of any kind; the last issue row is the newest measurement. A line beginning 'WARNING: metrics' means the window has delivery issues but no metrics evidence — cite it verbatim; never read the empty aggregates as 'no activity'. When the evidence layer is missing, the stage ALSO emits a machine-readable classification on stdout; that is the signal CI acts on, not this file. \`wired-mid-window\` is a grace state — the hook landed after this window's terminals — so the stage watches the next window instead of failing; every other class escalates."
    echo "- data source fetch: 'issue rows: N read' is the per-issue rows the bounded fetch assembled — never the summary rows; 'M id(s) matched' is what the window query saw before the bound, so N=0 with M>0 (or with measurements in the window) is a contradiction, not an empty window. 'per-issue files: X read of Y selected (Z missing, W empty; E required)' is the fetch itself; E counts the selected issues that MUST have a raw file (in-window measurements), so a coverage-only window reads no-measurement, never raw-missing. fetch names why it read zero or partial: no-measurement (coverage/shell only), source-unavailable, empty-window, query-miss, query-error, bound, raw-missing, raw-empty, raw-unusable, partial. list names the issue-id source; fallback raw-scan / raw-scan-empty means the window query produced no id and the raw file-name scan was used — that fallback is never silent. A degraded digest says INCONSISTENT in the data-source line and the stage prints a machine-readable \`metrics_digest=degraded reason=… fetch=… fallback=…\` on stdout: the per-issue detail is unavailable, never absent, so do not read it as 'no activity' and do not propose a collector defect from it alone."
  } | retro_scrub > "$out" 2> /dev/null || return 1
  [ -s "$out" ] || return 1

  rm -rf "$tmp"
  return 0
}

# ── Summary parsing + bookkeeping ─────────────────────────────────────────

# _retro_summary_values <agent-log> <key>
#
# Read the pinned machine-readable tail the agent printed:
#   [boucle:retro] summary: created=<iid> enriched=<iid> report=<iid> implementable=<iid|none>
# `created=`/`enriched=` may repeat; values come back comma-separated. Uses
# the LAST summary line (a step-exhausted agent may have printed several).
_retro_summary_values() {
  local log="$1" key="$2"
  [ -f "$log" ] || return 0
  grep -E '^\[boucle:retro\] summary:' "$log" 2> /dev/null | tail -n 1 \
    | grep -oE "${key}=[^ ]+" 2> /dev/null | cut -d= -f2- \
    | sort -u | paste -sd, - 2> /dev/null || true
}

# _retro_count_values <csv>
# Count non-"none" values in a comma-separated list. `grep -c` prints 0 AND
# exits 1 when nothing matches, so `|| echo 0` would append a SECOND zero and
# the captured value becomes "0\n0" — which jq --argjson then refuses.
_retro_count_values() {
  case "${1:-}" in
    '' | none) echo 0 ;;
    *)
      local n
      n=$(printf '%s' "$1" | tr ',' '\n' | grep -c . 2> /dev/null || true)
      case "$n" in '' | *[!0-9]*) n=0 ;; esac
      echo "$n"
      ;;
  esac
}

# _retro_record <since> <report> <created> <enriched> <implementable> \
#               [dry-run] [blackout-class]
# Append the run record to retros.jsonl on the metrics branch. This log is
# the trigger's only state; a failure is logged and swallowed.
_retro_record() {
  local since="$1" report="$2" created="$3" enriched="$4" implementable="$5" dry="${6:-no}"
  local blackout="${7:-}"
  local created_n enriched_n
  created_n=$(_retro_count_values "$created")
  enriched_n=$(_retro_count_values "$enriched")
  local line
  line=$(jq -nc \
    --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg window "$since" \
    --arg report "$report" \
    --arg implementable "$implementable" \
    --arg dry "$dry" \
    --arg blackout "$blackout" \
    --argjson created "$created_n" \
    --argjson enriched "$enriched_n" \
    '{schema: 1, timestamp: $ts, window: $window, created: $created,
      enriched: $enriched, report: $report, implementable: $implementable,
      dry_run: ($dry == "yes"),
      blackout: (if $blackout == "" then null else $blackout end)}' \
    2> /dev/null) || return 1
  if retro_record_run "$line"; then
    echo "[retro] recorded the run on $BOUCLE_METRICS_BRANCH:$BOUCLE_RETRO_FILE"
  else
    echo "[retro] WARN: could not record the run — the next retro may repeat this window" >&2
  fi
  return 0
}

# _retro_close_previous_reports <keep-iid>
# Anti-accumulation: the local report issue is one per run, so the new run
# closes the previous ones. The report just created (from the summary) is
# kept; without one, the newest by created_at is.
_retro_close_previous_reports() {
  local keep="${1:-}"
  local list
  list=$(forge_issue_list_by_label "boucle:retro" all 2> /dev/null || echo "[]")
  [ -n "$list" ] || return 0
  local newest
  newest=$(printf '%s' "$list" | jq -r 'sort_by(.created_at // "") | reverse | .[0] | (.iid // .number // empty)' 2> /dev/null || echo "")
  case "$keep" in '' | none) ;; *) newest="$keep" ;; esac
  [ -n "$newest" ] || return 0

  local iid
  printf '%s' "$list" | jq -r --arg keep "$newest" '
    .[] | select((.state // "opened") != "closed")
    | (.iid // .number | tostring) | select(. != $keep) | .' 2> /dev/null \
    | while IFS= read -r iid; do
      [ -n "$iid" ] || continue
      if forge_issue_close "$iid" 2> /dev/null; then
        echo "[retro] closed previous report #$iid"
      fi
    done
  return 0
}

# ── T2: bounded contribution chain ────────────────────────────────────────

# _retro_slugify <text>
_retro_slugify() {
  local slug
  slug=$(printf '%s' "${1:-proposal}" \
    | tr '[:upper:]' '[:lower:]' \
    | sed 's/[^a-z0-9]\+/-/g; s/^-//; s/-$//' 2> /dev/null \
    | cut -c1-40)
  [ -n "$slug" ] || slug="proposal"
  printf '%s\n' "$slug"
}

# _retro_prepare_workspace <repo> <token> <slug>
#
# Clone the upstream shallowly into .boucle-state/retro-workspace/, wire the
# PUSH credential (extraheader in the clone's local config — the token never
# enters the remote URL, so it cannot leak through `git remote -v` or the
# agent transcript), create the retro/<slug> branch and print the path.
_retro_prepare_workspace() {
  local repo="$1" token="$2" slug="$3"
  local ws="${BOUCLE_WORKSPACE:-.}/.boucle-state/retro-workspace"
  rm -rf "$ws" 2> /dev/null || true
  mkdir -p "$(dirname "$ws")" 2> /dev/null || true
  if ! git clone -q --depth 1 "https://github.com/${repo}.git" "$ws" 2> /dev/null; then
    return 1
  fi
  local b64
  b64=$(printf 'x-access-token:%s' "$token" | base64 2> /dev/null | tr -d '\n')
  [ -n "$b64" ] && git -C "$ws" config --local "http.https://github.com/.extraheader" \
    "Authorization: Basic $b64" 2> /dev/null || true
  git -C "$ws" config user.name "${BOUCLE_BOT_NAME:-boucle}" 2> /dev/null || true
  git -C "$ws" config user.email "${BOUCLE_BOT_EMAIL:-boucle@localhost}" 2> /dev/null || true
  git -C "$ws" checkout -q -b "retro/${slug}" 2> /dev/null || return 1
  # NOTE: _RETRO_T2_WORKSPACE is set by the CALLER from the captured output —
  # an assignment here dies in the command substitution's subshell.
  printf '%s\n' "$ws"
}

# _retro_t2_cleanup — remove the T2 workspace on exit.
_retro_t2_cleanup() {
  [ -n "${_RETRO_T2_WORKSPACE:-}" ] && rm -rf "$_RETRO_T2_WORKSPACE" 2> /dev/null || true
}

# _retro_t2_chain <upstream-iid>
#
# T2: implement the proposal as a bounded contributor. Never fatal — an
# upstream push/PR failure degrades to "issue + plan remains", which is the
# documented outcome for a token without write access.
_retro_t2_chain() {
  local iid="${1:-}"
  retro_contribute_enabled || return 0
  case "$iid" in '' | none) return 0 ;; esac

  local repo="${BOUCLE_UPSTREAM_REPO:-ankaboot-source/boucle}"
  local token
  token=$(retro_upstream_token 2> /dev/null || echo "")
  [ -n "$token" ] || {
    echo "[retro] T2 skipped: no upstream token" >&2
    return 0
  }

  local issue_json title body slug
  issue_json=$(_retro_upstream forge_issue_get_in "$repo" "$token" "$iid" 2> /dev/null || echo "")
  if [ -z "$issue_json" ]; then
    echo "[retro] WARN: could not read upstream issue #$iid — T2 skipped (issue+plan remains)" >&2
    return 0
  fi
  title=$(printf '%s' "$issue_json" | jq -r '.title // empty' 2> /dev/null || echo "")
  body=$(printf '%s' "$issue_json" | jq -r '.description // .body // empty' 2> /dev/null || echo "")
  slug=$(_retro_slugify "$title")

  local ws
  if ! ws=$(_retro_prepare_workspace "$repo" "$token" "$slug" 2> /dev/null); then
    echo "[retro] WARN: could not prepare the upstream workspace — T2 skipped (issue+plan remains)" >&2
    return 0
  fi
  # Set the cleanup target in the PARENT shell: the value printed by
  # _retro_prepare_workspace came through a command substitution, so an
  # assignment made inside that subshell never reaches the trap below.
  _RETRO_T2_WORKSPACE="$ws"
  trap '_retro_t2_cleanup' EXIT
  # A job timeout kills with TERM (45m); the trap must cover it so the
  # extraheader-bearing .git/config never outlives the run.
  trap '_retro_t2_cleanup; exit 143' TERM
  trap '_retro_t2_cleanup; exit 130' INT

  local base
  base=$(git -C "$ws" symbolic-ref --short refs/remotes/origin/HEAD 2> /dev/null | sed 's|^origin/||' || echo "")
  [ -n "$base" ] || base="${BOUCLE_DEFAULT_BRANCH:-main}"

  export BOUCLE_RETRO_WORKSPACE="$ws"
  export BOUCLE_RETRO_UPSTREAM_ISSUE="$iid"
  export BOUCLE_RETRO_BRANCH="retro/${slug}"
  local proposal
  proposal="Upstream issue: #$iid
Upstream clone: $ws
Branch: retro/$slug (already checked out)
PR base: $base

Proposal (already anonymised — keep it that way):
$(printf '%s' "$body" | retro_scrub)"
  export BOUCLE_RETRO_PROPOSAL="$proposal"

  echo "[retro] T2: implementing #$iid as retro/$slug (bounded contributor)"
  # bin/jc TRUNCATES the per-run agent log. Preserve the retro transcript
  # before the contributor run overwrites it — both must reach the artifacts.
  cp "$BOUCLE_WORKSPACE/.boucle-state/agent-output.log" \
    "$BOUCLE_WORKSPACE/.boucle-state/retro-agent-output.log" 2> /dev/null || true
  export BOUCLE_ROLE=retro-impl
  local rc=0
  "$BOUCLE_HOME/bin/jc" retro-impl || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "[retro] WARN: retro-impl exited $rc — T2 fail-open (the upstream issue+plan remains)" >&2
  fi
  return 0
}

# ── Doctor hook ───────────────────────────────────────────────────────────

# boucle_retro_doctor_chain
#
# The periodic trigger, called by the doctor after boucle_schedules_run. The
# stage re-checks the threshold under its resource group, so a stale decision
# here can never double-fire. The pseudo-iid "retro" rides the trigger
# variables: the retro job needs no BOUCLE_ISSUE, and a non-numeric value
# cannot collide with a real issue.
boucle_retro_doctor_chain() {
  # Absent or empty BOUCLE_ENABLED must NOT disable here: on GitHub the
  # workflow's env block does not export it (repo Variables only reach job
  # `if:` gates), so this hook runs with the engine's default-on state —
  # explicit non-true values are the operator's opt-out.
  case "${BOUCLE_ENABLED:-}" in true | "") ;; *) return 0 ;; esac
  retro_enabled || return 0
  retro_upstream_ready || return 0
  # #157: without a resolvable jcode LLM config the agent cannot start, the
  # run records nothing, and the next sweep would chain it again — a red job
  # every 10 minutes. One log line here; bin/doctor --audit carries the
  # operator-facing advisory.
  retro_llm_ready || {
    echo "  → retro LLM config missing — not chaining (bin/doctor --audit reports it)"
    return 0
  }
  retro_threshold_reached || return 0
  echo "  → retro due — chaining the retro stage"
  chain_to_role "retro" "retro"
}

# ── Stage ──────────────────────────────────────────────────────────────────

boucle_ci_retro() {
  # ── Guards ─────────────────────────────────────────────────────────────
  # BOUCLE_ENABLED absent/empty does NOT disable: on GitHub the env block
  # does not export it (repo Variables reach only the job `if:` gates), and
  # the CI-level gating already handles the disabled case. An explicit
  # non-true value is the operator's opt-out.
  case "${BOUCLE_ENABLED:-}" in
    true | "") ;;
    *)
      echo "[retro] BOUCLE_ENABLED='${BOUCLE_ENABLED}' — retro stage disabled" >&2
      exit 0
      ;;
  esac
  if ! retro_enabled; then
    echo "[retro] BOUCLE_RETRO_ENABLED=${BOUCLE_RETRO_ENABLED:-} — retro disabled" >&2
    exit 0
  fi
  if ! retro_upstream_ready; then
    # Enabled but no usable upstream token. Normal on a consumer that has not
    # decided to participate: skip cleanly, no WARN per sweep — the operator
    # advisory lives in bin/doctor --audit.
    echo "[retro] no upstream token — retro skipped (bin/doctor --audit reports it)" >&2
    exit 0
  fi
  if ! retro_llm_ready; then
    # #157: the agent cannot start without a jcode-resolvable LLM config.
    # Exit 0 (green job) BEFORE the window/digest work; the one operator
    # signal is the bin/doctor --audit advisory. A red exit here would repeat
    # every sweep because no run record is written to advance the cadence.
    echo "[retro] no jcode LLM config — retro skipped (bin/doctor --audit reports it)" >&2
    exit 0
  fi
  # Idempotence against the doctor's stale pre-check: the doctor may chain
  # this stage moments after a previous retro recorded its run. The
  # resource_group boucle-retro serializes the jobs; this re-check makes the
  # later one a no-op. BOUCLE_RETRO_FORCE is the operator escape hatch: a
  # manually dispatched job proceeds even before the window elapses. The
  # doctor NEVER reads FORCE, so it cannot make the periodic trigger fire.
  if retro_force; then
    echo "[retro] BOUCLE_RETRO_FORCE=true — threshold re-check skipped (operator-triggered run)" >&2
  elif ! retro_threshold_reached; then
    echo "[retro] threshold not reached — nothing to do" >&2
    exit 0
  fi

  local dry=no
  if retro_dry_run; then
    dry=yes
    echo "[retro] dry-run: analysis only, no writes"
  fi

  # ── Window ─────────────────────────────────────────────────────────────
  local last since
  last=$(retro_last_run_read 2> /dev/null || echo "")
  if [ -n "$last" ]; then
    since="$last"
  else
    since=$(date -u -d "$_RETRO_FIRST_WINDOW_DAYS days ago" +%Y-%m-%dT%H:%M:%SZ 2> /dev/null \
      || echo "1970-01-01T00:00:00Z")
  fi
  echo "[retro] window since=$since"

  # ── Digest ─────────────────────────────────────────────────────────────
  local digest_dir="$BOUCLE_WORKSPACE/.boucle-state/retro"
  mkdir -p "$digest_dir" 2> /dev/null || true
  local digest="$digest_dir/digest.md"
  if ! _retro_build_digest "$digest" "$since"; then
    echo "[retro] WARN: could not build the window digest — retro skipped, the loop is unaffected" >&2
    exit 0
  fi
  export BOUCLE_RETRO_DIGEST="$digest"
  # A blackout the digest can only describe is a blackout the next window
  # repeats: nothing fails, nothing escalates, and the evidence layer stays
  # missing. When _retro_build_digest found the branch empty (or unreachable)
  # with closed issues in the window, it printed `metrics_blackout=<cause>` and
  # set _RETRO_METRICS_BLACKOUT. Make it survive the job (GitHub run summary +
  # annotation) and turn the stage red at the end, after bookkeeping — the run
  # is still recorded, so the cadence advances and a human, not a loop, fixes
  # the collector. The agent still analyses the window: the digest is its input.
  #
  # `wired-mid-window` is the exception: the collector IS fixed in code, the
  # window's terminals simply predate the fix. Re-paging a human for an already
  # fixed defect wastes the runner and teaches them to ignore the alarm. Watch
  # instead; the run record carries the class, so the NEXT window with zero
  # rows escalates as wired-failing.
  case "${_RETRO_METRICS_BLACKOUT:-}" in
    "") ;;
    wired-mid-window)
      echo "[retro] watch: metrics_blackout=wired-mid-window — the terminal publish hook is defined at the synced engine tip but landed after every terminal transition in this window. The collector is fixed in code. The next window MUST carry issue rows, or this escalates to wired-failing; a quiet window does NOT reset the watch."
      ;;
    *)
      boucle_ci_warning "boucle retro: metrics_blackout=${_RETRO_METRICS_BLACKOUT} — the window has closed issues but the metrics branch carries no issue row. The retro evidence layer is missing: fix the collector (bin/doctor reports the wiring state) or set BOUCLE_METRICS_ENABLED=false to accept the blackout."
      if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
        {
          echo "### Metrics blackout: ${_RETRO_METRICS_BLACKOUT}"
          echo ""
          echo "The retro window has closed issues but the \`$BOUCLE_METRICS_BRANCH\` branch"
          echo "carries no issue row for it. The evidence layer is missing, so this"
          echo "digest cannot report delivery."
          echo ""
          echo "Fix the collector wiring (\`bin/doctor\` reports the branch state, the"
          echo "heartbeat count and the last-row age) or set"
          echo "\`BOUCLE_METRICS_ENABLED=false\` to accept the blackout deliberately."
        } >> "$GITHUB_STEP_SUMMARY" 2> /dev/null || true
      fi
      ;;
  esac
  # A degraded digest is NOT a blackout: the summary evidence exists, but the
  # per-issue detail the bounded fetch read does not match it (the window query
  # missed, the list fell back to the raw scan, or the selected raw files were
  # absent/empty). The digest says INCONSISTENT/DEGRADED in its data-source
  # line and prints `metrics_digest=...` beside it, so CI sees the degradation
  # without opening the agent's input file. Warning, never fatal: a deliberate
  # `BOUCLE_METRICS_SYNC=false` produces the same summary-only state, and a red
  # stage on a documented opt-out trains the operator to ignore the alarm.
  if [ -z "${_RETRO_METRICS_BLACKOUT:-}" ]; then
    case "${_RETRO_METRICS_DIGEST:-}" in
      "") ;;
      *)
        boucle_ci_warning "boucle retro: metrics_digest=${_RETRO_METRICS_DIGEST} — the window digest is degraded: the metrics summary and the per-issue rows disagree. The digest names the fetch reason and the list fallback; the retro still analyses the window. Fix the per-append sync (BOUCLE_METRICS_SYNC) or accept a summary-only digest."
        if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
          {
            echo "### Degraded retro digest"
            echo ""
            echo "\`metrics_digest=${_RETRO_METRICS_DIGEST}\`"
            echo ""
            echo "The metrics summary for this window and the per-issue rows the digest"
            echo "reads disagree. The data-source line says INCONSISTENT or DEGRADED and"
            echo "names the fetch reason and the list fallback: the per-issue detail is"
            echo "unavailable, not absent."
            echo ""
            echo "Fix the per-append sync (\`BOUCLE_METRICS_SYNC\`) or the collector, or"
            echo "accept a summary-only digest. This is a warning, not a blackout: the"
            echo "summary evidence is present and the retro still analyses the window."
          } >> "$GITHUB_STEP_SUMMARY" 2> /dev/null || true
        fi
        ;;
    esac
  fi
  export BOUCLE_ROLE=retro
  # The retro job carries no issue: clear any pseudo-iid the CI shim passed,
  # so the agent log lands at a deterministic path (bin/jc keys it on it).
  export BOUCLE_ISSUE=""
  local digest_size
  digest_size=$(wc -c < "$digest" 2> /dev/null || echo 0)
  echo "[retro] digest=$digest (${digest_size} bytes)"

  # ── Agent ───────────────────────────────────────────────────────────────
  if [ ! -x "$BOUCLE_HOME/bin/jc" ]; then
    echo "[retro] WARN: $BOUCLE_HOME/bin/jc not executable — retro skipped (fail-open)" >&2
    exit 0
  fi
  local rc=0
  "$BOUCLE_HOME/bin/jc" retro || rc=$?
  if [ "$rc" -ne 0 ]; then
    # bin/jc's own contract: 3 = silent failure, 4 = provider down. The stage
    # has no issue to escalate on; propagate so the job is red.
    echo "[retro] agent exited $rc (bin/jc silent-failure/provider contract) — bookkeeping skipped" >&2
    exit "$rc"
  fi

  # ── Summary tail ────────────────────────────────────────────────────────
  local agent_log="$BOUCLE_WORKSPACE/.boucle-state/agent-output.log"
  local created enriched report implementable
  created=$(_retro_summary_values "$agent_log" created)
  enriched=$(_retro_summary_values "$agent_log" enriched)
  report=$(_retro_summary_values "$agent_log" report | head -1)
  implementable=$(_retro_summary_values "$agent_log" implementable | head -1)

  # ── Bookkeeping (all fail-open) ──────────────────────────────────────────
  # The trigger state is recorded in BOTH modes. A dry run advances the
  # cadence deliberately (dry_run:true): its posts are no-ops, and without a
  # record the empty retros.jsonl would read as "first run" on every sweep,
  # so the doctor would chain a 30-step retro after each one. Only the
  # anti-accumulation close and T2 are skipped in dry-run.
  _retro_record "$since" "${report:-}" "$created" "$enriched" "${implementable:-}" \
    "$dry" "${_RETRO_METRICS_BLACKOUT:-}" || true
  if [ "$dry" = "yes" ]; then
    echo "[retro] dry-run: recorded the run (dry_run=true — the cadence advances; no post was made)"
    echo "[retro] dry-run: skip closing the previous report"
    echo "[retro] dry-run: skip T2 contribution"
  else
    _retro_close_previous_reports "${report:-}" || true
    case "$implementable" in
      '' | none)
        echo "[retro] no implementable proposal — T2 not applicable"
        ;;
      *)
        if retro_contribute_enabled; then
          _retro_t2_chain "$implementable" || true
        else
          echo "[retro] T2 disabled for this repo — issue+plan only"
        fi
        ;;
    esac
  fi

  echo "[retro] result: created=${created:-none} enriched=${enriched:-none} report=${report:-none} implementable=${implementable:-none}"
  case "${_RETRO_METRICS_BLACKOUT:-}" in
    "" | wired-mid-window) ;;
    *)
      echo "[retro] FAIL: metrics_blackout=${_RETRO_METRICS_BLACKOUT} — the retro evidence layer is missing. The run is recorded (the cadence advanced); a human MUST fix the collector or set BOUCLE_METRICS_ENABLED=false to accept the blackout. bin/doctor reports the wiring state." >&2
      exit 1
      ;;
  esac
  exit 0
}
