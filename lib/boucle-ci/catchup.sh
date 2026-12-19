#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2154,SC2250
# lib/boucle-ci/catchup.sh — catchup stage: post-merge verification after a
# direct (human) merge.
#
# Triggered by dispatch when a human merges a boucle/<iid>-<slug> MR directly
# (merge_request webhook, action=merge), bypassing the approval circuit.
# Inspects the issue state, posts an audit comment, sets boucle:merging as a
# transitional label, deletes the worker branch, and chains to post-merge
# (deploy-wait + e2e). The e2e verdict routing then applies the terminal
# label (boucle:done on PASS, boucle:human on FAIL/UNCERTAIN), closes the
# issue, and cascades the parent close + dependent unblock.
#
# E2e runs on a direct merge because production health is orthogonal to who
# approved the merge: clicking Merge does not verify the live URL, the deploy
# pipeline, or regressions on the merged build. A manual merge used to get
# LESS verification than an automated one — that was the wrong direction.
#
# Extracted from the .gitlab-ci.yml catchup job (lines 3211-3569).

# ── Detail-state vocabulary ─────────────────────────────────────────────
# The twelve detail states catchup understands live in ONE place: the three
# routing lists below. The label reader (which bare word the issue carries)
# and the route mapper (what to do with it) both derive from them, so the
# vocabulary cannot drift from the branches again (#282: the reader kept the
# "boucle:" prefix while a `case` matched bare words independently, leaving
# TARGET unset and crashing every detail-labelled issue).
#
#   TO_DONE   awaiting MR approval; a direct human merge is trusted → done.
#   TO_HUMAN  merged before the loop finished reviewing; the bot did not
#             validate completion → human (the issue is still closed and
#             cascaded by the e2e verdict path).
#   TERMINAL  terminal or in-progress; a duplicate catchup must not re-chain
#             (`merging` is in flight and its e2e owns the terminal label).
#
# Adding a state here without a routing decision fails the completeness test
# in test/catchup.bats and, at runtime, the loud fallback below — never a
# silent fall-through.
BOUCLE_CATCHUP_TO_DONE="approval"
BOUCLE_CATCHUP_TO_HUMAN="triage needs-info spec-review todo working review"
BOUCLE_CATCHUP_TERMINAL="done human split blocked merging"
BOUCLE_CATCHUP_STATES="$BOUCLE_CATCHUP_TO_DONE $BOUCLE_CATCHUP_TO_HUMAN $BOUCLE_CATCHUP_TERMINAL"

# catchup_detail_state <comma-separated-labels> — echo the bare detail state
# (no "boucle:" prefix) of the first boucle label that canonicalizes to a word
# in BOUCLE_CATCHUP_STATES. Canonicalization accepts the normal spelling plus
# the human variants `boucle::<word>` and `boucle: <word>` (#305). Gross-axis
# labels (boucle::status::*), transient flags, reserved labels (boucle:board,
# boucle:retro, ...) and non-boucle labels are ignored by construction.
# Empty output means the issue carries no routable detail label — it is
# outside the loop.
catchup_detail_state() {
  local label rest="${1-}" word
  while [ -n "$rest" ]; do
    label=${rest%%,*}
    if [ "$label" = "$rest" ]; then
      rest=""
    else
      rest=${rest#*,}
    fi
    # Only boucle-managed labels are routable: a bare `todo` belongs to
    # someone else. A boucle label is canonicalized before matching, so
    # `boucle:todo`, `boucle::todo` and `boucle: todo` all reach the same
    # detail state instead of falling through with TARGET unset (#305).
    case "$label" in
      boucle:*) ;;
      *) continue ;;
    esac
    label=$(boucle_normalize_label "$label")
    for word in $BOUCLE_CATCHUP_STATES; do
      if [ "$label" = "$word" ]; then
        printf '%s\n' "$word"
        return 0
      fi
    done
  done
  return 0
}

