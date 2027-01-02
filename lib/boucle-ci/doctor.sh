#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2154,SC2250
# lib/boucle-ci/doctor.sh — doctor stage: scheduled health check and recovery.
#
# Runs on a schedule (every 10 min). Detects orphaned triages: issues with
# boucle:needs-info that have a human reply after the last triage comment.
# Re-triggers triage for them. Also detects stuck boucle:triage issues with
# no active pipeline (canceled before dispatch ran). Recovers stuck
# boucle:working / boucle:review, orphaned boucle:blocked, deferred
# boucle:todo, zombie issues (closed but still working/review), approved-MR
# recovery (boucle:human / boucle:approval), and the split-parent cascade.
#
# Extracted from the .gitlab-ci.yml doctor job (lines 4006-4632).

# doctor_human_reply_count <notes_json> <last_triage_note_id> [author]
#
# Count the notes that are GENUINE human replies after the last triage
# note. A note counts iff:
#   - its body does NOT carry the <!-- boucle:agent --> marker (issue #100:
#     marker-based classification, independent of the author account); and
#   - it is NOT a forge SYSTEM note (.system == true). Label, assignee and
#     state-change events are emitted as notes but carry no human intent —
#     counting them made every gated issue look "answered" on the next
#     staleness sweep and re-chained it to full triage (observed on a
#     consumer: 28/28 "replies" were system notes); and
#   - when <author> is non-empty, it was written by that user. Dispatch's
#     spec_approver_ok only accepts the issue AUTHOR's amendment, so the
#     doctor MUST apply the same parity — otherwise a colleague's note
#     re-triggers triage on the next sweep after dispatch refused it.
#
# Emits an integer. A malformed/empty payload yields 0 (fail-safe: never
# invent a reply).
doctor_human_reply_count() {
  local notes_json="$1" last_triage_note_id="$2" author="${3:-}"
  echo "$notes_json" | jq -r --arg tid "$last_triage_note_id" --arg author "$author" '
        [.[]
          | select((.body // "") | contains("<!-- boucle:agent -->") | not)
          | select(.system != true)
          | select($author == "" or .author.username == $author)
          | select(.id > ($tid | tonumber))]
        | length
      ' 2> /dev/null || echo 0
}

# doctor_metrics_reconcile_closed [days]
#
# Backstop for the close-path metrics collector (dispatch's `issues: closed`
# seam, #229). That seam covers every close the forge delivers, but a webhook
# can be lost and a close can land while the collector is failing. This sweep
# looks at issues closed in the last [days] (default
# BOUCLE_METRICS_RECONCILE_DAYS=7), makes ONE closed-issue list call, and
# publishes the coverage row for each one that has no row yet. Bounded by
# BOUCLE_METRICS_RECONCILE_MAX (default 20) so a backlog cannot turn a doctor
# pass into a storm of remote writes; the next sweep picks up the rest.
#
# Bookkeeping issues (boucle:report/retro/board) are never deliveries, and an
# issue still carrying an in-flight loop label is left to its terminal hook (a
# synthesized row now would shadow the real one), so both are skipped.
# Idempotent by construction: boucle_metrics_publish skips an issue
# that already has a row, and the list is filtered against the branch's issue
# ids before any publish. Fail-open: an unreadable metrics branch or issue list
# skips the sweep, never fails the doctor.
# shellcheck disable=SC2120 # the optional argument exists for tests; the sweep uses the env default
doctor_metrics_reconcile_closed() {
  local days="${1:-${BOUCLE_METRICS_RECONCILE_DAYS:-7}}"
  case "$days" in '' | *[!0-9]*) days=7 ;; esac
  local cap="${BOUCLE_METRICS_RECONCILE_MAX:-20}"
  case "$cap" in '' | *[!0-9]*) cap=20 ;; esac
  type boucle_metrics_issue_ids > /dev/null 2>&1 || return 0
  boucle_metrics_enabled 2> /dev/null || return 0
  local since
  since=$(date -u -d "-${days} days" +%Y-%m-%dT%H:%M:%SZ 2> /dev/null \
    || date -u -v-"${days}"d +%Y-%m-%dT%H:%M:%SZ 2> /dev/null || echo "")
  [ -n "$since" ] || return 0

  local rows existing
  rows=$(forge_issue_list_all closed 2> /dev/null || echo "[]")
  existing=$(boucle_metrics_issue_ids 2> /dev/null) || {
    echo "  → metrics reconciliation skipped: cannot read $BOUCLE_METRICS_BRANCH"
    return 0
  }
  local candidates published=0 iid
  candidates=$(printf '%s' "$rows" | jq -r --arg since "$since" '
    .[]
    | select((.pull_request // null) == null)
    | select((.closed_at // "") >= $since)
    # Bookkeeping issues are never deliveries; an in-flight loop label means
    # the loop still owns the close and its terminal hook will publish — a
    # synthesized row now would shadow the real one. The terminal labels
    # (done/human) stay collectable: a missing row there is a failed publish.
    # Keep this label set in sync with boucle_metrics_close_collectable.
    | select(
        (.labels // [] | map(if type == "object" then (.name // "") else tostring end)) as $l
        | (["boucle:report", "boucle:retro", "boucle:board",
            "boucle:triage", "boucle:needs-info", "boucle:spec-review",
            "boucle:todo", "boucle:working", "boucle:review",
            "boucle:approval", "boucle:merging", "boucle:split",
            "boucle:blocked"]
           | any(. as $x | ($l | index($x))))
        | not
      )
    | (.iid // .number // empty) | tostring
  ' 2> /dev/null) || return 0
  for iid in $candidates; do
    [ -n "$iid" ] || continue
    if printf '%s\n' "$existing" | grep -qxF "$iid"; then
      continue
    fi
    if [ "$published" -ge "$cap" ]; then
      echo "  → metrics reconciliation: cap ($cap) reached — remaining closes wait for the next sweep"
      break
    fi
    boucle_metrics_publish "$iid" "closed" "no_health_data close_without_collected_run" || true
    published=$((published + 1))
  done
  [ "$published" -eq 0 ] || echo "  → reconciled metrics for $published recently closed issue(s)"
}

# doctor_intake_summary — keep the 24 h intake summary the board shows
# (#372): how many webhook events reached the router, how many role
# pipelines followed. Recomputed at most once per BOUCLE_INTAKE_REFRESH
# seconds (default 3600) and stored in the forge variable
# BOUCLE_INTAKE_SUMMARY, so the rate limit survives an ephemeral runner. The
# board reads the stored value: a line recomputed on every render would
# change the board body on every event, and each board edit is a forge write
# and a webhook. A forge that cannot count stores nothing and says so.
doctor_intake_summary() {
  local refresh="${BOUCLE_INTAKE_REFRESH:-3600}" now last since counts
  case "$refresh" in '' | *[!0-9]*) refresh=3600 ;; esac
  now=$(date +%s)
  last=$(forge_ci_var_get BOUCLE_INTAKE_SUMMARY 2> /dev/null | cut -d'|' -f1 | tr -dc '0-9' || true)
  if [ -n "$last" ] && [ $((now - last)) -lt "$refresh" ]; then
    echo "[boucle:intake] summary fresh ($((now - last))s old, refresh interval ${refresh}s)"
    return 0
  fi
  since=$(date -u -d '24 hours ago' +%Y-%m-%dT%H:%M:%SZ 2> /dev/null \
    || date -u -v-24H +%Y-%m-%dT%H:%M:%SZ 2> /dev/null || echo "")
  counts=""
  [ -n "$since" ] && counts=$(forge_intake_counts "$since" 2> /dev/null || true)
  if [ -z "$counts" ]; then
    echo "[boucle:intake] intake counts not available on this forge or project"
    return 0
  fi
  forge_ci_var_set BOUCLE_INTAKE_SUMMARY "$now|$counts" false false > /dev/null 2>&1 || true
  local webhook role bound=""
  webhook=$(printf '%s' "$counts" | sed -n 's/.*webhook=\([0-9]*\).*/\1/p')
  role=$(printf '%s' "$counts" | sed -n 's/.*role=\([0-9]*\).*/\1/p')
  case "$counts" in *complete=0) bound=" (lower bound: the job listing hit its page cap)" ;; esac
  echo "[boucle:intake] 24h: ${webhook:-?} webhook events, ${role:-?} role pipelines${bound}"
}

# doctor_cost_summary [month] — keep the monthly cost figure the board shows
# (#452). [month] defaults to the current UTC calendar month; it is a
# parameter so a test can pin it.
#
# Sums the `boucle/metrics` rows whose timestamp falls in <month> into one
# compact line and stores it in the forge variable BOUCLE_COST_SUMMARY. Same
# division of labour as doctor_intake_summary: the doctor computes, a variable
# carries the value, and boucle_board_cost_line only prints it. A figure
# recomputed on every render would change the board body on every label
# transition, and each board edit is a forge write and a doctor wake.
#
# Stored form: "<YYYY-MM>|<issues>|<tokens>|<cost>|<unpriced>", with an empty
# <tokens> or <cost> meaning "not measured".
#
# Three deliberate refusals:
#   - A month with no row stores an EMPTY summary: the board OMITS the line
#     rather than print a zero for a month nobody measured.
#   - An unreadable branch stores NOTHING: a transient fetch failure must not
#     wipe a figure the operator can still trust, nor edit the board on a
#     fluke. The previous value stands.
#   - An unchanged summary is not rewritten: one variable read in the steady
#     state, zero forge writes.
#
# Which formula this sums: the HEALTH-ROW one. `boucle_metrics_row` sums the
# prompt tokens each health row carries, priced at the model's input rate,
# while `record_cost` prices prompt + completion — so a total built from
# metrics.jsonl is a LOWER BOUND BY CONSTRUCTION, and it is flagged as one
# when a counted row carries no number at all (`cost_usd: null`: an unpriced
# model, or a close with no collected run).
# shellcheck disable=SC2120 # [month] is a test seam: the doctor sweep passes nothing.
doctor_cost_summary() {
  local month="${1:-$(date -u +%Y-%m)}" file="" summary="" current=""
  local issues="" tokens="" cost="" unpriced="" bound=""
  command -v jq > /dev/null 2>&1 || return 0
  type boucle_metrics_fetch_to > /dev/null 2>&1 || return 0
  file=$(mktemp 2> /dev/null) || file=""
  [ -n "$file" ] || return 0
  if ! boucle_metrics_fetch_to "$file" > /dev/null; then
    rm -f "$file" 2> /dev/null || true
    echo "[boucle:cost] ${month}: summary not computed — the metrics branch is unreadable, the stored figure stands"
    return 0
  fi
  if ! summary=$(jq -R -s -r --arg month "$month" '
    split("\n")
    | map(fromjson? // empty)
    | map(select(type == "object"))
    | map(select(.issue != null and .issue != ""))
    | map(select((.timestamp // "") | startswith($month)))
    # One row per issue: a re-publish (the terminal hook racing a close-path
    # collect) must not count one delivery twice. Last row wins.
    | group_by(.issue | tostring)
    | map(last) as $rows
    | ($rows | length) as $n
    | ([$rows[] | select((.tokens | type) == "number") | .tokens] | add) as $tok
    | ([$rows[] | select((.cost_usd | type) == "number") | .cost_usd] | add) as $cost
    | ([$rows[] | select((.cost_usd | type) != "number")] | length) as $unpriced
    | if $n == 0 then empty
      else
        "\($month)|\($n)"
        + "|\(if $tok == null then "" else ($tok | tostring) end)"
        + "|\(if $cost == null then "" else ($cost * 10000 | round / 10000 | tostring) end)"
        + "|\($unpriced)"
      end
  ' "$file" 2> /dev/null); then
    rm -f "$file" 2> /dev/null || true
    echo "[boucle:cost] ${month}: summary not computed — the metrics rows could not be parsed" >&2
    return 0
  fi
  rm -f "$file" 2> /dev/null || true
  current=$(forge_ci_var_get BOUCLE_COST_SUMMARY 2> /dev/null || true)
  if [ -z "$summary" ]; then
    # A month nobody measured: the board MUST omit the line rather than print
    # a zero. Clear a previous month's figure; do not create the variable.
    if [ -n "$current" ]; then
      forge_ci_var_set BOUCLE_COST_SUMMARY "" false false > /dev/null 2>&1 || true
    fi
    echo "[boucle:cost] ${month}: no metrics row yet — the board omits the line"
    return 0
  fi
  if [ "$current" = "$summary" ]; then
    echo "[boucle:cost] ${month}: summary unchanged — not rewritten"
    return 0
  fi
  forge_ci_var_set BOUCLE_COST_SUMMARY "$summary" false false > /dev/null 2>&1 || true
  issues=$(printf '%s' "$summary" | cut -d'|' -f2)
  tokens=$(printf '%s' "$summary" | cut -d'|' -f3)
  cost=$(printf '%s' "$summary" | cut -d'|' -f4)
  unpriced=$(printf '%s' "$summary" | cut -d'|' -f5)
  if [ -n "$cost" ]; then
    if [ "${unpriced:-0}" -gt 0 ]; then
      bound=" (lower bound: ${unpriced} unpriced)"
    fi
    echo "[boucle:cost] ${month}: ${issues} issue(s), ${tokens:-?} tokens, \$${cost}${bound}"
  else
    if [ "${unpriced:-0}" -gt 0 ]; then
      bound=" (${unpriced} unpriced)"
    fi
    echo "[boucle:cost] ${month}: ${issues} issue(s), ${tokens:-?} tokens, cost not measured${bound}"
  fi
}

# boucle_doctor_branch_cleanup — post-merge/closed leftovers backstop.
#
# The merger and catchup already delete worker branches after merge, but this
# is best-effort: MWPS merges, race conditions, and pre-cleanup-era branches
# accumulate. This scan is the "bretelles": it periodically sweeps boucle/*
# branches whose issue is CLOSED and that have no open MR.
#
# An open issue's branch is work in progress — a worker lane before its MR
# exists, an interactive lane between push and PR — and is NEVER deleted. An
# unknown issue state (empty or an API failure) is kept, not swept: an
# unreachable forge never deletes work. The open-MR check runs first, so a
# branch with an open MR costs no issue fetch.
#
# Opt-in via BOUCLE_DOCTOR_BRANCH_CLEANUP (default: true). Sets the global
# CLEANUP_COUNT to the number of branches deleted.
boucle_doctor_branch_cleanup() {
  CLEANUP_COUNT=0
  if [ "${BOUCLE_DOCTOR_BRANCH_CLEANUP:-true}" != "true" ]; then
    return 0
  fi
  echo "Scanning for stale boucle/* branches..."
  local STALE_BRANCHES STALE_BRANCH STALE_IID OPEN_MR ISSUE_STATE
  STALE_BRANCHES=$(forge_branch_list "boucle/" 2> /dev/null || true)
  if [ -z "$STALE_BRANCHES" ]; then
    echo "  No boucle/* branches found."
    return 0
  fi
  while IFS= read -r STALE_BRANCH; do
    [ -z "$STALE_BRANCH" ] && continue
    # Extract the IID from the branch name: boucle/<iid> or boucle/<iid>-<slug>.
    # A non-numeric branch (boucle/metrics) yields no IID and is skipped.
    STALE_IID=$(printf '%s' "$STALE_BRANCH" | sed -n 's|^boucle/\([0-9]\+\).*|\1|p')
    [ -z "$STALE_IID" ] && continue
    # An open MR means work is still in flight: keep the branch without an
    # extra issue fetch.
    OPEN_MR=$(forge_mr_lookup_by_branch "boucle/$STALE_IID" opened 2> /dev/null || true)
    if [ -n "$OPEN_MR" ]; then
      continue
    fi
    # No open MR: only a branch of a CLOSED issue is stale. Every other state
    # — open, opened, empty, an API failure — keeps the branch (fail-safe).
    ISSUE_STATE=$(forge_issue_get "$STALE_IID" 2> /dev/null | jq -r '.state // empty' 2> /dev/null || true)
    if [ "$ISSUE_STATE" != "closed" ]; then
      echo "  → Kept branch $STALE_BRANCH (issue #$STALE_IID is ${ISSUE_STATE:-unknown}, not closed)"
      continue
    fi
    if forge_branch_delete "$STALE_BRANCH"; then
      echo "  → Deleted stale branch $STALE_BRANCH (no open MR for #$STALE_IID)"
      CLEANUP_COUNT=$((CLEANUP_COUNT + 1))
    else
      echo "  → WARN: could not delete stale branch $STALE_BRANCH" >&2
    fi
  done <<< "$STALE_BRANCHES"
  return 0
}

# doctor_issue_ids <label_csv> [state]
#
# The issue ids carrying <label_csv> (any forge), one per line, digits
# only — and ALWAYS an answer. A forge backend degrades a list it could
# not get to `[]` and says why on stderr ([boucle] skip: …); this helper
# is the second lock, because the doctor runs under `set -euo pipefail`:
# a caller piping the list into jq itself hands jq's exit status to
# errexit, and one throttled call (GitLab answers 429 with the plain-text
# "Retry later") aborted every full sweep of a GitLab consumer (#434) —
# nothing after that scan was recovered again. Read every label list through
# this helper: a scan skipped for one pass is recovered by the next one.
doctor_issue_ids() {
  local label_csv="${1:-}" state="${2:-opened}" ids
  if ! ids=$(forge_issue_list_by_label "$label_csv" "$state" \
    | jq -r 'if type == "array" then .[] | (.iid // .number // empty) else error("not a JSON array") end' \
      2> /dev/null); then
    echo "[boucle] skip: issue list (label=$label_csv, state=$state) — the forge did not deliver a JSON array; this scan is skipped this pass" >&2
    ids=""
  fi
  # Only the ids survive the filter above: a forge handing anything but a
  # non-negative integer yields nothing the scans below can iterate.
  printf '%s\n' "$ids" | grep -xE '[0-9]+' || true
}

boucle_ci_doctor() {
  # Disable pipefail: grep in $(...) exits 1 on no-match, killing the script
  # under set -eo pipefail. Without pipefail, the var is just empty (which
  # we handle).
  set +o pipefail
  RECOVERED=0
  # Emoji reactions that count as spec approval — canonical set only.
  # The forge backends normalize via forge_reaction_canonical, so only
  # "thumbsup" can appear here.
  # Must mirror the dispatch job's constant — each CI job runs its own shell.
  BOUCLE_SPEC_APPROVAL_EMOJIS="thumbsup|heart|rocket|tada"
  source "$BOUCLE_HOME/bin/lib/depends-on.sh" 2> /dev/null || true
  # Shared gate functions (check_sibling_gate, check_file_gate,
  # maybe_unblock_dependents) — single source of truth in lib/boucle-ci/gates.sh.
  source "$BOUCLE_HOME/lib/boucle-ci/gates.sh" 2> /dev/null || true
  # New-member onboarding (#339) — self-contained and fail-open.
  source "$BOUCLE_HOME/lib/boucle-ci/onboarding.sh" 2> /dev/null || true
  # Charter bootstrap (#453) — self-contained and fail-open.
  source "$BOUCLE_HOME/lib/boucle-ci/charter.sh" 2> /dev/null || true

  # ── Bot-PR auto-merge (#138) ───────────────────────────────────────────
  # MUST run on EVERY doctor pass: a bot PR moves no issue label, so the
  # board fingerprint just below cannot wake it. Cost when disabled (the
  # default): one variable check, zero API calls.
  boucle_bot_pr_sweep || true

  # ── New-member onboarding (#339) ────────────────────────────────────────
  # MUST run on EVERY doctor pass, BEFORE the adaptive-cadence early return:
  # a new project member moves no issue label, so the board fingerprint can
  # never wake the sweep for it. Cost when disabled (the default): one
  # variable check, zero API calls.
  boucle_onboarding_run || true

  # ── Charter bootstrap (#453) ───────────────────────────────────────────
  # MUST run on EVERY doctor pass, BEFORE the adaptive-cadence early return:
  # a missing charter doc moves no issue label, so the board fingerprint can
  # never wake the sweep for it. Cost when disabled (the default): one
  # variable check, zero API calls.
  boucle_charter_bootstrap_run || true

  # ── Trigger health (silent-dead-token incident) ────────────────────────
  # MUST run on EVERY doctor pass (before the adaptive-cadence fingerprint
  # can skip the sweep): a dead trigger token is the one failure mode that
  # silences the whole loop — webhook deliveries 404, dispatch never runs,
  # issues pile up in boucle:triage with zero log evidence. Cost: one API
  # call (forge_trigger_token_status). "missing" → loud WARN here; the
  # status board carries the same warning for humans (boucle_board_render).
  # "missing" requires positive controls (#254): a wrong-project query or a
  # redacted token list yields "unknown" instead, never a rotation order.
  # "unknown" prints an INFORMATIONAL line (never DEAD) so a human knows the
  # probe was inconclusive and what to check; "skipped" stays silent (GitHub
  # has no trigger token). Fail open: a flaky API must never fake an alarm.
  # The redacted probe diagnostic on stderr comes from the forge backend.
  local trigger_health
  trigger_health=$(boucle_trigger_health || echo "unknown")
  case "$trigger_health" in
    missing)
      echo "[boucle] WARN: trigger health — DEAD (confirmed). BOUCLE_TRIGGER_TOKEN matches no project trigger, and the probe confirmed it queried the running project and can read full-length tokens. Webhook deliveries fail silently and issues never dispatch. Re-create the trigger token (bin/setup §6) and re-point the webhook URL (§7)." >&2
      ;;
    ok)
      echo "[boucle] trigger health: OK"
      ;;
    unknown)
      echo "[boucle] trigger health: inconclusive — the probe could not confirm the token, so it is NOT reported dead. Check forge API access, BOUCLE_PROJECT_ID vs the CI project id, and token visibility before rotating anything." >&2
      ;;
  esac

  # ── Intake summary (#372) ─────────────────────────────────────────────
  # Before the fingerprint early return: a monitor pass has nothing to
  # recover and is still the job that keeps the summary fresh. Rate-limited
  # inside the function; one variable read when the summary is fresh.
  doctor_intake_summary || true

  # ── Monthly cost summary (#452) ────────────────────────────────────────
  # Same split as the intake summary — computed here, carried by a forge
  # variable, printed by the board — and before the fingerprint early return
  # because a transition-triggered render (in a webhook job, not here) reads
  # the variable and would otherwise print a stale month. Skipping the write
  # when the value is unchanged is what keeps a monitor pass to one read.
  doctor_cost_summary || true

  # ── Adaptive cadence (#38) ─────────────────────────────────────────────
  # The doctor runs on a fixed schedule and always performs the full sweep.
  # On an idle repository that is a runner provisioned to confirm nothing
  # changed. This adds a cheap MONITOR pass: fingerprint the board, and when
  # nothing has moved since the last pass, skip the sweep.
  #
  # A backstop forces a full sweep every BOUCLE_DOCTOR_BACKSTOP regardless,
  # so a fingerprint that goes stale for the wrong reason cannot strand the
  # board forever.
  #
  # Persistence is the state cache, which survives on a shell-executor
  # runner. On an ephemeral runner (GitHub-hosted) the snapshot is never
  # found, so every run is a full sweep — the old behaviour exactly. No
  # regression, no saving. That is a deliberate degradation, not a bug.
  DOCTOR_STATE_DIR="${BOUCLE_STATE_CACHE:-${HOME}/.boucle-state-cache}/doctor"
  DOCTOR_FINGERPRINT_FILE="$DOCTOR_STATE_DIR/board-fingerprint"
  DOCTOR_SWEEP_STAMP="$DOCTOR_STATE_DIR/last-full-sweep"

  # Fingerprint = every boucle-labelled open issue and when it last moved.
  # Cheaper than the sweep: no per-issue pipeline checks, no note fetches.
  doctor_board_fingerprint() {
    local label out=""
    for label in boucle:triage boucle:working boucle:review boucle:todo \
      boucle:blocked boucle:human boucle:approval boucle:spec-review \
      boucle:needs-info boucle:split; do
      # The forge's own skip line stays visible: a throttled list narrows the
      # fingerprint and is worth a word when it triggers a full sweep.
      out="${out}$(forge_issue_list_by_label "$label" opened \
        | jq -r --arg l "$label" '.[] | "\($l):\(.iid // .number):\(.updated_at // "")"' 2> /dev/null || true)
"
    done
    printf '%s' "$out" | sort | cksum | awk '{ print $1 }'
  }

  DOCTOR_PASS="sweep"
  if [ "${BOUCLE_DOCTOR_ADAPTIVE:-true}" = "true" ]; then
    CURRENT_FINGERPRINT=$(doctor_board_fingerprint 2> /dev/null || echo "")
    BACKSTOP="${BOUCLE_DOCTOR_BACKSTOP:-21600}"
    case "$BACKSTOP" in
      '' | *[!0-9]*) BACKSTOP=21600 ;;
    esac
    SWEEP_AGE=999999
    if [ -f "$DOCTOR_SWEEP_STAMP" ]; then
      SWEEP_AGE=$(($(date +%s) - $(stat -c %Y "$DOCTOR_SWEEP_STAMP" 2> /dev/null || echo 0)))
    fi
    # An empty fingerprint means the listing failed. Degrade to a full
    # sweep — the doctor exists to unstick things, so a probe that cannot
    # see the board must never be the reason it stops.
    if [ -n "$CURRENT_FINGERPRINT" ] \
      && [ -f "$DOCTOR_FINGERPRINT_FILE" ] \
      && [ "$CURRENT_FINGERPRINT" = "$(cat "$DOCTOR_FINGERPRINT_FILE" 2> /dev/null || echo "")" ] \
      && [ "$SWEEP_AGE" -lt "$BACKSTOP" ]; then
      DOCTOR_PASS="monitor"
    fi
    if [ "$DOCTOR_PASS" = "monitor" ]; then
      echo "Doctor monitor pass — board unchanged since the last check (last full sweep ${SWEEP_AGE}s ago, backstop ${BACKSTOP}s). Nothing to sweep."
      return 0
    fi
    mkdir -p "$DOCTOR_STATE_DIR" 2> /dev/null || true
    [ -n "$CURRENT_FINGERPRINT" ] && echo "$CURRENT_FINGERPRINT" > "$DOCTOR_FINGERPRINT_FILE" 2> /dev/null || true
    touch "$DOCTOR_SWEEP_STAMP" 2> /dev/null || true
  fi

  # Idle boards get a longer staleness threshold: re-triggering costs a
  # runner, and nothing is in flight to be stuck. The busy value is
  # unchanged and must keep exceeding the max job timeout.
  if [ "${BOUCLE_DOCTOR_ADAPTIVE:-true}" = "true" ]; then
    IN_FLIGHT=$(forge_issue_count_by_label "boucle:working" opened 2> /dev/null || echo 1)
    case "$IN_FLIGHT" in
      '' | *[!0-9]*) IN_FLIGHT=1 ;;
    esac
    if [ "$IN_FLIGHT" -eq 0 ]; then
      IDLE_FACTOR="${BOUCLE_STALENESS_IDLE_FACTOR:-3}"
      case "$IDLE_FACTOR" in
        '' | *[!0-9]*) IDLE_FACTOR=3 ;;
      esac
      BOUCLE_STALENESS_THRESHOLD=$((${BOUCLE_STALENESS_THRESHOLD:-2400} * IDLE_FACTOR))
      export BOUCLE_STALENESS_THRESHOLD
      echo "Doctor: board idle — staleness threshold relaxed to ${BOUCLE_STALENESS_THRESHOLD}s"
    fi
  fi

  # ── Local helpers ──────────────────────────────────────────────────────
  # set_boucle_label / chain_to_role / close_issue / get_work_item_children
  # come from lib/boucle.sh (sourced by the lib/boucle-ci.sh bootstrap) —
  # the local copies that used to live here are removed.
  # issue_has_active_pipeline, doctor_should_skip_dedup and
  # doctor_mark_triggered are NOT in lib/boucle.sh, so they stay local.

  # Active-pipeline guard (lesson #33): a pipeline for this issue is
  # already created/pending/running — skip re-trigger. Replaces the
  # unreliable updated_at proxy (bumped by any issue activity, not just
  # pipeline runs). Delegates to forge_pipeline_list_active, which matches
  # loop-chained pipelines on the BOUCLE_ISSUE variable AND webhook
  # pipelines on the issue iid of their TRIGGER_PAYLOAD — the latter is
  # what made the guard blind to a triage run started by a webhook
  # (issue #271).
  issue_has_active_pipeline() {
    local iid="$1" pipelines
    pipelines=$(forge_pipeline_list_active "$iid") || return 1
    echo "$pipelines" | jq -e 'type == "array" and length > 0' > /dev/null 2>&1
  }

  # Poll for a 👍 (or any spec-approval emoji) reaction on the
  # boucle:approval-request note the reviewer posted on the PR. Returns 1
  # if a non-bot user reacted with an approval emoji, 0 otherwise. Mirrors
  # the spec-approval emoji polling (forge_note_reactions + canonical set).
  # Used in mono-user mode where native PR review is blocked.
  # GitLab primary (emoji webhooks fire reliably); GitHub backstop only
  # (reactions have NO webhook on GitHub — the magic word is the primary
  # there, see doctor_mr_approval_magic_word).
  doctor_mr_approval_emoji() {
    local mr_iid="$1" notes approval_note_id awards
    notes=$(forge_mr_notes "$mr_iid" 2> /dev/null || echo "[]")
    approval_note_id=$(echo "$notes" \
      | jq -r '[.[] | select(.body | contains("<!-- boucle:approval-request v=1 -->"))] | last | .id // 0' 2> /dev/null)
    [ "$approval_note_id" = "0" ] || [ -z "$approval_note_id" ] && {
      echo 0
      return
    }
    awards=$(forge_note_reactions mr "$mr_iid" "$approval_note_id" 2> /dev/null || echo "[]")
    # Issue #100: classify by agent marker, not account identity — in
    # mono-user mode BOUCLE_BOT_USERNAME falls back to "up-bot" (nobody),
    # so an identity filter would let boucle's own notes/reactions count
    # as human. Exclude reactors who authored an agent-marker note.
    agent_users=$(echo "$notes" | jq -c '[.[] | select((.body // "") | contains("<!-- boucle:agent -->")) | (.author.username // .author.name // "")] | unique' 2> /dev/null || echo "[]")
    if echo "$awards" | jq -e --arg emojis "$BOUCLE_SPEC_APPROVAL_EMOJIS" --arg bname "${BOUCLE_BOT_USERNAME:-up-bot}" --argjson au "$agent_users" '
              [.[] | select(.user.username != $bname)
                  | select(.user.username as $u | ($au | index($u)) | not)
                  | .name]
              | map(select(. as $n | ($emojis | split("|")) | index($n)))
              | length > 0
          ' > /dev/null 2>&1; then
      echo 1
    else
      echo 0
    fi
  }

  # Poll for the magic word `approved` (case-insensitive, standalone first
  # line) in a human comment on the PR. Returns 1 if a non-bot user replied
  # `approved`, 0 otherwise. GitHub primary (issue_comment webhook fires
  # reliably, but the doctor backstop catches a missed webhook); GitLab
  # backstop (emoji is the primary there). Mirrors the spec-gate magic-word
  # poll in the doctor's spec-review path.
  doctor_mr_approval_magic_word() {
    local mr_iid="$1" notes
    notes=$(forge_mr_notes "$mr_iid" 2> /dev/null || echo "[]")
    if echo "$notes" | jq -e '
              [.[] | select((.body // "") | contains("<!-- boucle:agent -->") | not)
                | select(.system != true)
                | (.body | split("\n")[0] | gsub("^\\s+|\\s+$"; "") | ascii_downcase == "approved")]
              | any
          ' > /dev/null 2>&1; then
      echo 1
    else
      echo 0
    fi
  }

  # Doctor-side dedup: track the last time the doctor triggered each
  # issue in $BOUCLE_STATE_CACHE/doctor-triggers/<iid>. Skip re-trigger
  # if the doctor already triggered this issue within the STALENESS
  # window — prevents the same issue from being re-fired every 10 min
  # while waiting for a queued pipeline to start. The active-pipeline
  # check (issue_has_active_pipeline) is the primary guard; this is a
  # secondary backstop (lesson #33) for the case where a triggered
  # pipeline is still in `created`/`waiting_for_resource` but the
  # variables API hasn't caught up, or the pipeline was triggered but
  # hasn't yet registered.
  #
  # IMPORTANT: this stamp lives in the runner filesystem (via
  # BOUCEL_STATE_CACHE, default .boucle-state) which does NOT survive an
  # ephemeral runner restart. It is best-effort only: no future guard
  # must rely on it alone.
  doctor_should_skip_dedup() {
    local iid="$1" now_epoch last_epoch delta
    local cache_dir="${BOUCLE_STATE_CACHE:-${HOME}/.boucle-state-cache}/doctor-triggers"
    local stamp_file="$cache_dir/$iid"
    now_epoch=$(date +%s)
    if [ -f "$stamp_file" ]; then
      last_epoch=$(cat "$stamp_file" 2> /dev/null || echo 0)
      delta=$((now_epoch - last_epoch))
      local staleness="${BOUCLE_STALENESS_THRESHOLD:-2400}"
      if [ "$delta" -lt "$staleness" ]; then
        echo "  → #$iid: doctor already triggered ${delta}s ago (< ${staleness}s) — dedup skip"
        return 0
      fi
    fi
    return 1
  }
  doctor_mark_triggered() {
    local iid="$1"
    local cache_dir="${BOUCLE_STATE_CACHE:-${HOME}/.boucle-state-cache}/doctor-triggers"
    mkdir -p "$cache_dir" 2> /dev/null || true
    date +%s > "$cache_dir/$iid" 2> /dev/null || true
  }

  # ── Recover orphaned boucle:needs-info issues ──────────────────────────
  # A human reply after the last triage comment means the reporter
  # answered the blocking questions. If the issue still has
  # boucle:needs-info, the triage pipeline was canceled/orphaned — re-trigger.
  # GitHub issues expose .number instead of .iid — extract either.
  NEEDS_INFO_ISSUES=$(doctor_issue_ids "boucle:needs-info" opened)

  for IID in $NEEDS_INFO_ISSUES; do
    echo "Checking #$IID (boucle:needs-info)..."

    # Fetch notes for the issue (newest-first).
    NOTES=$(forge_issue_notes "$IID")

    # Find the last triage comment (has <!-- boucle:triage marker).
    LAST_TRIAGE_NOTE_ID=$(echo "$NOTES" | jq -r '[.[] | select(.body | contains("<!-- boucle:triage"))] | first | .id // 0')

    # Find the last human note after the triage comment.
    # Issue #100: marker-based classification — a note is boucle's iff its
    # body carries <!-- boucle:agent --> (stamped by every forge_*_note
    # path); everything else is human, regardless of author account.
    # System notes (label/assignee/state events) are NEVER replies.
    HUMAN_REPLY_AFTER_TRIAGE=$(doctor_human_reply_count "$NOTES" "$LAST_TRIAGE_NOTE_ID")

    if [ "$HUMAN_REPLY_AFTER_TRIAGE" -gt 0 ]; then
      echo "  → #$IID has a human reply after last triage comment — orphaned triage detected"
      # Active-pipeline guard: skip if a pipeline for this issue is
      # already running/pending/created. Prevents the doctor from
      # firing duplicate triggers every 10 min while a previous one
      # is still queued in resource_group.
      if issue_has_active_pipeline "$IID"; then
        echo "  → #$IID: active pipeline already running — skipping re-trigger"
        continue
      fi
      if doctor_should_skip_dedup "$IID"; then
        continue
      fi
      # Re-trigger: set boucle:triage label (preserve non-boucle labels).
      set_boucle_label "$IID" "boucle:triage" "boucle::status::bot"
      # Trigger triage pipeline.
      chain_to_role "$IID" ""
      doctor_mark_triggered "$IID"
      echo "  → re-triggered triage for #$IID"
      RECOVERED=$((RECOVERED + 1))
    else
      echo "  → #$IID: no human reply after triage — still waiting for reporter"
    fi
  done

  # ── Recover orphaned boucle:spec-review issues ─────────────────────────
  # An emoji approval or a human reply landed but the dispatch pipeline was
  # canceled/orphaned before it could route. Issue still has
  # boucle:spec-review (dispatch didn't run to strip it). An emoji approval
  # re-triggers the worker (which relabels to boucle:working, clearing it);
  # a human reply re-triggers triage (amendment, NOT approval — see A2,
  # LESSONS.yml lesson #83). Triage re-posts the spec at boucle:spec-review.
  SPEC_REVIEW_ISSUES=$(doctor_issue_ids "boucle:spec-review" opened)

  for IID in $SPEC_REVIEW_ISSUES; do
    echo "Checking #$IID (boucle:spec-review) for spec approval..."
    NOTES=$(forge_issue_notes "$IID")
    # Find the last triage comment (same as needs-info recovery above).
    LAST_TRIAGE_NOTE_ID=$(echo "$NOTES" | jq -r '[.[] | select(.body | contains("<!-- boucle:triage"))] | first | .id // 0')
    # The reaction has to be the AUTHOR's, exactly as in the dispatch
    # (spec_approver_ok). Accepting any non-bot reaction here would make the
    # gate bypassable by waiting: dispatch refuses a colleague's 👍, then the
    # next doctor sweep accepts it. An EMPTY lookup means "unknown", never
    # "not the author" — fall back to any non-bot reactor rather than stall
    # the loop on an API hiccup.
    SPEC_AUTHOR=$(resolve_reporter_username "$IID" 2> /dev/null || echo "")
    [ -n "$SPEC_AUTHOR" ] \
      || echo "  → WARN: could not resolve the author of #$IID — accepting a reaction from any non-bot user (previous behaviour)"
    # Detect any human note after the last triage comment (issue #100:
    # marker-based, not identity-based — see needs-info recovery above).
    # Pass the author: the doctor accepts only the author's amendment, the
    # same parity dispatch enforces (a colleague's reply is not an
    # amendment the loop may act on). System notes never count.
    HUMAN_REPLY_AFTER_TRIAGE=$(doctor_human_reply_count "$NOTES" "$LAST_TRIAGE_NOTE_ID" "$SPEC_AUTHOR")
    # Check for an approval emoji on the triage comment AND any standalone
    # spec-review note. The validation instructions are appended to the
    # triage comment itself (single message to read/approve), so the
    # "React with" lookup usually resolves to the same note as the triage
    # comment. The fallback path (triage note unresolved / PUT failed)
    # posts a standalone note — poll both to cover that case too.
    # Polls the award_emoji API — recovers even if the emoji webhook was
    # missed (emoji_events disabled or webhook delivery failed).
    SPEC_INVITE_NOTE_ID=$(echo "$NOTES" | jq -r '[.[] | select(.body | contains("React with"))] | last | .id // 0')
    EMOJI_APPROVAL_FOUND=false
    # Issue #100: also exclude reactors who authored an agent-marker note
    # (mono-user mode: boucle reacts under the human's own account).
    AGENT_USERS=$(echo "$NOTES" | jq -c '[.[] | select((.body // "") | contains("<!-- boucle:agent -->")) | (.author.username // .author.name // "")] | unique' 2> /dev/null || echo "[]")
    for NOTE_ID in $LAST_TRIAGE_NOTE_ID $SPEC_INVITE_NOTE_ID; do
      [ "$NOTE_ID" = "0" ] || [ -z "$NOTE_ID" ] && continue
      # forge_note_reactions normalizes both backends to
      # {name, user.username} — the jq filter below works unchanged.
      AWARDS=$(forge_note_reactions issue "$IID" "$NOTE_ID")
      if echo "$AWARDS" | jq -e --arg emojis "$BOUCLE_SPEC_APPROVAL_EMOJIS" --arg bname "${BOUCLE_BOT_USERNAME:-up-bot}" --arg author "$SPEC_AUTHOR" --argjson au "$AGENT_USERS" '
                [.[]
                  | select(.user.username != $bname)
                  | select(.user.username as $u | ($au | index($u)) | not)
                  | select($author == "" or .user.username == $author)
                  | .name]
                | map(select(. as $n | ($emojis | split("|")) | index($n)))
                | length > 0
            ' > /dev/null 2>&1; then
        EMOJI_APPROVAL_FOUND=true
        break
      fi
    done
    # Check for the `boucle:approved` label (GitHub primary path: the author
    # adds the label, `issues: labeled` fires, dispatch routes to the worker.
    # If that webhook was missed/orphaned, the doctor recovers it here — the
    # label is still on the issue). LESSONS.yml lesson #89.
    LABEL_APPROVAL_FOUND=false
    CURRENT_LABELS=$(forge_issue_labels_get "$IID" 2> /dev/null || echo "")
    if echo "$CURRENT_LABELS" | tr ',' '\n' | grep -qx "boucle:approved"; then
      LABEL_APPROVAL_FOUND=true
    fi
    # Check for the magic word `approved` (case-insensitive, standalone first
    # line) in a human note after the last triage comment. GitHub fallback
    # when neither the emoji webhook nor the label webhook fired.
    MAGIC_WORD_APPROVAL_FOUND=false
    if [ "$HUMAN_REPLY_AFTER_TRIAGE" -gt 0 ] && [ "$LAST_TRIAGE_NOTE_ID" != "0" ]; then
      MAGIC_WORD_APPROVAL_FOUND=$(echo "$NOTES" | jq -r --arg tid "$LAST_TRIAGE_NOTE_ID" --arg author "$SPEC_AUTHOR" '
            [.[] | select((.body // "") | contains("<!-- boucle:agent -->") | not)
              | select($author == "" or .author.username == $author)
              | select(.id > ($tid | tonumber))]
            | map(.body | split("\n")[0] | gsub("^\\s+|\\s+$"; "") | ascii_downcase == "approved")
            | any
          ' 2> /dev/null || echo "false")
      [ "$MAGIC_WORD_APPROVAL_FOUND" != "true" ] && MAGIC_WORD_APPROVAL_FOUND=false
    fi
    # Spec-gate approval contract (A2, LESSONS.yml lesson #83 + #89): an
    # emoji reaction, the `boucle:approved` label, or the magic word
    # `approved` approves the spec → re-trigger the worker; any OTHER human
    # text reply is an amendment, NOT an approval → re-trigger triage. The
    # doctor MUST mirror the dispatch contract so an orphaned webhook
    # recovers to the same state.
    if [ "$EMOJI_APPROVAL_FOUND" = true ] || [ "$LABEL_APPROVAL_FOUND" = true ] || [ "$MAGIC_WORD_APPROVAL_FOUND" = true ]; then
      echo "  → #$IID approved (emoji=$EMOJI_APPROVAL_FOUND label=$LABEL_APPROVAL_FOUND magic-word=$MAGIC_WORD_APPROVAL_FOUND) — re-triggering worker"
      if issue_has_active_pipeline "$IID"; then
        echo "  → #$IID: active pipeline already running — skipping re-trigger"
        continue
      fi
      if doctor_should_skip_dedup "$IID"; then
        continue
      fi
      # Dependency gate (lesson #49): an approval on an issue whose body
      # declares a dependency on OPEN siblings must NOT start the worker —
      # park it at boucle:blocked until every dep closes. The webhook path
      # (dispatch) does this; the doctor must too, or a missed emoji webhook
      # starts premature work (observed on a consumer's tracker, 2026-08).
      DEP_IIDS=$(parse_depends_on "$(forge_issue_get "$IID" | jq -r '.description // ""' 2> /dev/null)" 2> /dev/null)
      if [ -n "$DEP_IIDS" ]; then
        OPEN_DEPS=""
        while IFS= read -r D; do
          [ -z "$D" ] && continue
          DSTATE=$(forge_issue_get "$D" 2> /dev/null | jq -r '.state // "unknown"' 2> /dev/null)
          [ "$DSTATE" = "opened" ] && OPEN_DEPS="${OPEN_DEPS:+$OPEN_DEPS,}$D"
        done <<< "$(printf '%s' "$DEP_IIDS" | tr ',' '\n')"
        if [ -n "$OPEN_DEPS" ]; then
          echo "  → #$IID: dependency on open #$OPEN_DEPS — parking at boucle:blocked (no worker trigger)"
          set_boucle_label "$IID" "boucle:blocked" "boucle::status::bot"
          forge_issue_note "$IID" "⏳ Blocked on sibling sub-issue(s): #$OPEN_DEPS (declared in the issue body). The worker will start automatically once all of them are closed."
          continue
        fi
      fi
      set_boucle_label "$IID" "boucle:todo" "boucle::status::bot"
      # File-impact gate: a boucle:todo issue re-triggered by the doctor must
      # not start into a file conflict with an in-flight issue.
      if ! check_file_gate "$IID"; then
        echo "  → #$IID: file-gate blocked — skipping worker trigger"
        continue
      fi
      # Allow-list gate (safety net): the doctor must not start work on
      # an issue whose resolved human reporter is not in
      # BOUCLE_ALLOWED_USERS. Fail-open when the variable is unset.
      if ! check_allow_list_gate "$IID"; then
        echo "doctor: issue #$IID rejected by the allow list — skipping worker re-trigger"
        continue
      fi
      chain_to_role "$IID" "worker"
      doctor_mark_triggered "$IID"
      echo "  → re-triggered worker for #$IID"
      RECOVERED=$((RECOVERED + 1))
    elif [ "$HUMAN_REPLY_AFTER_TRIAGE" -gt 0 ]; then
      # Human reply, NO approval emoji = amendment, NOT approval. Re-trigger
      # triage so the agent re-reads the human's notes and produces an
      # updated spec for another approval round. No dependency gate here:
      # triage produces a spec (no work), and re-applies the gate itself.
      echo "  → #$IID has a human reply (amendment, NOT approval) — re-triggering triage to produce an updated spec"
      if issue_has_active_pipeline "$IID"; then
        echo "  → #$IID: active pipeline already running — skipping re-trigger"
        continue
      fi
      if doctor_should_skip_dedup "$IID"; then
        continue
      fi
      set_boucle_label "$IID" "boucle:triage" "boucle::status::bot"
      chain_to_role "$IID" "triage"
      doctor_mark_triggered "$IID"
      echo "  → re-triggered triage for #$IID"
      RECOVERED=$((RECOVERED + 1))
    else
      echo "  → #$IID: still waiting for approval (emoji reaction, boucle:approved label, or 'approved' magic word) or a reply to amend the spec"
    fi
  done

  # ── Recover stuck boucle:triage issues ─────────────────────────────────
  # Triage label set but no active pipeline running for them — e.g. the
  # pipeline was canceled before dispatch ran. Re-trigger only if no triage
  # comment exists at all, or the newest one (notes are newest-first, so
  # `first`) is older than 15 min AND the boucle:triage label itself was
  # applied more than 15 min ago (triage may still be in progress before
  # it has posted anything).
  TRIAGE_ISSUES=$(doctor_issue_ids "boucle:triage" opened)

  for IID in $TRIAGE_ISSUES; do
    echo "Checking #$IID (boucle:triage) for stuck pipeline..."
    NOTES=$(forge_issue_notes "$IID")
    LAST_TRIAGE_NOTE_ID=$(echo "$NOTES" | jq -r '[.[] | select(.body | contains("<!-- boucle:triage"))] | first | .id // 0')

    # If there's a recent triage comment (within last 15 min), skip —
    # triage may still be running.
    LAST_TRIAGE_TIME=$(echo "$NOTES" | jq -r --arg tid "$LAST_TRIAGE_NOTE_ID" '
          [.[] | select(.id == ($tid | tonumber))] | first | .created_at // empty
        ' 2> /dev/null)

    if [ -n "$LAST_TRIAGE_TIME" ]; then
      # Parse ISO timestamp and compare to now-15min.
      LAST_EPOCH=$(date -d "$LAST_TRIAGE_TIME" +%s 2> /dev/null || echo 0)
      NOW_EPOCH=$(date +%s)
      AGE=$((NOW_EPOCH - LAST_EPOCH))
      if [ "$AGE" -lt 900 ]; then
        echo "  → #$IID: last triage comment is ${AGE}s old (< 15 min) — still in progress, skipping"
        continue
      fi
    fi

    # Label-age guard: before a triage posts anything, the only trace of an
    # in-flight run is the label that kicked it off. If boucle:triage was
    # (re-)applied less than 15 min ago, apply the same grace window as a
    # recent triage note — the run may still be starting (created/pending).
    # Fail-open: no label events (GitHub stub, API failure) never skips.
    LABEL_ADDED_AT=$(forge_issue_label_events "$IID" 2> /dev/null \
      | jq -r '[.[] | select((.label.name // .label // "") == "boucle:triage" and .action == "add")] | last | .created_at // empty' 2> /dev/null)
    if [ -n "$LABEL_ADDED_AT" ]; then
      LABEL_EPOCH=$(date -d "$LABEL_ADDED_AT" +%s 2> /dev/null || echo 0)
      NOW_EPOCH=$(date +%s)
      LABEL_AGE=$((NOW_EPOCH - LABEL_EPOCH))
      if [ "$LABEL_AGE" -lt 900 ]; then
        echo "  → #$IID: boucle:triage label applied ${LABEL_AGE}s ago (< 15 min) — triage may be in progress, skipping"
        continue
      fi
    fi

    # No recent triage comment — re-trigger.
    echo "  → #$IID: boucle:triage with no recent triage comment — re-triggering"
    if issue_has_active_pipeline "$IID"; then
      echo "  → #$IID: active pipeline already running — skipping re-trigger"
      continue
    fi
    if doctor_should_skip_dedup "$IID"; then
      continue
    fi
    chain_to_role "$IID" ""
    doctor_mark_triggered "$IID"
    echo "  → re-triggered triage for #$IID"
    RECOVERED=$((RECOVERED + 1))
  done

  # ── Recover orphaned triages on UNLABELED open issues ──────────────────
  # Open issues with NO boucle label that have a triage comment AND a human
  # reply after it. Root cause: triage ran, asked NEEDS-INFO, the user
  # replied, but the issue never got a boucle:needs-info label (e.g. the
  # triage pipeline was interrupted before labeling). The label-based
  # recovery above can't see these issues — scan all unlabeled open issues.
  echo "Scanning open issues without boucle labels for orphaned triages..."
  # GitHub issue labels are objects (.name), GitLab labels are strings —
  # normalize in jq so the boucle:-prefix filter works on both backends.
  UNLABELED_ISSUES=$(forge_issue_list_all opened \
    | jq -r '[.[] | select(.labels | map(if type == "string" then . else .name end) | map(startswith("boucle:")) | any | not)] | .[] | .iid // .number' \
      2> /dev/null) || UNLABELED_ISSUES=""

  for IID in $UNLABELED_ISSUES; do
    echo "Checking #$IID (no boucle label) for orphaned triage..."

    # Interactive housekeeping backstop (#357): an unlabelled issue whose
    # boucle/<iid> or boucle/<iid>-<slug> MR is merged is an interactive
    # issue whose merge webhook was missed (or landed before the auto-close).
    # Close it with the shared evidence-gated primitive. Loop-owned issues
    # (bot assigned without a label) are left to their e2e verdict.
    if boucle_issue_owned_by_loop "$IID"; then
      echo "  → #$IID: assigned to the bot — the loop owns it, skipping interactive close"
    else
      MERGED_MR_IID=$(forge_mr_lookup_by_branch "boucle/$IID" merged 2> /dev/null | head -1 || true)
      if [ -n "$MERGED_MR_IID" ]; then
        echo "  → #$IID: merged $(forge_mr_term) !$MERGED_MR_IID on boucle/$IID* — closing interactive issue"
        if boucle_interactive_done "$IID" "$MERGED_MR_IID"; then
          RECOVERED=$((RECOVERED + 1))
          continue
        fi
        echo "  → #$IID: interactive close failed — continuing the sweep" >&2
      fi
    fi

    NOTES=$(forge_issue_notes "$IID")

    # Opt-out tombstone (#124): the human deliberately removed the boucle
    # labels and dispatch posted the <!-- boucle:opt-out --> marker. The
    # issue matches the orphaned-triage profile (triage comment + human
    # reply, no boucle label) by construction — without this guard every
    # doctor sweep would re-appropriate it. The tombstone only guards the
    # unlabeled scan: re-adding boucle:triage or assigning the bot puts
    # the issue back under label-based recovery.
    if echo "$NOTES" | grep -q 'boucle:opt-out'; then
      echo "  → #$IID: boucle:opt-out tombstone present (human left the loop) — skipping"
      continue
    fi

    # Does this issue have any triage comment at all?
    LAST_TRIAGE_NOTE_ID=$(echo "$NOTES" | jq -r '[.[] | select(.body | contains("<!-- boucle:triage"))] | first | .id // 0')
    if [ "$LAST_TRIAGE_NOTE_ID" = "0" ]; then
      # No triage comment — this is a brand-new issue that was never
      # triaged. The dispatch job should pick it up on the next webhook.
      # Skip to avoid re-triaging issues that are mid-dispatch.
      continue
    fi

    # Is there a human reply after the last triage comment? Issue #100:
    # marker-based classification — agent-marker notes are never "human",
    # even when posted from the human's own account in mono-user mode.
    # System notes (label/assignee events) are not replies either.
    HUMAN_REPLY_AFTER_TRIAGE=$(doctor_human_reply_count "$NOTES" "$LAST_TRIAGE_NOTE_ID")
    if [ "$HUMAN_REPLY_AFTER_TRIAGE" -eq 0 ]; then
      echo "  → #$IID: triage comment exists but no human reply — still waiting"
      continue
    fi

    # Orphaned triage detected: triage ran, user replied, but no boucle
    # label was set. Re-trigger triage so the agent can re-read the user's
    # answers and route the issue correctly this time.
    echo "  → #$IID: orphaned triage (triage comment + human reply, no boucle label) — re-triggering"
    if issue_has_active_pipeline "$IID"; then
      echo "  → #$IID: active pipeline already running — skipping re-trigger"
      continue
    fi
    if doctor_should_skip_dedup "$IID"; then
      continue
    fi
    set_boucle_label "$IID" "boucle:triage" "boucle::status::bot"
    chain_to_role "$IID" ""
    doctor_mark_triggered "$IID"
    echo "  → re-triggered triage for #$IID"
    RECOVERED=$((RECOVERED + 1))
  done

  # ── Recover stuck boucle:working / boucle:review / boucle:blocked ──────
  # A worker/reviewer pipeline can be interrupted (runner crash, manual
  # cancel, force-push mid-run) leaving the issue stuck at boucle:working
  # or boucle:review with no active pipeline. The dispatch job does NOT
  # re-route these labels (it only handles triage/todo/needs-info/spec-
  # review), so without this recovery the issue hangs forever. Re-trigger
  # the appropriate role if the label has been stale (configurable via
  # BOUCLE_STALENESS_THRESHOLD, default 300s/5min) with no matching role
  # pipeline currently running.
  echo "Scanning for stuck boucle:working / boucle:review / boucle:blocked issues..."
  STUCK_WORKING=$(doctor_issue_ids "boucle:working" opened)
  STUCK_REVIEW=$(doctor_issue_ids "boucle:review" opened)

  # Stuck blocked issues: a blocked issue whose parent is closed is
  # orphaned — its deps (siblings) will never close. Close it + boucle:done.
  STUCK_BLOCKED=$(doctor_issue_ids "boucle:blocked" opened)
  for IID in $STUCK_BLOCKED; do
    BLOCK_PARENT_IID=$(forge_issue_get "$IID" \
      | jq -r '.description // empty' | awk '/^## Parent issue[[:space:]]*$/{f=1;next}/^## /{f=0}f' | grep -oE '#[0-9]+' | head -1 | tr -d '#')
    if [ -n "$BLOCK_PARENT_IID" ]; then
      PARENT_STATE=$(forge_issue_get "$BLOCK_PARENT_IID" | jq -r '.state // "unknown"')
      if [ "$PARENT_STATE" = "closed" ]; then
        echo "  → #$IID (boucle:blocked): parent #$BLOCK_PARENT_IID closed — closing orphaned sub-issue + boucle:done"
        set_boucle_label "$IID" "boucle:done" "boucle::status::done"
        close_issue "$IID"
        RECOVERED=$((RECOVERED + 1))
        continue
      fi
    fi
  done

  # ── Deferred todo recovery (worker slot freed) ─────────────────────────
  # Only applies when BOUCLE_MAX_PARALLEL_ISSUES is set (> 0).
  MAX_PARALLEL="${BOUCLE_MAX_PARALLEL_ISSUES:-0}"
  if [ "$MAX_PARALLEL" -gt 0 ] 2> /dev/null; then
    WORKING_COUNT=$(forge_issue_count_by_label "boucle:working" opened)
    if [ "$WORKING_COUNT" -lt "$MAX_PARALLEL" ]; then
      TODO_ISSUES=$(doctor_issue_ids "boucle:todo" opened)
      for IID in $TODO_ISSUES; do
        # Re-check working count each iteration (a previous trigger may have flipped it).
        WORKING_COUNT=$(forge_issue_count_by_label "boucle:working" opened)
        if [ "$WORKING_COUNT" -ge "$MAX_PARALLEL" ]; then
          echo "  → slots full again ($WORKING_COUNT/$MAX_PARALLEL) — stopping todo recovery"
          break
        fi
        echo "  → #$IID (boucle:todo): slot available ($WORKING_COUNT/$MAX_PARALLEL) — triggering worker"
        if issue_has_active_pipeline "$IID"; then
          echo "  → #$IID: active pipeline already running — skipping re-trigger"
          continue
        fi
        if doctor_should_skip_dedup "$IID"; then
          continue
        fi
        # File-impact gate: a boucle:todo issue re-triggered by the doctor's
        # capacity scan must not start into a file conflict with an in-flight
        # issue.
        if ! check_file_gate "$IID"; then
          echo "  → #$IID: file-gate blocked — skipping worker trigger"
          continue
        fi
        # Allow-list gate (safety net): the doctor must not start work on
        # an issue whose resolved human reporter is not in
        # BOUCLE_ALLOWED_USERS. Fail-open when the variable is unset.
        if ! check_allow_list_gate "$IID"; then
          echo "doctor: issue #$IID rejected by the allow list — skipping worker re-trigger"
          continue
        fi
        chain_to_role "$IID" "worker"
        doctor_mark_triggered "$IID"
        RECOVERED=$((RECOVERED + 1))
      done
    fi
  fi

  for IID in $STUCK_WORKING $STUCK_REVIEW; do
    # Determine which role to re-trigger based on the label.
    ISSUE_LABELS=$(forge_issue_get "$IID" | jq -r '.labels | map(if type == "string" then . else .name end) | join(",")')
    if echo "$ISSUE_LABELS" | grep -q "boucle:working"; then
      ROLE="worker"
    elif echo "$ISSUE_LABELS" | grep -q "boucle:review"; then
      ROLE="reviewer"
    else
      continue
    fi

    # Check if a MR for this issue was already merged (branch boucle/$IID).
    # If so, chain to post-merge for deploy + e2e verification — do NOT
    # close + boucle:done directly. This happens when a human merged the
    # MR manually (bypassing the merger job) AND the catchup webhook was
    # missed, leaving the issue stuck at working/review forever.
    # Production health is orthogonal to who merged: the merged code is in
    # production and must be verified by e2e, same as an approved merge.
    #
    # BUT: if there is also an OPEN MR with the same branch, the issue was
    # reopened for a new iteration (e.g. human requested changes after
    # approval, or a new MR was created after the first one was merged).
    # In that case, do NOT chain — the open MR is the active work.
    # forge_mr_lookup_by_branch returns only the IID — fetch the full MR
    # via forge_mr_get for .state. GitHub has no state=merged filter (a
    # merged PR surfaces via state=closed + .merged=true), so normalize
    # .merged → "merged" here; on GitHub the closed-MR branch below still
    # recovers the issue (state=closed includes merged PRs).
    MR_MERGED_IID=$(forge_mr_lookup_by_branch "boucle/$IID" merged)
    MR_STATE=""
    if [ -n "$MR_MERGED_IID" ]; then
      MR_STATE=$(forge_mr_get "$MR_MERGED_IID" | jq -r 'if .merged == true then "merged" else .state // empty end')
    fi
    if [ "$MR_STATE" = "merged" ]; then
      MR_OPEN_IID=$(forge_mr_lookup_by_branch "boucle/$IID" opened)
      MR_OPEN_STATE=""
      if [ -n "$MR_OPEN_IID" ]; then
        # GitHub reports .state="open" — normalize to "opened".
        MR_OPEN_STATE=$(forge_mr_get "$MR_OPEN_IID" | jq -r 'if .state == "open" then "opened" else .state // empty end')
      fi
      if [ "$MR_OPEN_STATE" = "opened" ]; then
        echo "  → #$IID ($ROLE): merged MR exists but an open MR also exists — issue reopened for new iteration, skipping post-merge chain"
        # FALL THROUGH (no close, no continue): an open MR means the issue
        # is being worked again, so the re-trigger logic below still
        # applies — the doctor must recover a STUCK worker/reviewer even
        # when a stale closed/merged MR lingers on the same branch. A
        # `continue` here strands the issue at boucle:working forever
        # (consumer 2026-08: a closed MR from a previous iteration
        # blocked re-triggering for hours while the issue occupied the
        # worker slot).
      else
        echo "  → #$IID ($ROLE): MR already merged — chaining to post-merge for e2e verification"
        set_boucle_label "$IID" "boucle:merging" "boucle::status::bot"
        chain_to_role "$IID" "post-merge"
        doctor_mark_triggered "$IID"
        RECOVERED=$((RECOVERED + 1))
        continue
      fi
    fi

    # If the MR is open, approved, and mergeable, trigger the merger
    # instead of re-running the worker/reviewer. This recovers issues
    # stuck at boucle:working/boucle:review where a human already
    # approved the MR natively (the dispatch `approved` case only
    # acts on boucle:approval, so these issues would otherwise loop
    # forever re-running the worker/reviewer).
    MR_OPEN_DATA=""
    MR_OPEN_IID=$(forge_mr_lookup_by_branch "boucle/$IID" opened)
    if [ -n "$MR_OPEN_IID" ]; then
      MR_OPEN_DATA=$(forge_mr_get "$MR_OPEN_IID")
    fi
    if [ -n "$MR_OPEN_DATA" ] && [ "$MR_OPEN_DATA" != "null" ]; then
      MR_OIID=$(echo "$MR_OPEN_DATA" | jq -r '.iid // .number')
      # GitHub PRs expose .mergeable_state (clean/unstable ≈ mergeable,
      # dirty ≈ conflict) — normalize to the GitLab-style statuses the
      # logic below switches on.
      MR_OSTATUS=$(echo "$MR_OPEN_DATA" | jq -r 'if has("mergeable_state") then
                (if .mergeable_state == "clean" or .mergeable_state == "unstable" then "mergeable"
                 elif .mergeable_state == "dirty" then "conflict"
                 else .mergeable_state end)
                else (.detailed_merge_status // .merge_status // "unknown") end')
      # boucle_mr_is_approved is the single definition of the merge gate
      # (native review OR the magic word) — map to 1/0 so the count-based
      # checks and log messages below keep working.
      MR_OAPPROVED=0
      boucle_mr_is_approved "$MR_OIID" && MR_OAPPROVED=1
      # In mono-user mode, there are no formal reviews — the human approves
      # by reacting 👍 on the boucle:approval-request note the reviewer
      # posted on the PR. Poll that note's reactions. The old auto-detect
      # of the PASS verdict merged without a human signal — removed.
      if [ "$MR_OAPPROVED" -eq 0 ] && [ "${BOUCLE_MONO_USER:-false}" = "true" ]; then
        MR_OAPPROVED=$(doctor_mr_approval_emoji "$MR_OIID")
      fi
      if [ "$MR_OAPPROVED" -gt 0 ] && { [ "$MR_OSTATUS" = "mergeable" ] || [ "$MR_OSTATUS" = "unknown" ]; }; then
        # When approved + mergeable: trigger merger directly.
        # When approved + unknown (GitHub hasn't computed mergeable_state
        # yet): trigger merger anyway — it will rebase and check
        # mergeability itself. Skipping here leaves approved PRs stuck
        # forever because the doctor is the only one that polls.
        echo "  → #$IID ($ROLE): MR !$MR_OIID approved ($MR_OAPPROVED) + $MR_OSTATUS — triggering merger"
        set_boucle_label "$IID" "boucle:merging" "boucle::status::bot"
        chain_to_role "$IID" "merger"
        echo "  → triggered merger for #$IID"
        RECOVERED=$((RECOVERED + 1))
        continue
      fi
    fi

    # Also detect closed (non-merged) MRs: the work was abandoned or
    # the user closed the MR rather than merging it. The loop should
    # still settle the issue rather than re-triggering the worker
    # forever (issue #34/#35 — the dispatch's close action now
    # escalates to boucle:human or stays terminal, but the doctor
    # needs to land the issue at boucle:done + close if the MR is
    # already closed at the moment of recovery).
    MR_CLOSED_IID=$(forge_mr_lookup_by_branch "boucle/$IID" closed)
    MR_CLOSED_STATE=""
    if [ -n "$MR_CLOSED_IID" ]; then
      # On GitHub a merged PR also reports .state="closed" — but the
      # merged branch above already handled it (or the open-MR check
      # below distinguishes a reopened iteration), so the net effect
      # (close issue + boucle:done) is the same on both backends.
      MR_CLOSED_STATE=$(forge_mr_get "$MR_CLOSED_IID" | jq -r '.state // empty')
    fi
    if [ "$MR_CLOSED_STATE" = "closed" ]; then
      MR_OPEN_IID=$(forge_mr_lookup_by_branch "boucle/$IID" opened)
      MR_OPEN_STATE=""
      if [ -n "$MR_OPEN_IID" ]; then
        # GitHub reports .state="open" — normalize to "opened".
        MR_OPEN_STATE=$(forge_mr_get "$MR_OPEN_IID" | jq -r 'if .state == "open" then "opened" else .state // empty end')
      fi
      if [ "$MR_OPEN_STATE" = "opened" ]; then
        echo "  → #$IID ($ROLE): closed MR exists but an open MR also exists — issue reopened for new iteration, skipping close"
        # FALL THROUGH (no close, no continue): an open MR means the issue
        # is being worked again, so the re-trigger logic below still
        # applies — the doctor must recover a STUCK worker/reviewer even
        # when a stale closed MR lingers on the same branch. A `continue`
        # here strands the issue at boucle:working forever (consumer
        # 2026-08: a closed MR from a previous iteration blocked
        # re-triggering for hours while the issue occupied the worker
        # slot).
      else
        echo "  → #$IID ($ROLE): MR already closed (non-merged) — closing issue + boucle:done"
        set_boucle_label "$IID" "boucle:done" "boucle::status::done"
        close_issue "$IID"
        RECOVERED=$((RECOVERED + 1))
        continue
      fi
    fi

    # Active-pipeline check: skip if a pipeline with BOUCLE_ISSUE=$IID is
    # already running/pending/created. Replaces the unreliable updated_at
    # proxy (lesson #33).
    if issue_has_active_pipeline "$IID"; then
      echo "  → #$IID ($ROLE): active pipeline already running — skipping re-trigger"
      continue
    fi
    # Staleness backstop: only re-trigger if the issue has been stuck
    # (no active pipeline) for longer than STALENESS. This catches the
    # case where a pipeline finished but the label was never advanced
    # (e.g. runner crashed mid-job before the label write).
    UPDATED_AT=$(forge_issue_get "$IID" | jq -r '.updated_at')
    UPDATED_EPOCH=$(date -d "$UPDATED_AT" +%s 2> /dev/null || echo 0)
    NOW_EPOCH=$(date +%s)
    AGE=$((NOW_EPOCH - UPDATED_EPOCH))
    STALENESS="${BOUCLE_STALENESS_THRESHOLD:-2400}"
    if [ "$AGE" -lt "$STALENESS" ]; then
      echo "  → #$IID ($ROLE): issue updated ${AGE}s ago (< ${STALENESS}s) — may still be processing, skipping"
      continue
    fi
    # Doctor-side dedup: skip if the doctor already triggered this issue
    # within the STALENESS window. Secondary backstop for the case where
    # a triggered pipeline is in `created`/`waiting_for_resource` but the
    # variables API hasn't caught up yet.
    if doctor_should_skip_dedup "$IID"; then
      continue
    fi

    echo "  → #$IID ($ROLE): stuck for ${AGE}s — re-triggering $ROLE"
    chain_to_role "$IID" "$ROLE"
    doctor_mark_triggered "$IID"
    echo "  → re-triggered $ROLE for #$IID"
    RECOVERED=$((RECOVERED + 1))
  done

  # ── Recover stuck boucle:merging issues ──────────────────────────────────
  # The merger can fail mid-run (runner timeout, network "remote end hung
  # up unexpectedly", TLS handshake timeout, runner crash) leaving the issue
  # at boucle:merging with no active pipeline. No other doctor scan covers
  # this label — boucle:working/review scan skips it, boucle:human/approval
  # scan skips it — so the issue hangs at boucle:merging forever, blocking
  # the single merge slot if BOUCLE_MAX_PARALLEL_ISSUES=1. Recovery: if the
  # issue has been stuck at boucle:merging with no active pipeline for
  # longer than STALENESS, re-trigger the merger. The merger is idempotent
  # (rebase + push + merge or MWPS), so a re-trigger is always safe.
  echo "Scanning for stuck boucle:merging issues..."
  STUCK_MERGING=$(doctor_issue_ids "boucle:merging" opened)
  for IID in $STUCK_MERGING; do
    echo "Checking #$IID (boucle:merging) for stuck merger..."
    # Active-pipeline guard: skip if a merger pipeline for this issue is
    # already running/pending/created (the merger may be slow but still
    # in flight — e.g. a long rebase or a slow push on a congested network).
    if issue_has_active_pipeline "$IID"; then
      echo "  → #$IID: active pipeline already running — skipping re-trigger"
      continue
    fi
    # Staleness: only re-trigger if the issue has been stuck (no active
    # pipeline) for longer than the merger timeout + margin. The merger
    # timeout is 10m, so 900s (15 min) gives ample room for a slow merger
    # to complete before the doctor fires a duplicate. The default
    # BOUCLE_STALENESS_THRESHOLD (2400s/40min) is too long for the
    # merger — a mergeable + approved MR should not wait 40 min for
    # recovery.
    UPDATED_AT=$(forge_issue_get "$IID" | jq -r '.updated_at')
    UPDATED_EPOCH=$(date -d "$UPDATED_AT" +%s 2> /dev/null || echo 0)
    NOW_EPOCH=$(date +%s)
    AGE=$((NOW_EPOCH - UPDATED_EPOCH))
    MERGE_STALENESS="${BOUCLE_MERGE_STALENESS_THRESHOLD:-900}"
    if [ "$AGE" -lt "$MERGE_STALENESS" ]; then
      echo "  → #$IID: issue updated ${AGE}s ago (< ${MERGE_STALENESS}s) — may still be processing, skipping"
      continue
    fi
    if doctor_should_skip_dedup "$IID"; then
      continue
    fi
    # Verify the MR still exists and is still mergeable/approved before
    # re-triggering — the human may have closed the MR or revoked approval
    # while the issue sat at boucle:merging. If the MR is gone or not
    # approved, fall back to boucle:human (the merger cannot run without an
    # approved MR).
    MR_IID=$(forge_mr_lookup_by_branch "boucle/$IID" opened)
    if [ -z "$MR_IID" ]; then
      # No OPEN MR is not the same as no MR. The human may have merged it
      # themselves — from the forge UI, or by re-running the merger — and
      # a merged PR is not an open one. Escalating there told the human
      # their completed merge had failed, and parked a shipped issue at
      # boucle:human. Check for a MERGED one before concluding anything.
      MR_MERGED_IID=$(forge_mr_lookup_by_branch "boucle/$IID" merged 2> /dev/null || echo "")
      if [ -n "$MR_MERGED_IID" ]; then
        # ── Post-merge re-chain attempt counter (cap BOUCLE_POST_MERGE_MAX_RETRIES) ──────────
        MAX_RETRIES="${BOUCLE_POST_MERGE_MAX_RETRIES:-3}"
        local retry_count=0 retry_note_id=""
        if command -v forge_issue_notes > /dev/null 2>&1; then
          retry_note_id="$(forge_issue_notes "${IID}" 2> /dev/null | jq -r '[.[] | select((.body // "") | contains("<!-- boucle:post-merge-retry v=1 n="))] | first | .id // empty' 2> /dev/null || true)"
          if [ -n "${retry_note_id}" ] && [ "${retry_note_id}" != "null" ]; then
            retry_count="$(forge_issue_note_get "${IID}" "${retry_note_id}" 2> /dev/null | jq -r '.body // ""' | grep -oE 'n=[0-9]+' | tail -1 | cut -d= -f2 || echo 0)"
            retry_count="${retry_count:-0}"
          fi
        fi
        # `0` DISABLES the cap (the pre-#474 behaviour: re-chain forever).
        # A bare `retry_count -ge MAX_RETRIES` would make `0` the strictest
        # setting instead of the opt-out, escalating on the very first
        # re-chain. A non-numeric value falls back to the default rather
        # than crashing the sweep.
        case "${MAX_RETRIES}" in
          '' | *[!0-9]*) MAX_RETRIES=3 ;;
        esac
        if [ "${MAX_RETRIES}" -gt 0 ] && [ "${retry_count}" -ge "${MAX_RETRIES}" ]; then
          echo "  → #$IID: post-merge already re-chained ${retry_count} times (cap ${MAX_RETRIES}) — escalating to boucle:human (deploy-failure diagnostic)."
          if ! forge_issue_note "$IID" "⚠️ Post-merge re-chain capped at ${MAX_RETRIES} attempts — deploy failure persists. Escalating to boucle:human (deploy-failure diagnostic).$(job_link)"; then
            echo "FAIL: escalation note could not be posted on issue #$IID — NOT escalating (retry instead of muting)." >&2
            exit 1
          fi
          set_boucle_label "$IID" "boucle:human" "boucle::status::human"
          RECOVERED=$((RECOVERED + 1))
          continue
        fi
        echo "  → #$IID: $(forge_mr_ref "$MR_MERGED_IID") is already merged — resuming the loop at post-merge instead of escalating (attempt $((retry_count + 1))/${MAX_RETRIES})"
        # Increment counter and update/create the marker note (one note per
        # issue, updated in place — the counter lives in the note, not in a
        # count of note wording).
        local next_count
        next_count=$((retry_count + 1))
        local marker_body
        marker_body="⚠️ Post-merge re-chain attempt #${next_count}: $(forge_mr_ref "$MR_MERGED_IID") was already merged — the loop is resuming at post-merge (deploy + e2e). Attempt ${next_count}/${MAX_RETRIES}. <!-- boucle:post-merge-retry v=1 n=${next_count} -->"
        if [ -n "${retry_note_id}" ]; then
          forge_issue_note_update "$IID" "${retry_note_id}" "${marker_body}" 2> /dev/null || true
        else
          forge_issue_note "$IID" "${marker_body}" 2> /dev/null || true
        fi
        chain_to_role "$IID" "post-merge"
        doctor_mark_triggered "$IID"
        RECOVERED=$((RECOVERED + 1))
        continue
      fi

      echo "  → #$IID: no open or merged MR found — escalating to boucle:human (merger cannot run)"
      if ! forge_issue_note "$IID" "⚠️ Merger stuck at boucle:merging but no open or merged $(forge_mr_term) found for branch boucle/$IID. Human intervention needed.$(job_link)"; then
        echo "FAIL: escalation note could not be posted on issue #$IID — NOT escalating to boucle:human (retry instead of muting)." >&2
        exit 1
      fi
      set_boucle_label "$IID" "boucle:human" "boucle::status::human"
      RECOVERED=$((RECOVERED + 1))
      continue
    fi
    # Same definition of "approved" the dispatch merge gate uses. This
    # block used to call forge_mr_approvals alone, which counts only
    # NATIVE reviews — so a human who approved the way boucle told them to
    # (replying `approved` on the PR) was reported as "no longer approved"
    # and escalated. On a mono-user install that check can never pass:
    # GitHub refuses to let the PR author approve their own PR.
    APPROVED_COUNT=0
    if boucle_mr_is_approved "$MR_IID" \
      || [ "$(doctor_mr_approval_emoji "$MR_IID")" = "1" ]; then
      APPROVED_COUNT=1
    fi
    if [ "$APPROVED_COUNT" -eq 0 ]; then
      echo "  → #$IID: MR !$MR_IID has no approval (native, magic word or emoji) — escalating to boucle:human (merger cannot run without approval)"
      if ! forge_issue_note "$IID" "⚠️ Merger stuck at boucle:merging but $(forge_mr_ref "$MR_IID") is no longer approved. Human intervention needed.$(job_link)"; then
        echo "FAIL: escalation note could not be posted on issue #$IID — NOT escalating to boucle:human (retry instead of muting)." >&2
        exit 1
      fi
      set_boucle_label "$IID" "boucle:human" "boucle::status::human"
      RECOVERED=$((RECOVERED + 1))
      continue
    fi
    echo "  → #$IID: stuck at boucle:merging for ${AGE}s — re-triggering merger"
    chain_to_role "$IID" "merger"
    doctor_mark_triggered "$IID"
    echo "  → re-triggered merger for #$IID"
    RECOVERED=$((RECOVERED + 1))
  done

  # ── Recover closed issues stuck at non-terminal boucle labels ──────────
  # GitHub auto-closes the issue via commit message (#iid) ~2s after a
  # merge, BEFORE the pull_request closed+merged=true webhook arrives.
  # The dispatch closed-issue guard (exempted for merge) + catchup (no
  # blanket closed-issue guard) handle the immediate case. This scan is
  # the backstop: it catches ANY closed issue with a non-terminal boucle:*
  # label — whether the webhook lost the race, was lost entirely, or a
  # worker ran on a closed issue and created a zombie MR.
  #
  # Recovery depends on the MR state on the boucle/$IID branch:
  #   - merged MR → set boucle:merging, chain to post-merge (e2e
  #     verification — lesson #102: production health is orthogonal to
  #     who merged). The terminal label is applied by e2e, not here.
  #   - open MR (zombie from a worker on a closed issue) → close the
  #     zombie MR, set boucle:done (the work was completed via another
  #     path; the open MR is garbage).
  #   - no MR → set boucle:done (issue closed manually, no MR involved).
  # An open MR coexisting with a merged MR means the issue was reopened
  # for a new iteration — skip (the open MR is the active work).
  echo "Scanning closed issues with non-terminal boucle labels..."
  for LABEL in boucle:triage boucle:needs-info boucle:spec-review \
    boucle:todo boucle:working boucle:review boucle:approval \
    boucle:merging boucle:split boucle:blocked; do
    CLOSED_STUCK=$(doctor_issue_ids "$LABEL" closed)
    for IID in $CLOSED_STUCK; do
      echo "  → #$IID: closed but stuck at $LABEL — recovery"
      # Check for a merged MR on the branch (GitHub auto-close race).
      MR_MERGED_IID=$(forge_mr_lookup_by_branch "boucle/$IID" merged)
      MR_MERGED_STATE=""
      if [ -n "$MR_MERGED_IID" ]; then
        MR_MERGED_STATE=$(forge_mr_get "$MR_MERGED_IID" | jq -r 'if .merged == true then "merged" else .state // empty end')
      fi
      if [ "$MR_MERGED_STATE" = "merged" ]; then
        # An open MR coexisting with a merged MR on a CLOSED issue is a
        # zombie duplicate (stale branch/slug drift, or a worker that ran
        # before the close), NOT a new iteration — the loop never runs on a
        # closed issue (lesson #44). Close it so the forge stays truthful,
        # then still run post-merge/e2e for the merged work (lesson #102).
        # The old "reopened for a new iteration, skipping" no-op stranded the
        # closed issue at a non-terminal label and the zombie MR open forever
        # (observed on a consumer, 2026-12).
        MR_OPEN_IID=$(forge_mr_lookup_by_branch "boucle/$IID" opened)
        MR_OPEN_STATE=""
        if [ -n "$MR_OPEN_IID" ]; then
          MR_OPEN_STATE=$(forge_mr_get "$MR_OPEN_IID" | jq -r 'if .state == "open" then "opened" else .state // empty end')
        fi
        if [ "$MR_OPEN_STATE" = "opened" ]; then
          echo "  → #$IID: merged MR but open zombie MR !${MR_OPEN_IID} on a closed issue — closing it"
          forge_mr_close "$MR_OPEN_IID"
        fi
        # Active-pipeline guard: skip if a post-merge/e2e pipeline is
        # already in flight (the webhook path may have triggered it).
        if issue_has_active_pipeline "$IID"; then
          echo "  → #$IID: active pipeline already running — skipping"
          continue
        fi
        if doctor_should_skip_dedup "$IID"; then
          continue
        fi
        echo "  → #$IID: merged MR — chaining to post-merge for e2e verification"
        set_boucle_label "$IID" "boucle:merging" "boucle::status::bot"
        chain_to_role "$IID" "post-merge"
        doctor_mark_triggered "$IID"
        RECOVERED=$((RECOVERED + 1))
        continue
      fi
      # No merged MR — check for an open zombie MR (worker ran on the
      # closed issue). Close it and set boucle:done.
      ZOMBIE_MR_IID=$(forge_mr_lookup_by_branch "boucle/$IID" opened)
      if [ -n "$ZOMBIE_MR_IID" ]; then
        echo "  → #$IID: closing zombie MR !${ZOMBIE_MR_IID}"
        forge_mr_close "$ZOMBIE_MR_IID"
      fi
      set_boucle_label "$IID" "boucle:done" "boucle::status::done"
      RECOVERED=$((RECOVERED + 1))
    done
  done

  # ── Metrics backstop for closes the webhook did not collect (#229) ─────
  # The dispatch close path is the primary seam; this sweep repairs a close
  # whose webhook was lost or whose publish failed. Bounded look-back and a
  # hard cap — a backlog must not turn a doctor pass into a write storm.
  doctor_metrics_reconcile_closed || true

  # ── Recover boucle:human AND boucle:approval issues with approved MRs ──
  # The reviewer agent may escalate to boucle:human after 3 failed
  # verdict attempts (agent step budget exhausted). But if a human has
  # manually approved the MR, the loop should still merge it — the
  # work is done, it just needs the merger to run. Also scan
  # boucle:approval: a race condition can occur where the human approves
  # the MR BEFORE the reviewer finishes (the dispatch `approved` handler
  # silently skips when the issue is at boucle:review, not boucle:approval).
  # When the reviewer then PASSes and sets boucle:approval, the already-
  # existing approval is stranded — the loop waits for an approval that
  # already happened. This recovery path catches that race.
  # Accept both `mergeable` and `conflict` MRs: the merger handles rebase
  # conflicts by re-triggering the worker (rebase conflict → boucle:todo
  # → worker iteration 1), so triggering the merger on a conflicted MR
  # is safe — it either merges (after successful rebase) or re-runs the
  # worker on fresh $BOUCLE_DEFAULT_BRANCH.
  echo "Scanning boucle:human + boucle:approval issues for approved MRs..."
  RECOVERY_IIDS=""
  for RECOV_LABEL in boucle:human boucle:approval; do
    RECOV_IIDS=$(doctor_issue_ids "$RECOV_LABEL" opened)
    RECOVERY_IIDS="$RECOVERY_IIDS $RECOV_IIDS"
  done

  for IID in $RECOVERY_IIDS; do
    [ -z "$IID" ] && continue
    echo "Checking #$IID (boucle:human/approval) for approved MR..."
    # Find an open MR for this issue (branch boucle/$IID).
    MR_DATA=""
    MR_LOOKUP_IID=$(forge_mr_lookup_by_branch "boucle/$IID" opened)
    if [ -n "$MR_LOOKUP_IID" ]; then
      MR_DATA=$(forge_mr_get "$MR_LOOKUP_IID")
    fi
    if [ -z "$MR_DATA" ] || [ "$MR_DATA" = "null" ]; then
      echo "  → #$IID: no open MR — skipping"
      continue
    fi
    MR_IID=$(echo "$MR_DATA" | jq -r '.iid // .number')
    # GitHub PRs expose .mergeable_state — normalize to the GitLab-style
    # statuses (clean/unstable ≈ mergeable, dirty ≈ conflict) the logic
    # below switches on.
    MR_MERGE_STATUS=$(echo "$MR_DATA" | jq -r 'if has("mergeable_state") then
            (if .mergeable_state == "clean" or .mergeable_state == "unstable" then "mergeable"
             elif .mergeable_state == "dirty" then "conflict"
             else .mergeable_state end)
            else (.detailed_merge_status // .merge_status // "unknown") end')
    # Check approvals on the MR through the single shared definition
    # (native review OR the magic word) — map to 0/1 so the count-based
    # logic and messages keep working.
    APPROVED_COUNT=0
    boucle_mr_is_approved "$MR_IID" && APPROVED_COUNT=1
    # In mono-user mode, the human approves via a forge-appropriate signal
    # on the PR: magic word `approved` (GitHub primary — issue_comment
    # webhook fires reliably, but the doctor backstop catches a missed
    # webhook) or 👍 emoji on the boucle:approval-request note (GitLab
    # primary — emoji webhooks fire reliably). Poll both so a missed
    # webhook on either forge recovers. The old auto-detect of the PASS
    # verdict merged without a human signal — removed.
    # The magic word is handled by boucle_mr_is_approved above, and is NOT
    # gated on mono-user — dispatch's gate is not either, and gating them
    # differently is what let the two drift apart. Only the emoji signal
    # (GitLab primary) remains here: it needs the approval-request note.
    if [ "$APPROVED_COUNT" -eq 0 ]; then
      APPROVED_COUNT=$(doctor_mr_approval_emoji "$MR_IID")
    fi
    # Guard: if the merger already escalated a SEMANTIC merge conflict on
    # this issue (boucle_escalate_merge_conflict posts a note with "Merge
    # conflict — human intervention required" and sets boucle:human), do
    # NOT re-trigger the merger — it will reproduce the same conflict.
    # The human must resolve it manually (the escalation note gives them
    # options). Without this check, the doctor re-triggers the merger
    # every run (10 min) for a conflicted MR at boucle:human, producing
    # an infinite loop of duplicate merge-conflict notes (a consumer
    # 2026-08, issue #62: 100+ duplicate notes in ~15 hours).
    ESCALATION_NOTES=$(forge_issue_notes "$IID" 2> /dev/null \
      | jq -r '[.[] | select(.body | test("Merge conflict — human intervention required"))] | length' 2> /dev/null || echo 0)
    if [ "$ESCALATION_NOTES" -gt 0 ]; then
      echo "  → #$IID: merger already escalated a merge conflict ($ESCALATION_NOTES note(s)) — human must resolve, skipping"
      continue
    fi
    if [ "$APPROVED_COUNT" -gt 0 ] && { [ "$MR_MERGE_STATUS" = "mergeable" ] || [ "$MR_MERGE_STATUS" = "conflict" ] || [ "$MR_MERGE_STATUS" = "unknown" ]; }; then
      echo "  → #$IID: MR !$MR_IID is approved ($APPROVED_COUNT) + $MR_MERGE_STATUS — triggering merger"
      set_boucle_label "$IID" "boucle:merging" "boucle::status::bot"
      chain_to_role "$IID" "merger"
      echo "  → triggered merger for #$IID"
      RECOVERED=$((RECOVERED + 1))
    elif [ "$APPROVED_COUNT" -gt 0 ] && [ "$MR_MERGE_STATUS" != "mergeable" ] && [ "$MR_MERGE_STATUS" != "unknown" ]; then
      # Approved but NOT mergeable (conflict/checking/blocked). Trigger
      # the merger anyway: it will rebase onto fresh $BOUCLE_DEFAULT_BRANCH.
      # On conflict the merger reverts to boucle:todo + worker (iter 1) to
      # regenerate the MR. Without this, an approved MR with conflicts
      # at boucle:approval/boucle:human hangs forever — no other path
      # triggers the merger for these labels.
      echo "  → #$IID: MR !$MR_IID approved ($APPROVED_COUNT) but not mergeable ($MR_MERGE_STATUS) — triggering merger to rebase/recover"
      set_boucle_label "$IID" "boucle:merging" "boucle::status::bot"
      chain_to_role "$IID" "merger"
      echo "  → triggered merger for #$IID (recovery path)"
      RECOVERED=$((RECOVERED + 1))
    else
      echo "  → #$IID: MR !$MR_IID status=$MR_MERGE_STATUS, approvals=$APPROVED_COUNT — not ready, skipping"
    fi
  done

  # ── Split-parent cascade ────────────────────────────────────────────────
  # Also check boucle:split parents: close the parent when all its
  # sub-issues are closed. This is the fallback cascade for sub-issues
  # closed via MR merge (Closes #N) where the deploy-triggered e2e
  # had no BOUCLE_ISSUE context and maybe_close_parent() never ran.
  SPLIT_PARENTS=$(doctor_issue_ids "boucle:split" opened)

  for IID in $SPLIT_PARENTS; do
    echo "Checking #$IID (boucle:split) for parent-close cascade..."
    # Check children via the work-items hierarchy API (source of truth).
    CHILDREN_DATA=$(get_work_item_children "$IID")
    SIBLING_IIDS=$(echo "$CHILDREN_DATA" | jq -r '[.[].iid] | join(",")' 2> /dev/null)
    if [ -z "$SIBLING_IIDS" ]; then
      # No children via hierarchy API — fall back to legacy marker comment.
      NOTES=$(forge_issue_notes "$IID")
      SIBLING_IIDS=$(echo "$NOTES" | jq -r '[.[] | select(.body | contains("<!-- boucle:split-parent"))] | first | .body // empty' | grep -oE 'iids=[0-9,]+' | cut -d= -f2)
      if [ -z "$SIBLING_IIDS" ]; then
        # No legacy marker — fall back to REST issue links API.
        echo "  → #$IID: no children via hierarchy API and no split-parent marker — checking REST links..."
        # forge_issue_links returns a JSON array on both backends
        # (GitHub always [] — sub-issues use the hierarchy API).
        LINKS_DATA=$(forge_issue_links "$IID")
        SIBLING_IIDS=$(echo "$LINKS_DATA" | jq -r '[.[] | select(.iid != null) | .iid] | join(",")')
        if [ -z "$SIBLING_IIDS" ]; then
          echo "  → #$IID: no children, no marker, and no REST links — skipping"
          continue
        fi
        echo "  → #$IID: found siblings $SIBLING_IIDS via REST links fallback"
        # REST links fallback: check each sibling individually.
        ALL_CLOSED=true
        for SIB in $(echo "$SIBLING_IIDS" | tr ',' ' '); do
          SIB_STATE=$(forge_issue_get "$SIB" | jq -r '.state // "unknown"')
          if [ "$SIB_STATE" != "closed" ]; then
            echo "  → #$IID: sibling #$SIB is $SIB_STATE — parent stays open"
            ALL_CLOSED=false
            break
          fi
        done
        if [ "$ALL_CLOSED" = "true" ]; then
          echo "  → #$IID: all sub-issues closed — closing parent"
          close_issue "$IID"
          RECOVERED=$((RECOVERED + 1))
        fi
        continue
      fi
      echo "  → #$IID: found siblings $SIBLING_IIDS via legacy split-parent marker"
      # Legacy marker fallback: check each sibling individually.
      ALL_CLOSED=true
      for SIB in $(echo "$SIBLING_IIDS" | tr ',' ' '); do
        SIB_STATE=$(forge_issue_get "$SIB" | jq -r '.state // "unknown"')
        if [ "$SIB_STATE" != "closed" ]; then
          echo "  → #$IID: sibling #$SIB is $SIB_STATE — parent stays open"
          ALL_CLOSED=false
          break
        fi
      done
      if [ "$ALL_CLOSED" = "true" ]; then
        echo "  → #$IID: all sub-issues closed — closing parent"
        close_issue "$IID"
        RECOVERED=$((RECOVERED + 1))
      fi
      continue
    fi

    # Hierarchy API path: children response includes .state directly.
    OPEN_COUNT=$(echo "$CHILDREN_DATA" | jq '[.[] | select(.state != "closed")] | length' 2> /dev/null || echo 1)
    if [ "${OPEN_COUNT:-1}" -eq 0 ]; then
      echo "  → #$IID: all sub-issues closed — closing parent"
      close_issue "$IID"
      RECOVERED=$((RECOVERED + 1))
    else
      OPEN_IIDS=$(echo "$CHILDREN_DATA" | jq -r '[.[] | select(.state != "closed") | .iid] | join(",")')
      echo "  → #$IID: open sub-issue(s) #$OPEN_IIDS — parent stays open"
    fi
  done

  # ── Scheduled maintenance issues (#39) ─────────────────────────────────
  # Opt-in. Turns the doctor from purely inward-facing (healing state) into
  # an entry point that can also produce work.
  boucle_schedules_run || true

  # ── Gated rollback trigger (#194) ───────────────────────────────────────
  # Ops profile only. The doctor POLLS the human's 👍 on a rollback offer and
  # hands the escalation to the ops-rollback job; that job holds the
  # credential and re-verifies the reaction itself. Fail-open: a poll that
  # cannot read the forge must never break the doctor's other recoveries.
  ops_rollback_doctor_chain || true

  # ── Retro trigger (#139) ────────────────────────────────────────────────
  # Periodic dogfood self-improvement: chain the retro stage when the window
  # threshold is reached (X merged PRs or Y days). The retro stage re-checks
  # the threshold under resource_group boucle-retro, so a stale decision here
  # can never double-fire.
  boucle_retro_doctor_chain || true

  # ── Stale branch cleanup (backstop) ─────────────────────────────────────
  boucle_doctor_branch_cleanup
  RECOVERED=$((RECOVERED + CLEANUP_COUNT))

  # ── Status board (#36) ─────────────────────────────────────────────────
  # The sweep already holds the data; rendering it costs one read and, when
  # nothing moved, zero writes.
  boucle_board_upsert || true

  echo "Doctor complete. Recovered $RECOVERED orphaned issue(s)."
}

# ── Opportunistic sweep: the doctor on events, not on a schedule ───────
#
# Measured on the engine's own GitHub workflow over 20 days (187 scheduled
# runs): `*/10 * * * *` asks for 144 firings a day, GitHub delivers 9.3 —
# a 6.5% delivery rate, median gap 54 min, p90 4.5 h, worst 5.7 days. The
# delivered minutes are spread flat across all six /10 buckets, which rules
# out the usual "move the cron off the top of the hour" advice: the firings
# are not arriving late, they are not arriving.
#
# A webhook does arrive — the loop already stakes everything else on that.
# So run the sweep at the end of dispatch, rate-limited. It reads the right
# way round, too: a board needs sweeping when something is happening to it,
# and a repository with no events has nothing to recover. It costs no new
# run in the Actions tab and no new job in the pipeline — one more step in
# a job that is already booted, with the forge context already loaded.
#
# The schedule stays, as the backstop it actually is.
#
# Why the stamp lives in a forge CI variable and not $BOUCLE_STATE_CACHE:
# that cache is under $HOME on a GitHub-hosted runner, which is ephemeral,
# and actions/cache is wired for the worker job only. The doctor's own
# fingerprint and dedup markers already degrade to "never found" there —
# documented above as deliberate. A rate limit that never persists is not a
# rate limit, so this one goes where bin/update keeps BOUCLE_VERSION.

# boucle_doctor_on_dispatch_enabled
#
#   auto (default) — on for GitHub, off for GitLab. GitHub's delivery rate
#     is the measurement above. For GitLab there is no equivalent
#     measurement in hand, and the 10-minute schedule is the documented
#     design there, so `auto` does NOT turn it on: an unmeasured default is
#     a guess wearing a default's clothes. A GitLab consumer who measures
#     the same shortfall flips the variable.
#   true / false   — force, either way. Anything else reads as auto.
boucle_doctor_on_dispatch_enabled() {
  case "$(printf '%s' "${BOUCLE_DOCTOR_ON_DISPATCH:-auto}" | tr '[:upper:]' '[:lower:]')" in
    true) return 0 ;;
    false) return 1 ;;
    *) [ "${BOUCLE_FORGE:-gitlab}" = "github" ] ;;
  esac
}

# boucle_doctor_sweep_interval — minimum seconds between opportunistic
# sweeps. Defaults to 600: the cadence the cron asks for and does not get.
# A non-numeric override falls back rather than disabling the rate limit.
boucle_doctor_sweep_interval() {
  local v="${BOUCLE_DOCTOR_ON_DISPATCH_INTERVAL:-600}"
  case "$v" in
    '' | *[!0-9]*) v=600 ;;
  esac
  printf '%s' "$v"
}

# boucle_ci_doctor_opportunistic — the dispatch-time entry point.
#
# Fail-open throughout: this runs inside the loop's most critical job, and
# nothing here is worth breaking dispatch for.
boucle_ci_doctor_opportunistic() {
  set +o pipefail
  if ! boucle_doctor_on_dispatch_enabled; then
    echo "doctor-opportunistic: off (BOUCLE_DOCTOR_ON_DISPATCH=${BOUCLE_DOCTOR_ON_DISPATCH:-auto}, forge=${BOUCLE_FORGE:-gitlab})"
    return 0
  fi

  local interval now last age
  interval=$(boucle_doctor_sweep_interval)
  now=$(date +%s)
  last=$(forge_ci_var_get BOUCLE_DOCTOR_LAST_SWEEP 2> /dev/null | tr -dc '0-9' || true)
  [ -n "$last" ] || last=0
  age=$((now - last))
  # A stamp from the future — clock skew, a hand-edited variable — must not
  # park the sweep until the future catches up.
  [ "$age" -lt 0 ] && age="$interval"
  if [ "$age" -lt "$interval" ]; then
    echo "doctor-opportunistic: last sweep ${age}s ago (< ${interval}s) — skipping"
    return 0
  fi

  # Stamp BEFORE sweeping, not after. A webhook storm runs dispatch jobs
  # concurrently, and stamping after would let every one of them sweep.
  # A sweep lost to a crash costs one interval; the schedule is still there.
  forge_ci_var_set BOUCLE_DOCTOR_LAST_SWEEP "$now" false false || true

  # The stamp is a LEASE, and we sweep only if we hold it. Read it back and
  # compare to what we just wrote:
  #
  #   equal     — we hold it. Sweep.
  #   different — a concurrent dispatch stamped after us and is sweeping.
  #               Stand down; two sweeps of the same board is waste.
  #   empty     — the write did not land at all. forge_ci_var_set is
  #               fire-and-forget by contract (every forge_* call is
  #               best-effort so a transient API error never kills the
  #               loop), so a bot token that cannot write forge variables
  #               fails here in total silence.
  #
  # That last case is not hypothetical: it is what the first production run
  # of this feature did. Without a lease, "the write silently failed" means
  # the rate limit is dead and EVERY dispatch sweeps — unbounded runner time
  # on a busy repo, and invisible in the logs because each sweep looks
  # healthy. Refusing to sweep is the safe degradation: it falls back to the
  # schedule, which is exactly the behaviour that existed before this
  # feature, instead of falling back to something more expensive than
  # either. Loudly, so the cause is fixable rather than mysterious.
  local stamped
  stamped=$(forge_ci_var_get BOUCLE_DOCTOR_LAST_SWEEP 2> /dev/null | tr -dc '0-9' || true)
  if [ -z "$stamped" ]; then
    echo "doctor-opportunistic: WARN — BOUCLE_DOCTOR_LAST_SWEEP did not persist (wrote '$now', read back nothing). Without it there is no rate limit, so the sweep is SKIPPED rather than run on every dispatch; recovery falls back to the schedule. Fix: let the bot token write forge variables (the same permission bin/update needs for BOUCLE_VERSION)." >&2
    return 0
  fi
  if [ "$stamped" != "$now" ]; then
    echo "doctor-opportunistic: another dispatch holds the lease (read back '$stamped', wrote '$now') — standing down"
    return 0
  fi

  if [ "$last" -eq 0 ]; then
    echo "doctor-opportunistic: no sweep recorded yet — sweeping"
  else
    echo "doctor-opportunistic: last sweep ${age}s ago (>= ${interval}s) — sweeping"
  fi
  boucle_ci_doctor
}
# ── Ops audit (#203) ─────────────────────────────────────────────────────────
# The ops profile is fail-closed: doctor --audit and bin/setup share the SAME
# findings here, so the wording cannot drift between the install and the
# health check. Each finding is a TSV line: severity, title, remedy.
# Environment-derived findings never touch the network; forge-derived
# findings run only when a project is reachable and simply stay silent when
# the forge cannot be read (a transport failure is not evidence of a defect).

ops_audit_is_ops() {
  [ "${BOUCLE_PROFILE:-}" = "ops" ]
}

# ops_audit_env_findings — read-only checks of the CI configuration.
ops_audit_env_findings() {
  ops_audit_is_ops || return 0
  local pattern="${BOUCLE_RELEASE_TAG_PATTERN:-}"
  if [ -z "$pattern" ]; then
    printf '%s\t%s\t%s\n' \
      "ADVISORY" \
      "BOUCLE_RELEASE_TAG_PATTERN is unset — the ops lane falls back to 'v*'" \
      "Set BOUCLE_RELEASE_TAG_PATTERN=v* (or a narrower disjoint glob) explicitly."
  elif ! ops_release_pattern_is_safe "$pattern"; then
    printf '%s\t%s\t%s\n' \
      "BLOCKER" \
      "BOUCLE_RELEASE_TAG_PATTERN='$pattern' would also match boucle/*/discarded-*" \
      "Choose a release pattern disjoint from the worker's force-pushed tags; otherwise protected tags block discarded-tag cleanup."
  fi
  case "${BOUCLE_AUTOMERGE_ENABLED:-false}" in
    true | TRUE | 1 | yes | on)
      printf '%s\t%s\t%s\n' \
        "BLOCKER" \
        "BOUCLE_AUTOMERGE_ENABLED=true" \
        "Set BOUCLE_AUTOMERGE_ENABLED=false; the ops profile never auto-merges."
      ;;
  esac
  if [ "${BOUCLE_UPDATE_DISABLE:-false}" != "true" ]; then
    printf '%s\t%s\t%s\n' \
      "BLOCKER" \
      "BOUCLE_UPDATE_DISABLE is not 'true'" \
      "Set BOUCLE_UPDATE_DISABLE=true; engine self-update MUST stay off on an ops consumer."
  fi
  if [ -z "${BOUCLE_OPS_RUNS_ON:-}" ]; then
    printf '%s\t%s\t%s\n' \
      "BLOCKER" \
      "BOUCLE_OPS_RUNS_ON is unset" \
      "Pass --ops-runner-tag <tag> or set BOUCLE_OPS_RUNS_ON; ops jobs have no hosted fallback."
  fi
  if [ -z "${BOUCLE_OPS_RUNNER_IP:-}" ]; then
    printf '%s\t%s\t%s\n' \
      "BLOCKER" \
      "BOUCLE_OPS_RUNNER_IP is unset" \
      "Pass --ops-runner-ip <ip> or set BOUCLE_OPS_RUNNER_IP; authorized_keys from= needs it."
  fi
  return 0
}

# _ops_gitlab_default_branch — resolve the default branch from the project API.
_ops_gitlab_default_branch() {
  local project="${BOUCLE_PROJECT_ID:-}" host="${BOUCLE_FORGE_HOST:-gitlab.example.com}"
  [ -n "$project" ] || return 1
  glab api --hostname "$host" "/projects/$project" 2> /dev/null | jq -r '.default_branch // empty'
}

# _ops_github_api <path> [stderr-file] — read-only gh API call.
_ops_github_api() {
  local path="$1" err="${2:-/dev/null}" project="${BOUCLE_PROJECT_ID:-}"
  [ -n "$project" ] || return 1
  GH_TOKEN="${BOUCLE_TOKEN:-}" gh api "/repos/$project$path" 2> "$err"
}

# _ops_is_403 <stderr-file> — true when the API denied the feature.
_ops_is_403() {
  local err="${1:-}"
  [ -n "$err" ] && grep -qE 'HTTP 403|403 Forbidden|Resource not accessible' "$err" 2> /dev/null
}

# _ops_github_login_is_valid <login> — GitHub login grammar: 1 to 39 letters,
# digits and single hyphens, never starting or ending with a hyphen.
_ops_github_login_is_valid() {
  local login="${1:-}"
  [ "${#login}" -ge 1 ] && [ "${#login}" -le 39 ] || return 1
  case "$login" in
    -* | *- | *--*) return 1 ;;
  esac
  printf '%s' "$login" | grep -qE '^[A-Za-z0-9-]+$'
}

# _ops_github_user_id <login> [stderr-file] — resolve a login to its numeric id
# with GET /users/<login>; prints nothing when the login does not resolve.
_ops_github_user_id() {
  local login="${1:-}" err="${2:-/dev/null}" id
  [ -n "$login" ] || return 0
  id="$(GH_TOKEN="${BOUCLE_TOKEN:-}" gh api "/users/$login" 2> "$err" \
    | jq -r '.id // empty' 2> /dev/null || true)"
  case "$id" in
    '' | *[!0-9]*) return 0 ;;
  esac
  printf '%s\n' "$id"
}

# _ops_github_authenticated_login — the identity behind the bot token, asked
# of the forge; never inferred from a configured string.
_ops_github_authenticated_login() {
  GH_TOKEN="${BOUCLE_TOKEN:-}" gh api user --jq .login 2> /dev/null || true
}

# ops_audit_forge_findings — check protected tag, branch push level and
# environment-scoped key. Silent when the forge cannot be read.
ops_audit_forge_findings() {
  ops_audit_is_ops || return 0
  local project="${BOUCLE_PROJECT_ID:-}"
  [ -n "$project" ] || return 0
  local pattern
  pattern="$(ops_release_tag_pattern 2> /dev/null || printf 'v*')"
  if [ "${BOUCLE_FORGE:-gitlab}" = "github" ]; then
    local err tmp rulesets id found=0 levels no_bypass=0 other_bypass=0
    local actor="" actor_id="" var_out var_err auth_login
    tmp="$(mktemp)" || return 0
    if ! rulesets="$(_ops_github_api "/rulesets" "$tmp")"; then
      if _ops_is_403 "$tmp"; then
        printf '%s\t%s\t%s\n' \
          "BLOCKER" \
          "GitHub tag rulesets are unavailable on this plan" \
          "Use GitHub Team, or make the repository public."
      fi
      rm -f "$tmp"
      return 0
    fi
    rm -f "$tmp"

    # The release actor is read from the repository variable, never from the
    # environment of the audit: that variable is the value the workflow sees.
    # A 404 is evidence that it is unset; any other read failure is a
    # transport or permission problem, not evidence of a defect.
    var_err="$(mktemp)" || return 0
    if var_out="$(GH_TOKEN="${BOUCLE_TOKEN:-}" gh variable get BOUCLE_OPS_RELEASE_ACTOR --repo "$project" 2> "$var_err")"; then
      actor="$(printf '%s' "$var_out" | tr -d '\r\n')"
    elif ! grep -qiE 'HTTP 404|Not Found' "$var_err" 2> /dev/null; then
      rm -f "$var_err"
      return 0
    fi
    rm -f "$var_err"
    if [ -z "$actor" ]; then
      printf '%s\t%s\t%s\n' \
        "BLOCKER" \
        "BOUCLE_OPS_RELEASE_ACTOR is unset on this GitHub repository" \
        "Pass --ops-release-actor <GitHub login>, the account allowed to create release tags: without a bypass actor nobody can create a release tag and ops-apply can never start."
    elif ! _ops_github_login_is_valid "$actor"; then
      printf '%s\t%s\t%s\n' \
        "BLOCKER" \
        "BOUCLE_OPS_RELEASE_ACTOR='$actor' is not a GitHub login" \
        "Pass --ops-release-actor <login>: letters, digits and single hyphens, 1 to 39 characters, no leading or trailing hyphen."
    else
      actor_id="$(_ops_github_user_id "$actor" 2> /dev/null || true)"
      if [ -z "$actor_id" ]; then
        printf '%s\t%s\t%s\n' \
          "BLOCKER" \
          "BOUCLE_OPS_RELEASE_ACTOR='$actor' does not resolve to a GitHub user" \
          "Pass --ops-release-actor <login> with the account allowed to create release tags; check the spelling with GET /users/$actor."
      fi
    fi

    for id in $(printf '%s' "$rulesets" | jq -r '.[] | select(.target == "tag") | .id' 2> /dev/null); do
      local one
      one="$(_ops_github_api "/rulesets/$id" 2> /dev/null || true)"
      [ -n "$one" ] || continue
      if printf '%s' "$one" | jq -e --arg ref "refs/tags/$pattern" \
        '.enforcement == "active"
         and ((.conditions.ref_name.include // []) | index($ref) != null)
         and ((.rules // []) | map(.type) | index("creation") != null)' > /dev/null 2>&1; then
        levels=$(printf '%s' "$one" | jq -r '(.bypass_actors // []) | length' 2> /dev/null || echo 1)
        if [ "${levels:-1}" = "0" ]; then
          no_bypass=1
        elif [ -z "$actor_id" ]; then
          : # the unset/invalid actor above is the actionable blocker
        elif printf '%s' "$one" | jq -e --argjson aid "$actor_id" \
          '((.bypass_actors // []) | length == 1)
           and (.bypass_actors[0].actor_id == $aid)
           and (.bypass_actors[0].actor_type == "User")
           and (.bypass_actors[0].bypass_mode == "always")' > /dev/null 2>&1; then
          found=1
        else
          other_bypass=1
        fi
      fi
    done
    if [ "$no_bypass" -eq 1 ]; then
      printf '%s\t%s\t%s\n' \
        "BLOCKER" \
        "release tags matching '$pattern' have a tag ruleset with no bypass actor: nobody can create a release tag" \
        "Re-run bin/setup --profile ops --ops-release-actor '$actor' so the creation rule bypasses exactly that account."
    fi
    if [ "$other_bypass" -eq 1 ]; then
      printf '%s\t%s\t%s\n' \
        "BLOCKER" \
        "release tags matching '$pattern' bypass to an identity other than the configured release actor '$actor'" \
        "Re-run bin/setup --profile ops --ops-release-actor '$actor' to make exactly that account the only bypass actor."
    fi
    if [ -n "$actor_id" ] && [ "$found" -ne 1 ] && [ "$no_bypass" -eq 0 ] && [ "$other_bypass" -eq 0 ]; then
      printf '%s\t%s\t%s\n' \
        "BLOCKER" \
        "release tags matching '$pattern' are not protected for release actor '$actor'" \
        "Re-run bin/setup --profile ops --ops-release-actor '$actor' to create the tag ruleset with the creation rule and that User bypass actor."
    fi

    if [ -n "$actor_id" ]; then
      auth_login="$(_ops_github_authenticated_login)"
      if [ -n "$auth_login" ] && [ "$(printf '%s' "$auth_login" | tr '[:upper:]' '[:lower:]')" = "$(printf '%s' "$actor" | tr '[:upper:]' '[:lower:]')" ]; then
        printf '%s\t%s\t%s\n' \
          "ADVISORY" \
          "BOUCLE_OPS_RELEASE_ACTOR '$actor' is also the loop's own account on this installation" \
          "The tag rule does not hold the loop back: the loop can create release tags. On a single-account installation this is the design; otherwise name a dedicated releaser with --ops-release-actor."
      fi
    fi

    local branch="${BOUCLE_DEFAULT_BRANCH:-}"
    if [ -z "$branch" ]; then
      branch="$(_ops_github_api "" 2> /dev/null | jq -r '.default_branch // "main"' 2> /dev/null || echo "main")"
    fi
    local protection
    if ! protection="$(_ops_github_api "/branches/$branch/protection" 2> /dev/null)"; then
      printf '%s\t%s\t%s\n' \
        "BLOCKER" \
        "default branch '$branch' allows Developer push" \
        "Enable branch protection requiring a pull request review and forbidding direct pushes."
    elif ! printf '%s' "$protection" | jq -e '.required_pull_request_reviews != null' > /dev/null 2>&1; then
      printf '%s\t%s\t%s\n' \
        "BLOCKER" \
        "default branch '$branch' allows Developer push" \
        "Enable branch protection requiring a pull request review and forbidding direct pushes."
    fi

    local env envs missing=""
    envs="$(_ops_github_api "/environments" 2> /dev/null || true)"
    if [ -n "$envs" ]; then
      for env in ops-observe ops-apply-staging ops-apply-production; do
        if ! printf '%s' "$envs" | jq -e --arg e "$env" '(.environments // []) | map(select(.name == $e)) | length > 0' > /dev/null 2>&1; then
          missing="${missing:+$missing, }$env"
        elif ! GH_TOKEN="${BOUCLE_TOKEN:-}" gh secret list --repo "$project" --env "$env" 2> /dev/null | awk '{print $1}' | grep -qx 'BOUCLE_OPS_SSH_KEY'; then
          missing="${missing:+$missing, }$env"
        fi
      done
      [ -z "$missing" ] || printf '%s\t%s\t%s\n' \
        "BLOCKER" \
        "BOUCLE_OPS_SSH_KEY is not scoped to every ops environment ($missing)" \
        "Store it as an environment secret in ops-observe, ops-apply-staging and ops-apply-production."
    fi
    return 0
  fi

  # GitLab
  local tags branch_json vars default_branch push_levels
  tags="$(glab api --hostname "${BOUCLE_FORGE_HOST:-gitlab.example.com}" "/projects/$project/protected_tags?per_page=100" 2> /dev/null || true)"
  if [ -n "$tags" ]; then
    if ! printf '%s' "$tags" | jq -e --arg p "$pattern" \
      '.[] | select(.name == $p) | (.create_access_levels // []) | length > 0
       and all(.access_level >= 40)' > /dev/null 2>&1; then
      printf '%s\t%s\t%s\n' \
        "BLOCKER" \
        "release tags matching '$pattern' are not protected against the bot" \
        "Create a protected tag '$pattern' with create access Maintainer (40)."
    fi
  fi
  default_branch="${BOUCLE_DEFAULT_BRANCH:-$(_ops_gitlab_default_branch 2> /dev/null || true)}"
  [ -n "$default_branch" ] || default_branch="main"
  branch_json="$(glab api --hostname "${BOUCLE_FORGE_HOST:-gitlab.example.com}" "/projects/$project/protected_branches/$default_branch" 2> /dev/null || true)"
  if [ -z "$branch_json" ]; then
    printf '%s\t%s\t%s\n' \
      "BLOCKER" \
      "default branch '$default_branch' allows Developer push" \
      "Protect it with push access Maintainer (40) and merge access Developer (30)."
  else
    push_levels="$(printf '%s' "$branch_json" | jq -r '[.push_access_levels[]?.access_level] | min // 0' 2> /dev/null || echo 0)"
    if [ "${push_levels:-0}" -lt 40 ]; then
      printf '%s\t%s\t%s\n' \
        "BLOCKER" \
        "default branch '$default_branch' allows Developer push" \
        "Protect it with push access Maintainer (40) and merge access Developer (30)."
    fi
  fi
  vars="$(glab api --hostname "${BOUCLE_FORGE_HOST:-gitlab.example.com}" "/projects/$project/variables?per_page=100" 2> /dev/null || true)"
  if [ -n "$vars" ]; then
    local env missing=""
    for env in ops-observe ops-apply-staging ops-apply-production; do
      if ! printf '%s' "$vars" | jq -e --arg e "$env" \
        '.[] | select(.key == "BOUCLE_OPS_SSH_KEY" and .environment_scope == $e)' > /dev/null 2>&1; then
        missing="${missing:+$missing, }$env"
      fi
    done
    if [ -z "$missing" ] && printf '%s' "$vars" | jq -e \
      '.[] | select(.key == "BOUCLE_OPS_SSH_KEY" and (.environment_scope == "*" or .environment_scope == ""))' > /dev/null 2>&1; then
      missing="an unscoped BOUCLE_OPS_SSH_KEY"
    fi
    [ -z "$missing" ] || printf '%s\t%s\t%s\n' \
      "BLOCKER" \
      "BOUCLE_OPS_SSH_KEY is not scoped to every ops environment ($missing)" \
      "Store it as a masked variable scoped to ops-observe, ops-apply-staging and ops-apply-production only."
  fi
  return 0
}

# ops_preflight_reasons — the fail-closed gates of bin/setup --profile ops.
# Prints one human-readable reason per line. Nothing is provisioned when the
# list is non-empty. The gates are intentionally independent: two violations
# MUST both be named. The release-actor gate is GitHub-only and skipped by a
# dry run, which plans the run instead and lets the audit report the gap.
ops_preflight_reasons() {
  ops_audit_is_ops || return 0
  local pattern
  pattern="$(ops_release_tag_pattern 2> /dev/null || printf 'v*')"
  if [ -z "${BOUCLE_OPS_RUNS_ON:-}" ]; then
    printf '%s\n' "BOUCLE_OPS_RUNS_ON is unset — pass --ops-runner-tag <tag>; ops jobs never fall back to a hosted runner."
  fi
  case "${BOUCLE_AUTOMERGE_ENABLED:-false}" in
    true | TRUE | 1 | yes | on)
      printf '%s\n' "BOUCLE_AUTOMERGE_ENABLED=true — the ops profile refuses to auto-merge production changes; set it to false."
      ;;
  esac
  if ! ops_release_pattern_is_safe "$pattern"; then
    printf '%s\n' "BOUCLE_RELEASE_TAG_PATTERN='$pattern' would also match boucle/*/discarded-* — choose a pattern disjoint from the worker's force-pushed tags."
  fi
  if [ "${BOUCLE_FORGE:-gitlab}" = "github" ]; then
    if [ "${DRY_RUN:-false}" != "true" ]; then
      local actor="${BOUCLE_OPS_RELEASE_ACTOR:-}"
      if [ -z "$actor" ]; then
        printf '%s\n' "BOUCLE_OPS_RELEASE_ACTOR is unset — pass --ops-release-actor <GitHub login>, the only account allowed to create release tags. Without that User bypass actor nobody can create a release tag and ops-apply can never start. On a single-account installation name your own account; where the loop has its own account, name the person who releases, never the loop's account."
      elif ! _ops_github_login_is_valid "$actor"; then
        printf '%s\n' "BOUCLE_OPS_RELEASE_ACTOR='$actor' is not a GitHub login — pass --ops-release-actor <login>: letters, digits and single hyphens, 1 to 39 characters, no leading or trailing hyphen."
      else
        local actor_err actor_id
        actor_err="$(mktemp 2> /dev/null || true)"
        actor_id="$(_ops_github_user_id "$actor" "${actor_err:-/dev/null}")"
        if [ -z "$actor_id" ]; then
          printf '%s\n' "BOUCLE_OPS_RELEASE_ACTOR='$actor' does not resolve to a GitHub user — pass --ops-release-actor <login>, the only account allowed to create release tags (GET /users/$actor failed)."
        fi
        if [ -n "$actor_err" ]; then
          rm -f "$actor_err"
        fi
      fi
    fi
    local err
    err="$(mktemp)" || return 0
    if ! _ops_github_api "/environments" "$err" > /dev/null; then
      if _ops_is_403 "$err"; then
        printf '%s\n' "GitHub environments are unavailable on this plan — use GitHub Team, or make the repository public."
      fi
    fi
    if ! _ops_github_api "/rulesets" "$err" > /dev/null; then
      if _ops_is_403 "$err"; then
        printf '%s\n' "GitHub tag rulesets are unavailable on this plan — use GitHub Team, or make the repository public."
      fi
    fi
    rm -f "$err"
  fi
  return 0
}

# ops_authorized_key_line <runner-ip> <type> <key> <comment>
# Pure: the exact authorized_keys line required by the ops contract.
ops_authorized_key_line() {
  local ip="${1:?usage: ops_authorized_key_line <ip> <type> <key> <comment>}"
  local type="${2:?}" key="${3:?}" comment="${4:-boucle}"
  printf 'from="%s",no-agent-forwarding,no-port-forwarding,no-X11-forwarding %s %s %s\n' \
    "$ip" "$type" "$key" "$comment"
}

# ops_sudoers_line <observe-user>
# Pure: the ONE privileged command the observe identity may run.
ops_sudoers_line() {
  local user="${1:-boucle-observe}"
  printf '%s ALL=(root) NOPASSWD: /usr/bin/docker ps --format {{json .}}\n' "$user"
}

# ops_inventory_template — the plain Ansible inventory written on a fresh ops
# install when the operator did not provide one. No boucle-owned format.
ops_inventory_template() {
  cat << 'YAML'
all:
  children:
    production:
      hosts:
        host1.example.org:
          ansible_user: boucle-ops
          ops_smoke: ["https://app.example.org/health", "systemctl is-active app"]
    staging:
      hosts: {}
YAML
}