# catchup_route_state <bare-state> <iid> — echo the catchup target: `done`,
# `human`, or `skip`, and return 0. An empty state is an issue outside the
# loop (`skip`); a terminal/in-progress state is a duplicate or in-flight run
# (`skip`). A non-empty state in none of the lists is vocabulary/routing
# drift: skip with the issue and label named on stderr — never an unbound
# TARGET, never a silent fall-through, and never a hard job kill that leaves
# a direct human merge unreconciled.
catchup_route_state() {
  local state="${1-}" iid="${2-}" word
  if [ -z "$state" ]; then
    printf 'skip\n'
    return 0
  fi
  for word in $BOUCLE_CATCHUP_TO_DONE; do
    if [ "$state" = "$word" ]; then
      printf 'done\n'
      return 0
    fi
  done
  for word in $BOUCLE_CATCHUP_TO_HUMAN; do
    if [ "$state" = "$word" ]; then
      printf 'human\n'
      return 0
    fi
  done
  for word in $BOUCLE_CATCHUP_TERMINAL; do
    if [ "$state" = "$word" ]; then
      printf 'skip\n'
      return 0
    fi
  done
  printf '[boucle] skip: catchup cannot route issue #%s — unrecognised detail label %s\n' "$iid" "$state" >&2
  printf 'skip\n'
  return 0
}

# catchup_is_terminal_state <bare-state> — true for a state in the
# terminal/in-progress vocabulary. The caller uses it to keep the duplicate
# message precise while an unrecognised label gets its own skip message.
catchup_is_terminal_state() {
  local state="${1-}" word
  for word in $BOUCLE_CATCHUP_TERMINAL; do
    if [ "$state" = "$word" ]; then
      return 0
    fi
  done
  return 1
}

boucle_ci_catchup() {
  # Shared gate functions (check_sibling_gate, maybe_unblock_dependents) —
  # single source of truth in lib/boucle-ci/gates.sh.
  source "$BOUCLE_HOME/lib/boucle-ci/gates.sh"
  # Disable pipefail: grep in $(...) exits 1 on no-match, killing the script
  # under set -eo pipefail. Without pipefail, the var is just empty (which
  # we handle).
  set +o pipefail
  export BOUCLE_ISSUE="${BOUCLE_ISSUE:?BOUCLE_ISSUE must be set}"

  # ── Local helpers ──────────────────────────────────────────────────────
  # set_boucle_label / chain_to_role / boucle_branch_name /
  # boucle_board_upsert / forge_branch_delete come from lib/boucle.sh
  # (sourced by the lib/boucle-ci.sh bootstrap) and the forge layer.
  # issue_has_active_pipeline stays local; the gate functions from
  # lib/boucle-ci/gates.sh are sourced above but no longer called here —
  # the terminal close + cascade + dependent unblock is now done by the
  # e2e verdict routing (lib/boucle-ci/e2e.sh) after production verification.

  # Check if a pipeline for this issue is already active (BOUCLE_ISSUE
  # variable, or a webhook event about the issue). Used by
  # maybe_unblock_dependents to prevent double-trigger.
  # Delegates to forge_pipeline_list_active (lesson #33: match pipelines
  # to the issue, not updated_at).
  issue_has_active_pipeline() {
    local iid="$1" pipelines
    pipelines=$(forge_pipeline_list_active "$iid") || return 1
    echo "$pipelines" | jq -e 'type == "array" and length > 0' > /dev/null 2>&1
  }

  # Source the depends-on lib for parse_depends_on.
  source "$BOUCLE_HOME/bin/lib/depends-on.sh"

  # ── Main: inspect issue state, branch, chain to post-merge ───────────
  # Disable errexit for the main flow: grep (no match) / forge API (transient
  # API error) would abort before our explicit error handling can run. We
  # handle errors per-command instead (matches e2e's post-agent section
  # pattern).
  set +e
  # Fetch the issue's current labels.
  ISSUE_DATA=$(forge_issue_get "$BOUCLE_ISSUE")
  if [ -z "$ISSUE_DATA" ]; then
    echo "FAIL: can't fetch issue #$BOUCLE_ISSUE" >&2
    exit 1
  fi
  ISSUE_STATE=$(echo "$ISSUE_DATA" | jq -r '.state // "unknown"')
  ISSUE_LABELS=$(echo "$ISSUE_DATA" | jq -r '.labels | map(if type == "string" then . else .name end) | join(",")')

  # Determine the current boucle:* detail label (not the gross-axis
  # boucle::status::* labels, which also start with "boucle:"). The bare-word
  # vocabulary lives at the top of this file, so the reader and the routes
  # below cannot disagree on the spelling.
  CURRENT_BOUCLE=$(catchup_detail_state "$ISSUE_LABELS")

  # Name the issue and the observed state BEFORE routing: if routing ever
  # fails, the log has already said which label was unexpected (the crash
  # site must never be the only place the label appears).
  echo "Catchup: issue #$BOUCLE_ISSUE carries boucle detail state '${CURRENT_BOUCLE:-<none>}'"

  # Route before touching TARGET. The flow runs under `set +e`, so test the
  # status ourselves; on an unrecognised label the route fails loud and
  # TARGET is never read (an unbound TARGET is structurally impossible).
  local ROUTE ROUTE_RC
  ROUTE=$(catchup_route_state "$CURRENT_BOUCLE" "$BOUCLE_ISSUE")
  ROUTE_RC=$?
  if [ "$ROUTE_RC" -ne 0 ]; then
    echo "FAIL: catchup could not route issue #$BOUCLE_ISSUE (detail state '${CURRENT_BOUCLE:-<none>}')." >&2
    exit 1
  fi

  if [ "$ROUTE" = "skip" ]; then
    if [ -n "$CURRENT_BOUCLE" ] && catchup_is_terminal_state "$CURRENT_BOUCLE"; then
      # merging is in-progress (a prior catchup set it and chained to
      # post-merge → e2e). A duplicate catchup run must NOT re-chain — the
      # in-flight e2e applies the terminal label. The doctor's merging scan
      # (open issues) and the closed-issue non-terminal-label scan (closed
      # issues) are the backstop if the chain failed.
      echo "Issue #$BOUCLE_ISSUE already at terminal/in-progress state boucle:$CURRENT_BOUCLE — skipping."
    elif [ -n "$CURRENT_BOUCLE" ]; then
      # catchup_route_state already named the unrecognised label on stderr.
      # Do not chain, do not guess a terminal label: a skip with a stated
      # reason is a completed job.
      echo "Issue #$BOUCLE_ISSUE carries an unrecognised boucle detail state boucle:$CURRENT_BOUCLE — skipping."
    else
      # No boucle label — issue is outside the loop. Don't touch it.
      echo "Issue #$BOUCLE_ISSUE has no boucle label — outside the loop, skipping."
    fi
    exit 0
  fi

  TARGET="$ROUTE"
  echo "Catchup: issue #$BOUCLE_ISSUE was boucle:$CURRENT_BOUCLE → now boucle:$TARGET"

  # If there is an OPEN MR with the same branch, the issue was reopened
  # for a new iteration (e.g. human requested changes after approval, or
  # a new MR was created after the first one was merged). Do NOT chain to
  # post-merge — the open MR is the active work. This prevents the catchup
  # from re-triggering post-merge/e2e on a reopened issue when an old
  # merged MR exists alongside the new open one.
  MR_OPEN_IID=$(forge_mr_lookup_by_branch "boucle/$BOUCLE_ISSUE" "opened")
  MR_OPEN_STATE=""
  if [ -n "$MR_OPEN_IID" ]; then
    # GitHub PR .state is "open"; GitLab MR .state is "opened".
    MR_OPEN_STATE=$(forge_mr_get "$MR_OPEN_IID" | jq -r '.state // empty' 2> /dev/null || echo "")
  fi
  if [ "$MR_OPEN_STATE" = "opened" ] || [ "$MR_OPEN_STATE" = "open" ]; then
    echo "Catchup: open MR exists for branch boucle/$BOUCLE_ISSUE — issue reopened for new iteration, skipping post-merge chain."
    exit 0
  fi

  # Post an audit comment (with hidden tag for idempotence/audit).
  # The MR IID isn't passed as a variable (dispatch only forwards
  # BOUCLE_ISSUE + BOUCLE_ROLE); reference the issue + branch instead.
  # The target recorded here is the terminal state the loop WOULD have
  # applied pre-#E2E-on-direct-merge; the actual terminal state is now
  # decided by the e2e verdict (PASS→done, FAIL/UNCERTAIN→human). We keep
  # the field for audit continuity with older catchup notes.
  AUDIT_BODY="<!-- boucle:catchup v=1 iid=$BOUCLE_ISSUE state=$CURRENT_BOUCLE target=$TARGET -->"$'\n'"🤖 Automatic catch-up — the $(forge_mr_term) on branch \`boucle/$BOUCLE_ISSUE\` was merged directly without going through the approval flow."$'\n\n'"Issue state at merge time: \`boucle:$CURRENT_BOUCLE\`."$'\n'"Chaining to post-merge for deploy + e2e verification — the terminal state will be decided by the e2e verdict."
  # The audit note is the only explanation for the transition — if it cannot
  # be posted, do NOT proceed: a transition with no note is a mute state
  # change. Abort BEFORE the label + chain, keeping the issue in its prior
  # state so the loop can retry.
  if ! forge_issue_note "$BOUCLE_ISSUE" "$AUDIT_BODY"; then
    echo "FAIL: catchup audit note could not be posted on issue #$BOUCLE_ISSUE — aborting the transition (no mute state change)." >&2
    exit 1
  fi

  # Set boucle:merging as a transitional label. The terminal label
  # (boucle:done / boucle:human) is applied by the e2e verdict routing
  # (lib/boucle-ci/e2e.sh) AFTER production verification. This means:
  #   - The doctor's boucle:merging scan covers direct merges too (a
  #     stuck post-merge/e2e is recovered like any stuck merger).
  #   - The board shows the issue as "merging" while e2e runs — an
  #     honest signal that the loop is verifying the merge.
  # The pre-e2e target (done/human) is NOT applied here; it was a guess
  # based on the issue state at merge time, and e2e is the authority.
  set_boucle_label "$BOUCLE_ISSUE" "boucle:merging" "boucle::status::bot"
  # Refresh the board — the issue moved to merging (lesson #97: refresh
  # on transition, not only on doctor sweep).
  boucle_board_upsert || true

  # Post-merge branch cleanup: delete the worker branch. Best-effort — a
  # failed deletion logs a warning but does not fail the job. lesson #68.
  # Done BEFORE chaining to post-merge so a stale branch never blocks the
  # deploy-wait. The merged commit is already on the default branch.
  local branch
  branch=$(boucle_branch_name "$BOUCLE_ISSUE")
  if ! forge_branch_delete "$branch"; then
    echo "WARN: could not delete branch $branch after catchup (stale but harmless)" >&2
  else
    echo "Deleted worker branch $branch after catchup"
  fi

  # Chain to post-merge (deploy-wait + e2e trigger). post-merge resolves
  # the live URL (self mode: wait for deploy pipeline; external mode: wait
  # for consumer's check suites) and chains to e2e with BOUCLE_ISSUE set.
  # e2e's verdict routing then applies the terminal label, closes the
  # issue, cascades the parent, and unblocks dependents — the same path
  # as an approved merge through the merger job.
  echo "Catchup: chaining to post-merge for issue #$BOUCLE_ISSUE (was boucle:$CURRENT_BOUCLE)"
  chain_to_role "$BOUCLE_ISSUE" "post-merge"
}
