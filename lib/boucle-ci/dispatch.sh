#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2154,SC1091,SC2250
# lib/boucle-ci/dispatch.sh — dispatch stage (webhook router).
#
# Extracted from the .gitlab-ci.yml `dispatch:` job's script block into a
# forge-agnostic shell function. Sourced by lib/boucle-ci.sh, which first
# sources the forge backend (bin/forge/${BOUCLE_FORGE}.sh) and the shared
# helpers (lib/boucle.sh: set_boucle_label, chain_to_role, ...).
#
# This is the loop's webhook router: it parses $BOUCLE_TRIGGER_PAYLOAD,
# determines the issue IID and which role to chain to, and triggers the
# next stage. All forge API calls go through the forge_* abstraction layer
# (bin/forge/common.sh contract); inline glab/curl calls with no forge_*
# equivalent yet are kept with a `# TODO: forge_*` marker.
#
# Environment contract: see lib/boucle-ci.sh (BOUCLE_* vars, set by the
# CI runner / forge shim, not assigned in this file — hence SC2154).
# The before_script bootstrap (tool install, BOUCLE_BOT_ID resolution,
# BOUCLE_HOME detection) is NOT part of this function.

# Skip reasons — a closed vocabulary, one per line (#372). dispatch_noop
# prints `[boucle] skip: <code>`; test/dispatch-skip-reasons.bats fails when a
# call site passes no code, when a code is not listed here, or when a listed
# code is unused.
#
#   ack-reaction               the loop's own pickup award on an issue
#   active-state               the bot was assigned on an issue the loop is already running, or has finished
#   agent-marker               a note the loop itself posted
#   allow-list                 the issue author is not in BOUCLE_ALLOWED_USERS
#   already-triggered          the job that caused this event already requested the work
#   board                       the status board, the loop's own artefact
#   bot-actor                  a write of the loop itself came back as an event
#   chained                    the event led to a role pipeline, which carries the work
#   closed-issue               the issue is closed
#   command                    a /boucle command, run or refused
#   deferred                   a gate held the issue back: dependency, sibling, file impact
#   empty-note                 a note event with no body
#   entry-opt-in               a new issue without a boucle label, in opt-in entry mode
#   escalated                  an MR closed while awaiting approval: the issue goes to a human
#   interactive-housekeeping  an interactive issue closed after its MR merged
#   no-action                  the event matches no route for this issue's state
#   no-iid                     the payload names no issue
#   not-owned                  no boucle label and no bot assignee: an interactive issue
#   opt-out                    a human removed the boucle labels
#   retro-artifact             a retro report or an upstream proposal
#   split                      a parent issue waiting for its sub-issues
#   state-mismatch             the event only has meaning in another issue state
#   system-note                a note the forge wrote: assignment, label change...
#   terminal                   the issue is done, or parked on a human
#   unhandled                  an MR action that needs nothing from the router
#
# dispatch_note_body
#
# The comment body from the trigger payload, or empty when the event is not
# a comment. Forge-agnostic by trying both shapes rather than branching on
# $BOUCLE_FORGE: GitLab puts the body at .object_attributes.note, GitHub at
# .comment.body. The keys are disjoint, so a single filter is unambiguous.
#
# Silent on a missing or non-file payload — callers treat empty as "not a
# comment", which is the safe reading: it means "do not skip on the marker",
# and the routing below still applies its own guards.
dispatch_note_body() {
  [ -n "${BOUCLE_TRIGGER_PAYLOAD:-}" ] || return 0
  [ -f "$BOUCLE_TRIGGER_PAYLOAD" ] || return 0
  jq -r '.object_attributes.note // .comment.body // empty' "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null || true
}

# dispatch_is_github_pr_comment
#
# True when the trigger payload is a GitHub issue_comment on a PULL REQUEST
# (.issue.pull_request non-null). GitHub multiplexes issue comments and PR
# comments into one event; the distinction matters because a PR comment must
# route to the MR-note handler (with the PR's source branch), NOT the generic
# issue path (a PR has no labels → dispatch would ABORT). False for a
# plain-issue comment and for any non-GitHub payload. Silent on a missing or
# non-file payload.
dispatch_is_github_pr_comment() {
  [ -n "${BOUCLE_TRIGGER_PAYLOAD:-}" ] || return 1
  [ -f "$BOUCLE_TRIGGER_PAYLOAD" ] || return 1
  [ "$(jq -r '.issue.pull_request != null' "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null || echo false)" = "true" ]
}

# dispatch_github_mr_action [event_name]
#
# Translate a GitHub pull_request / pull_request_review action into the
# GitLab MR vocabulary the router's case arms speak (open, update, close,
# reopen, approved, unapproved, merge). Echoes the GitLab word, or NOTHING
# for an action the router has no arm for — callers MUST treat empty as
# "not an MR action" and leave the event on its original path.
#
# Without this the GitHub side is inert: the payload carries "synchronize",
# "closed" or a review state, none of which match an arm, so every PR
# webhook fell through to skip. The vocabularies do not line up one-to-one:
#
#   synchronize            → update    (GitHub's word for "new commits")
#   closed + merged: true  → merge     (GitHub reports a merge as a close;
#                                       only .pull_request.merged tells them
#                                       apart, and the difference decides
#                                       catchup vs worker re-run)
#   closed + merged: false → close
#   opened                 → open
#   reopened               → reopen
#   review submitted, state approved → approved
#   review dismissed                 → unapproved
#
# Anything else (ready_for_review, review_requested, edited, a review left
# with comments or changes requested) maps to empty on purpose: reviews that
# are not approvals must stay on the note path, where their feedback
# re-triggers the worker.
#
# Reads $BOUCLE_TRIGGER_PAYLOAD. Takes the event name as an argument for
# testability; falls back to $BOUCLE_PIPELINE_SOURCE (github.event_name).
# shellcheck disable=SC2120
dispatch_github_mr_action() {
  local event="${1:-${BOUCLE_PIPELINE_SOURCE:-}}"
  [ -n "${BOUCLE_TRIGGER_PAYLOAD:-}" ] || return 0
  [ -f "$BOUCLE_TRIGGER_PAYLOAD" ] || return 0
  local action
  action=$(jq -r '.action // empty' "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null) || return 0
  case "$event" in
    pull_request)
      case "$action" in
        opened) echo "open" ;;
        synchronize) echo "update" ;;
        reopened) echo "reopen" ;;
        closed)
          if [ "$(jq -r '.pull_request.merged // false' "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null)" = "true" ]; then
            echo "merge"
          else
            echo "close"
          fi
          ;;
      esac
      ;;
    pull_request_review)
      case "$action" in
        submitted)
          [ "$(jq -r '.review.state // empty' "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null | tr '[:upper:]' '[:lower:]')" = "approved" ] \
            && echo "approved"
          ;;
        dismissed) echo "unapproved" ;;
      esac
      ;;
  esac
  return 0
}

# dispatch_human_actor [actor]
#
# True when the event's actor is a human (not boucle itself). Used by the
# per-block routing checks (needs-info, spec-review, human) that gate on
# "a human replied / reacted".
#
# In mono-user mode: ALWAYS true. The human IS the bot account, so a bare
# ACTOR != BOT_USERNAME test discards every human approval and strands the
# issue at spec-review / needs-info / human forever (issue #35). Any event
# that reaches routing is human by construction — but ONLY because the
# guards above hold that line: the agent-marker filter discards boucle's own
# notes, and the ack filter discards the one reaction boucle writes (the 👀
# pickup acknowledgement from ack_issue_taken). Boucle emits no other
# reaction. Anything that changes either of those — a new bot-written
# reaction, a relaxed filter — puts a boucle event back on this path, where
# mono-user mode reads it as human and #35 returns in a new costume.
#
# In bot mode: actor != BOUCLE_BOT_USERNAME. The top-level guard already
# filtered bot events, but this is defense-in-depth for the merge exception
# and any future event class that slips past the guard.
#
# Takes an optional actor argument (for testability); falls back to the
# global ACTOR set at the top of boucle_ci_dispatch. Every in-file call site
# uses the global, hence the SC2120 waiver.
# shellcheck disable=SC2120
dispatch_human_actor() {
  boucle_mono_user && return 0
  [ "${1:-${ACTOR:-}}" != "${BOUCLE_BOT_USERNAME:-}" ]
}

# dispatch_human_note_work_exists <iid>
#
# Whether a worker run ever left a durable trace on issue <iid>: an MR whose
# source branch is boucle/<iid>[-slug] in ANY state, a remote branch
# boucle/<iid>[-slug], or a note carrying the worker state marker. Returns 0
# when such a trace is found, 1 otherwise — INCLUDING when a forge lookup
# fails or answers nothing. There is no durable "spec approved" marker (the
# approval label is stripped by the next transition), so a worker trace is
# the evidence that the spec gate was passed: on "no evidence" the caller
# routes to triage, never to the worker.
# shellcheck disable=SC2120
dispatch_human_note_work_exists() {
  local iid="$1" key="boucle/$1" state mr branches
  for state in opened merged closed; do
    mr=$(forge_mr_lookup_by_branch "$key" "$state" 2> /dev/null || true)
    [ -n "$mr" ] && return 0
  done
  branches=$(forge_branch_list "$key" 2> /dev/null || true)
  # Boundary matters: forge_branch_list filters by TEXT prefix, and
  # "boucle/35" is a prefix of "boucle/359-slug".
  if printf '%s\n' "$branches" | grep -qE "^boucle/${iid}(-|\$)"; then
    return 0
  fi
  forge_issue_notes "$iid" 2> /dev/null \
    | jq -e --arg marker "$BOUCLE_STATE_MARKER" \
      'any(.[]; ((.body // "") | contains($marker)))' > /dev/null 2>&1
}

# dispatch_issue_owned_by_loop <iid>
#
# True when the issue belongs to the loop: it carries a boucle: label OR the
# bot is assigned to it. Those are the two opt-ins of the issue path
# (BOUCLE_ENTRY_MODE defaults to label; assigning the bot is the other).
#
# The MR event path resolves the issue from the branch prefix alone
# (boucle_branch_issue_iid). Without this predicate an INTERACTIVE issue —
# harness-owned, no boucle label, no bot assignee — whose branch happens to
# be named boucle/<iid>-<slug> gets a reviewer on every push and a catchup
# (audit note + boucle:merging + post-merge/e2e) on merge (#350). The branch
# name is a naming convention, not an opt-in: the MR path must honour the
# same gate as the issue path. The opt-out tombstone removes the labels, so
# a tombstoned issue reads as not owned here too.
#
# Forge-agnostic: labels arrive as a CSV of names (forge_issue_labels_get
# normalizes both forges); assignees are read from forge_issue_get, whose
# GitLab and GitHub shapes both carry .assignees[] with username/login and id.
dispatch_issue_owned_by_loop() {
  local iid="${1:-${MR_ISSUE_IID:-}}"
  boucle_issue_owned_by_loop "$iid"
}

# dispatch_noop [reason]
#
# Exit 0 for a LEGITIMATE dispatch no-op (closed-issue guard, bot-event
# filter, chain_to_role paths, unhandled event classes). Writes a
# .boucle-noop marker so the anti-accumulation EXIT trap (which flips a
# bare `exit 0` without .boucle-issue to `exit 1`) does NOT fail the job.
# Every no-op path MUST call this instead of a bare `exit 0` — otherwise a
# webhook storm on a closed issue produces dozens of failed trigger
# pipelines that saturate the runners and block real work.
#
# Prints the machine-readable marker `[boucle] skip: <reason>` before
# exiting: a skip the loop cannot see is a skip it cannot count (#372).
# <reason> is a code from the vocabulary listed in this file's header.
# Callers in this file pass one; a missing reason reads "unspecified"
# and fails test/dispatch-skip-reasons.bats.
dispatch_noop() {
  printf '[boucle] skip: %s\n' "${1:-unspecified}"
  touch .boucle-noop
  exit 0
}

# dispatch_retro_artifact <labels_csv>
#
# True when the label list carries an issue boucle maintains for itself and
# must NEVER dispatch: a local retro report (boucle:retro) or an upstream
# proposal (boucle:report) — #139, same class as the status board (#36).
# Their creation and comment webhooks are the loop's own artefacts, not work;
# without this guard the open-route triages an issue that was unlabeled at
# open under BOUCLE_ENTRY_MODE=auto, and the label route would re-enter them.
#
# Labels arrive as a CSV of NAMES (forge_issue_labels_get normalizes both
# forges). NEVER hand a raw GitLab payload here: its label OBJECTS would be
# stringified, not matched (lesson #124) — extract names first, the way the
# changes.labels.previous readers do.
dispatch_retro_artifact() {
  local labels="${1:-}"
  printf '%s\n' "$labels" | tr ',' '\n' | grep -qxE 'boucle:(retro|report)'
}

# dispatch_issue_close_action [action]
#
# True when this issue webhook is a CLOSE. The two forges spell it differently:
# GitHub sends action=closed, GitLab sends object_attributes.action=close. The
# closed-issue guard below sees both and must not mistake one for the other.
dispatch_issue_close_action() {
  local action="${1:-${ACTION:-}}"
  case "$action" in
    close | closed) return 0 ;;
  esac
  return 1
}

# dispatch_metrics_close_reconcile <iid>
#
# Guarantee a metrics row for an issue closed OUTSIDE the loop's terminal label
# transition. `set_boucle_label` is the only other publisher, so an interactive
# harness, a PR body `Closes #N`, or a manual close used to leave no row at all
# while the retro digest still counted the issue as a delivery (#229/#236/#239/
# #243). This is the close event's seam: it runs on the dispatcher that already
# exists for every issue webhook, adds no job and no pipeline, and is
# idempotent — boucle_metrics_publish skips when a row already exists, so an
# issue that went through the loop's terminal hook is not double-written.
#
# The synthesized row is a coverage row, not a delivery: `coverage:no-data`,
# every measurement null, and `telemetry_gap` names
# `close_without_collected_run` (alongside `no_health_data`, which is what
# keeps the digest from counting it as a measured row).
#
# Only closes the loop does NOT still own are collected: an in-flight boucle
# state label (`boucle:working`, `boucle:merging`, ...) means its terminal hook
# will publish, and a row written now would shadow the real one (the terminal
# publish is idempotent and would skip). Bookkeeping issues
# (`boucle:report`/`retro`/`board`) are never deliveries. The doctor backstop
# collects a close whose terminal hook never lands. Fail-open throughout: a
# metrics write must never be the thing that fails a close webhook.
dispatch_metrics_close_reconcile() {
  local iid="${1:-}" labels
  [ -n "$iid" ] || return 0
  type boucle_metrics_publish > /dev/null 2>&1 || return 0
  labels=$(forge_issue_labels_get "$iid" 2> /dev/null || echo "")
  # An issue with no boucle label never entered the loop — an interactive
  # issue, closed by a human or by the harness. The close webhook writes
  # nothing for it (#375): each row is a git push, and the doctor's backstop
  # (doctor_metrics_reconcile_closed) collects the close in a later sweep.
  # An unreadable label list takes the same road: the backstop decides on a
  # full list, so this path never publishes on a guess.
  if [ -z "$labels" ]; then
    echo "boucle: issue #$iid has an empty label list (no boucle label, or none readable) — no metrics row from the close webhook (the doctor's backstop collects it)"
    return 0
  fi
  if ! boucle_metrics_close_collectable "$labels"; then
    echo "boucle: issue #$iid is bookkeeping or still owned by an in-flight boucle state — no synthesized metrics row"
    return 0
  fi
  boucle_metrics_publish "$iid" "closed" "no_health_data close_without_collected_run" || true
}

# dispatch_auto_entry_enabled
#
# Entry policy: does a NEWLY OPENED issue that carries no boucle: label
# enter the loop by itself?
#
#   BOUCLE_ENTRY_MODE=label (DEFAULT) — no. The loop is opt-in: a plain
#     issue stays a plain issue. A human opts in by adding boucle:triage
#     or by assigning the bot; both routes already exist above and are
#     unaffected by this predicate.
#   BOUCLE_ENTRY_MODE=auto — yes, the legacy behaviour: every issue opened
#     in the project is triaged, labelled and assigned to the bot.
#
# `auto` was the only behaviour until now, and it is the wrong default for
# a shared project: a colleague filing a bug report, a note-to-self, a
# duplicate — each one came back labelled, assigned to the bot and carrying
# a spec the reporter never asked for. Opting IN is one label; opting OUT
# of an appropriation you did not want is a tombstone (#124) and a cleanup.
#
# Boucle's own issue creators are unaffected either way: schedules
# (boucle_schedules_run), triage sub-issues and the e2e follow-up all pass
# boucle:triage at creation, so they route on the label branch, never here.
#
# Anything other than "auto" (unset, empty, a typo) reads as opt-in: the
# quiet mode is the safe one to fall back to.
dispatch_auto_entry_enabled() {
  [ "$(printf '%s' "${BOUCLE_ENTRY_MODE:-label}" | tr '[:upper:]' '[:lower:]')" = "auto" ]
}

# dispatch_bot_just_assigned [action]
#
# True when THIS event is a human assigning the bot to the issue. That is
# one of the two ways into the loop (the other is the boucle:triage label),
# and since BOUCLE_ENTRY_MODE defaults to opt-in it is load-bearing: the
# open-event route no longer covers for it.
#
# It has to speak both payload shapes, because they share no field:
#
#   GitLab  action=update, .changes.assignees.{previous,current} — the two
#           full lists. The bot being in `current` and not in `previous` is
#           what makes this event the assignment rather than some later
#           edit that happens to carry the same assignee.
#   GitHub  action=assigned, .assignee — the single user just assigned, and
#           the event fires once per assignee added. There is no `changes`
#           object at all and no `previous` list to diff against: the
#           action IS the transition, so `.assignee` being the bot is the
#           whole test.
#
# The GitLab-only version of this test was silently false on GitHub twice
# over — `$ACTION` is never "update" there, and `.changes` does not exist —
# so assigning the bot did nothing. It went unnoticed while every issue was
# auto-triaged on open; opt-in entry is what makes it visible.
#
# Bot identity: prefer the numeric id (BOUCLE_BOT_ID, GitLab) and fall back
# to the username (BOUCLE_BOT_USERNAME), same order as every other bot
# check in this file. On GitHub the id is a login, so the username branch is
# the one that runs.
#
# Every read is guarded (`2> /dev/null || …=false`): the payload file can
# vanish mid-job (jq exit 5), and "no assignment" is the
# safe degradation — it declines to enter the loop rather than entering it
# on a payload nobody could read.
#
# Takes the action as an argument for testability; falls back to $ACTION.
# shellcheck disable=SC2120
dispatch_bot_just_assigned() {
  local action="${1:-${ACTION:-}}"
  [ -n "${BOUCLE_TRIGGER_PAYLOAD:-}" ] || return 1
  [ -f "$BOUCLE_TRIGGER_PAYLOAD" ] || return 1

  # GitHub: `issues: assigned`, one event per assignee added.
  if [ "$action" = "assigned" ]; then
    local assignee
    assignee=$(jq -r '.assignee.login // .assignee.username // empty' "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null) || assignee=""
    [ -n "$assignee" ] && [ "$assignee" = "${BOUCLE_BOT_USERNAME:-}" ] && return 0
    local assignee_id
    assignee_id=$(jq -r '.assignee.id // empty' "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null) || assignee_id=""
    [ -n "$assignee_id" ] && [ -n "${BOUCLE_BOT_ID:-}" ] && [ "$assignee_id" = "$BOUCLE_BOT_ID" ] && return 0
    return 1
  fi

  # GitLab: `update` carrying an assignee change.
  [ "$action" = "update" ] || return 1
  local in_current in_previous
  if [ -n "${BOUCLE_BOT_ID:-}" ] && [[ "$BOUCLE_BOT_ID" =~ ^[0-9]+$ ]]; then
    in_current=$(jq -r --arg bid "$BOUCLE_BOT_ID" '.changes.assignees.current // [] | map(.id | tostring) | index($bid) != null' "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null) || in_current=false
    in_previous=$(jq -r --arg bid "$BOUCLE_BOT_ID" '.changes.assignees.previous // [] | map(.id | tostring) | index($bid) != null' "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null) || in_previous=false
  else
    in_current=$(jq -r --arg bname "${BOUCLE_BOT_USERNAME:-}" '.changes.assignees.current // [] | map(.username) | index($bname) != null' "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null) || in_current=false
    in_previous=$(jq -r --arg bname "${BOUCLE_BOT_USERNAME:-}" '.changes.assignees.previous // [] | map(.username) | index($bname) != null' "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null) || in_previous=false
  fi
  [ "$in_current" = "true" ] && [ "$in_previous" != "true" ]
}

boucle_ci_dispatch() {
  # Shared gate functions (check_sibling_gate, maybe_unblock_dependents) —
  # single source of truth in lib/boucle-ci/gates.sh.
  source "$BOUCLE_HOME/lib/boucle-ci/gates.sh"
  # Disable pipefail: grep in $(...) exits 1 on no-match, killing the script under set -eo pipefail. Without pipefail, the var is just empty (which we handle).
  set +o pipefail
  # Errexit is the stage's contract, whatever mode the caller is in: a read
  # that fails mid-route must stop the job, not let it route on an empty
  # value and end as a green no-op. bin/boucle-ci disables errexit around
  # this call to capture the exit status (#375).
  set -e
  # Anti-accumulation: if dispatch exits 0 without writing .boucle-issue
  # (real work) AND without writing .boucle-noop (a legitimate no-op),
  # fail instead so downstream triage (needs: [dispatch] without optional)
  # is skipped. This prevents no-op webhook pipelines (bot events, MR
  # actions that chain via API, unhandled events) from consuming the
  # data runner while triage bootstraps only to find no work to do.
  #
  # The .boucle-noop marker distinguishes a LEGITIMATE no-op (closed-issue
  # guard, bot-event filter, chain_to_role paths, unhandled event classes)
  # from an ACCIDENTAL no-op (a code path that forgot to write .boucle-issue).
  # Legitimate no-ops call dispatch_noop(), which writes the marker before
  # exit 0; a bare `exit 0` without either marker still fails the job.
  trap 'if [ $? -eq 0 ] && [ ! -f .boucle-issue ] && [ ! -f .boucle-noop ]; then exit 1; fi' EXIT

  # Clear any stale .boucle-issue / .boucle-noop from a previous run. The
  # files are NOT in .gitignore and survive `git clean` on some runner
  # configurations (observed on a consumer, 2026-08: a previous issue-webhook
  # dispatch wrote .boucle-issue; the next run's MR-note trigger dispatch
  # didn't write it, but the file still existed — the EXIT trap found it
  # and didn't flip to exit 1, so triage ran and re-triaged the issue,
  # setting spec-review + status::human and blocking the loop). The same
  # staleness applies to .boucle-noop: a leftover marker from a previous
  # run would let an accidental no-op pass the trap.
  rm -f .boucle-issue .boucle-noop

  # Sanity-check the trigger payload before jq touches it. GitLab file-type
  # CI variables resolve to a temp file path; on shared runners
  # the path can be unset, empty, or point to a deleted file. Without this
  # guard, `set -e` (GitLab default) propagates jq's exit 5 (system error,
  # file not found) and the script terminates silently with zero stdout —
  # exactly the failure that hit a consumer pipeline.
  # Always produce a breadcrumb (lessons #5, #47) so the next failure mode
  # is visible in the trace.
  echo "dispatch: begin (runner has jq=$(command -v jq 2> /dev/null || echo MISSING), BOUCLE_TRIGGER_PAYLOAD='${BOUCLE_TRIGGER_PAYLOAD:-unset}')"
  if [ -z "${BOUCLE_TRIGGER_PAYLOAD:-}" ]; then
    echo "dispatch: ABORT — BOUCLE_TRIGGER_PAYLOAD is unset (no trigger payload passed to this job)"
    exit 1
  fi
  if [ ! -f "$BOUCLE_TRIGGER_PAYLOAD" ]; then
    echo "dispatch: ABORT — BOUCLE_TRIGGER_PAYLOAD='$BOUCLE_TRIGGER_PAYLOAD' is set but the file is missing/unreadable (exit 5 trigger)"
    exit 1
  fi
  if [ ! -r "$BOUCLE_TRIGGER_PAYLOAD" ]; then
    echo "dispatch: ABORT — BOUCLE_TRIGGER_PAYLOAD='$BOUCLE_TRIGGER_PAYLOAD' is not readable (permissions?)"
    exit 1
  fi
  PAYLOAD_BYTES=$(wc -c < "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null || echo 0)
  echo "dispatch: payload file OK ($PAYLOAD_BYTES bytes)"

  # Parse the webhook payload. Use `|| rc=$?` to suppress `set -e` (GitLab
  # default) so a jq parse error or missing field does not silently kill
  # the dispatch script before triage/no-op routing can run. The original
  # `// empty` filters already handle missing keys gracefully, but jq itself
  # can still fail on a malformed payload (jq exit 2 usage/parse error) or
  # a system-level file problem (jq exit 5) — we want a visible log, not a
  # silent abort. We catch errors here and degrade to "no recognizable
  # event" so the EXIT trap fails the job and triage is skipped; better a
  # loud failure than a phantom triage pipeline on garbage input.
  rc=0
  ACTOR=$(jq -r '.user.username // empty' "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null) || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "dispatch: ABORT — jq failed on user.username (exit $rc); payload may be malformed or unreadable"
    head -c 200 "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null | tr -d '\0' || true
    echo
    exit 1
  fi
  OBJECT_KIND=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" '.object_kind') || OBJECT_KIND=""
  MR_ACTION=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" '.object_attributes.action') || MR_ACTION=""

  # The MR-note source branch is shared by the GitHub normalisation arm below
  # and the GitLab payload path further down, and must exist on every path
  # under `set -u`: GitHub assigns it when it resolves a PR comment, while a
  # GitLab note payload can carry .merge_request.iid without a usable
  # .merge_request.source_branch — the variable was then never assigned and
  # the skip log's bare read died with "unbound variable", killing the whole
  # dispatch job (#285). Initialise at the source, before either path runs,
  # so every later read — guarded or bare — is safe. The GitHub arm
  # overwrites it; the GitLab payload path overwrites it when the field is
  # present.
  MR_NOTE_SOURCE_BRANCH=""

  # ── GitHub payload normalisation ──────────────────────────────────
  # GitHub Actions events have a different shape than GitLab webhooks:
  #   - No .object_kind — the event type is in $BOUCLE_PIPELINE_SOURCE
  #     (github.event_name: "issues", "pull_request", "issue_comment", etc.)
  #   - .issue.number instead of .issue.iid
  #   - .pull_request.number instead of .object_attributes.iid
  #   - .sender.login instead of .user.username
  #   - .action instead of .object_attributes.action
  # Normalise the GitHub payload to the GitLab shape so the rest of the
  # dispatch logic works unchanged.
  if [ -z "$OBJECT_KIND" ]; then
    # boucle:case-exhaustive-ok # an unlisted source leaves OBJECT_KIND empty, so the note paths that read MR_NOTE_* are skipped; ACTION and IID are reassigned unconditionally below.
    case "${BOUCLE_PIPELINE_SOURCE:-}" in
      issues)
        OBJECT_KIND="issue"
        ACTION=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" '.action') || ACTION=""
        IID=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" '.issue.number') || IID=""
        ACTOR=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" '.sender.login // .user.login') || ACTOR=""
        ;;
      pull_request)
        OBJECT_KIND="merge_request"
        # Translated, not passed through: the router's case arms speak the
        # GitLab vocabulary, and GitHub's words never matched any of them.
        MR_ACTION=$(dispatch_github_mr_action pull_request) || true
        ACTOR=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" '.sender.login // .user.login') || ACTOR=""
        ;;
      issue_comment)
        OBJECT_KIND="note"
        ACTION=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" '.action') || ACTION=""
        IID=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" '.issue.number') || IID=""
        ACTOR=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" '.sender.login // .user.login') || ACTOR=""
        # GitHub: a comment on a PULL REQUEST arrives as issue_comment with
        # .issue.number = the PR number and .issue.pull_request non-null.
        # It is NOT an issue comment: the MR-note handler (GitLab shape
        # .merge_request.*) must receive the PR number + source branch, or
        # dispatch reads the PR's (empty) labels and ABORTS — human PR
        # feedback could never re-trigger the worker.
        if dispatch_is_github_pr_comment; then
          MR_NOTE_IID="$IID"
          MR_NOTE_SOURCE_BRANCH=$(forge_mr_get "$IID" | jq -r '.head.ref // empty' 2> /dev/null || echo "")
        fi
        ;;
      pull_request_review | pull_request_review_comment)
        ACTOR=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" '.sender.login // .user.login') || ACTOR=""
        # An APPROVAL (or its dismissal) is an MR action — it must reach the
        # merger, which is what the forge-native Approve button means (§4.3).
        # Every other review stays a note, so review feedback keeps
        # re-triggering the worker as before.
        MR_ACTION=$(dispatch_github_mr_action pull_request_review) || true
        if [ -n "$MR_ACTION" ]; then
          OBJECT_KIND="merge_request"
        else
          OBJECT_KIND="note"
          MR_ACTION=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" '.action') || MR_ACTION=""
        fi
        ;;
    esac
  fi
  # ── Anti-loop: boucle's own comments ──────────────────────────────
  # Applies in BOTH modes. Forges do not guarantee webhook delivery order,
  # so the label-change webhook of a transition can overtake the comment
  # that preceded it; the comment then lands on the NEW (possibly paused)
  # state and would route — starting the worker before the human approved
  # the spec, or re-triggering triage in a loop. The marker identifies
  # boucle's own writes regardless of ordering, which the actor check
  # cannot do once the ordering assumption breaks.
  NOTE_BODY=$(dispatch_note_body)
  if [ -n "$NOTE_BODY" ] && has_agent_marker "$NOTE_BODY"; then
    echo "dispatch: comment carries the boucle:agent marker — boucle's own write, skipping"
    dispatch_noop "agent-marker"
  fi

  # ── Anti-loop: the pickup acknowledgement (👀) ────────────────────
  # Triage awards 👀 on the issue it picks up (ack_issue_taken). On a
  # project whose hook carries emoji_events (bin/setup writes it false,
  # but an existing hook may have it on) that award fires an emoji webhook
  # on an issue still labelled boucle:triage — and that label routes to
  # triage unconditionally, so the loop would re-triage its own
  # acknowledgement. The identity guard below cannot cover it: in
  # mono-user mode ACTOR is the human on every event, boucle's own writes
  # included.
  #
  # Issue-level 👀 never carries routing meaning from a human either (the
  # spec-approval emojis are thumbsup/heart/rocket/tada on a NOTE), so
  # discarding the event costs nothing.
  if [ "$OBJECT_KIND" = "emoji" ]; then
    EMOJI_AWARDABLE=$(jq -r '.object_attributes.awardable_type // empty' "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null) || true
    EMOJI_AWARDED=$(jq -r '.object_attributes.name // empty' "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null) || true
    if [ "$EMOJI_AWARDABLE" = "Issue" ] \
      && [ "$(forge_reaction_canonical "$EMOJI_AWARDED")" = "${BOUCLE_ACK_EMOJI:-eyes}" ]; then
      echo "dispatch: ${BOUCLE_ACK_EMOJI:-eyes} award on an issue — boucle's pickup acknowledgement, skipping"
      dispatch_noop "ack-reaction"
    fi
  fi

  # ── Anti-loop: bot-originated events, by identity ─────────────────
  # Only meaningful when boucle has an account of its own. In mono-user
  # mode ACTOR is the human on EVERY event — the loop's and the human's
  # alike — so this guard would discard the human's legitimate triggers
  # (opening an issue, replying on needs-info, approving the spec) and the
  # loop would never fire. The marker above replaces it; the other event
  # classes need no identity filter, since label changes are already
  # guarded by PREV_LABELS below and MR routing is action-based.
  #
  # The merge exception must survive: when the merger job merges a MR the
  # webhook fires with ACTOR=<bot>, and without letting it through the
  # catchup never runs and the issue stays stuck at boucle:merging (the
  # merger's e2e close path can fail, leaving no fallback).
  if ! boucle_mono_user; then
    if [ "$ACTOR" = "${BOUCLE_BOT_USERNAME:-}" ] && [ "$MR_ACTION" != "merge" ]; then
      dispatch_noop "bot-actor"
    fi
  fi

  # ── Merge request events ──────────────────────────────────────────
  # GitLab emits a Merge Request Hook for each MR lifecycle action:
  #   open, update, close, reopen, approved, unapproved, merge
  # We route each to the appropriate loop stage:
  #   approved  → merger (existing behavior)
  #   update    → reviewer (MR was revised → re-review)
  #   close     → worker (MR rejected → re-run with feedback)
  #   reopen    → reviewer (MR reopened → re-review)
  #   unapproved→ reviewer (approval revoked → re-review)
  #   open/merge→ skip (worker chains to reviewer; merger handles merge)
  # Bot-originated events are filtered by the ACTOR guard above, except
  # merge actions (which trigger catchup → post-merge → e2e).
  if [ "$OBJECT_KIND" = "merge_request" ]; then
    # Late payload reads: the trigger payload file can vanish mid-job (jq
    # exit 5 "system error" — same failure seen on a
    # consumer repo). Deferred with a fallback so a vanished file degrades
    # to an empty value instead of killing dispatch silently under set -e.
    # Forge-agnostic by trying both shapes rather than branching on
    # $BOUCLE_FORGE (same convention as dispatch_note_body): GitLab puts the
    # MR under .object_attributes, GitHub under .pull_request. The keys are
    # disjoint. Reading only the GitLab shape left every GitHub PR webhook
    # with an empty source branch, so each one exited as "not a boucle
    # branch" — the whole PR path was inert.
    SOURCE_BRANCH=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" '.object_attributes.source_branch // .pull_request.head.ref') || SOURCE_BRANCH=""
    MR_IID=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" '.object_attributes.iid // .pull_request.number') || MR_IID=""
    # Canonicalise the branch before matching: the loop's own form is
    # boucle/<iid>-<slug>, but a forge API may hand back the ref-qualified
    # form and a human may rename the branch. An unrecognised branch is a
    # skip with a stated reason, never an unset MR_ISSUE_IID (#305).
    MR_ISSUE_IID=$(boucle_branch_issue_iid "$SOURCE_BRANCH") || MR_ISSUE_IID=""
    if [ -z "$MR_ISSUE_IID" ]; then
      boucle_skip "MR !${MR_IID} (${MR_ACTION:-unknown}) but source_branch '${SOURCE_BRANCH:-<missing>}' is not a boucle branch"
    fi

    # Global guard: if the issue is already closed, skip ALL MR webhooks
    # EXCEPT merge. A closed issue is terminal from the loop's perspective;
    # re-triggering roles on it only produces pipeline noise (issue #35).
    # The merge action is exempted because GitHub auto-closes the issue via
    # the commit message (#iid) ~2s after a merge, BEFORE the
    # pull_request closed+merged=true webhook arrives. Blocking the merge
    # webhook would prevent catchup from reconciling the label (transitioning
    # to boucle:merging → e2e → terminal label), leaving the issue stuck at
    # its pre-merge label on a closed issue (issue #79). Catchup is
    # idempotent on a closed issue — its label-based routing exits early for
    # terminal states (boucle:done/boucle:human).
    if [ -n "$MR_ISSUE_IID" ]; then
      ISSUE_STATE=$(forge_issue_get "$MR_ISSUE_IID" | jq -r '.state // empty' 2> /dev/null || true)
      if [ "$ISSUE_STATE" = "closed" ] && [ "$MR_ACTION" != "merge" ]; then
        echo "boucle: issue #$MR_ISSUE_IID is closed — skipping $MR_ACTION webhook (no-op)"
        dispatch_noop "closed-issue"
      fi
    fi

    # Opt-in guard (#350): the branch prefix alone must not claim an issue.
    # An interactive (harness-owned) issue carries no boucle label and no bot
    # assignee; every MR webhook for it is a legitimate no-op, exactly like
    # the issue path's entry gate. `update`/`reopen`/`unapproved` would
    # re-review an issue the loop never owned, and `close` would re-run a
    # worker on it. The closed-issue guard above stays first (terminal
    # issues are skipped for a different, stated reason).
    #
    # The merge action is the one exception (#357): when the human merges an
    # interactive issue's MR, the harness session is already gone and no loop
    # stage will ever close the issue. Perform the evidence-gated interactive
    # housekeeping (same primitive as `bin/boucle done`) — never chain a loop
    # role, so #350's no-reviewer/no-catchup guarantee still holds.
    if ! dispatch_issue_owned_by_loop "$MR_ISSUE_IID"; then
      if [ "$MR_ACTION" = "merge" ]; then
        echo "MR !${MR_IID} merged on interactive issue #$MR_ISSUE_IID — closing via interactive housekeeping (no loop chain)"
        if boucle_interactive_done "$MR_ISSUE_IID" "$MR_IID"; then
          dispatch_noop "interactive-housekeeping"
        fi
        echo "FAIL: interactive housekeeping could not close issue #$MR_ISSUE_IID after MR !${MR_IID} merged" >&2
        exit 1
      fi
      boucle_skip "MR !${MR_IID} (${MR_ACTION:-unknown}) on issue #$MR_ISSUE_IID: no boucle label and no bot assignee — interactive issue, not owned by the loop"
    fi

    case "$MR_ACTION" in
      approved)
        # Trigger merger if the issue is at boucle:approval (reviewer
        # PASS'd it) OR boucle:human (human override — the reviewer
        # failed/UNCERTAIN but the human manually approves the MR,
        # overriding the reviewer's verdict). Without this fallback,
        # a reviewer failure strands the issue at boucle:human with no
        # path forward even after the human approves the MR natively.
        MR_LABELS=$(forge_issue_labels_get "$MR_ISSUE_IID")
        if ! echo "$MR_LABELS" | grep -qE "boucle:(approval|human)"; then
          echo "Issue #$MR_ISSUE_IID not at boucle:approval or boucle:human (labels: $MR_LABELS) — ignoring MR approval, skipping"
          dispatch_noop "state-mismatch"
        fi
        if echo "$MR_LABELS" | grep -q "boucle:human"; then
          echo "MR !${MR_IID} approved (native GitLab approval) for issue #$MR_ISSUE_IID — human override of reviewer verdict, triggering merger"
        else
          echo "MR !${MR_IID} approved (native GitLab approval) for issue #$MR_ISSUE_IID — triggering merger"
        fi
        chain_to_role "$MR_ISSUE_IID" "merger"
        dispatch_noop "chained"
        ;;
      update)
        # MR branch updated (new commits pushed by a human). Re-trigger
        # the reviewer so it re-reviews the revised MR. If the issue was
        # already at boucle:approval (approved before the update), the
        # update invalidates the approval — revert to boucle:review first.
        MR_LABELS=$(forge_issue_labels_get "$MR_ISSUE_IID")
        if echo "$MR_LABELS" | grep -q "boucle:approval"; then
          echo "MR !${MR_IID} updated after approval — reverting issue #$MR_ISSUE_IID to boucle:review"
          # Preserve non-boucle labels, set boucle:review + bot status
          NON_BOUCLE=$(echo "$MR_LABELS" | tr ',' '\n' | grep -v '^boucle:' | tr '\n' ',' | sed 's/,$//')
          # Idempotence: skip the PUT when the target labels are already set
          # (GitLab records a Resource Label Event on every PUT, even no-ops).
          if ! (echo "$MR_LABELS" | tr ',' '\n' | grep -qx "boucle:review" && echo "$MR_LABELS" | tr ',' '\n' | grep -qx "boucle::status::bot"); then
            forge_issue_labels_set "$MR_ISSUE_IID" "${NON_BOUCLE:+$NON_BOUCLE,}boucle:review,boucle::status::bot"
            # Refresh the board — this path bypasses set_boucle_label
            # (lesson #97: refresh on transition, not only on doctor sweep).
            boucle_board_upsert || true
          fi
        fi
        echo "MR !${MR_IID} updated — re-triggering reviewer for issue #$MR_ISSUE_IID"
        chain_to_role "$MR_ISSUE_IID" "reviewer"
        dispatch_noop "chained"
        ;;
      close)
        # MR closed (not merged). The semantics depend on the issue's
        # current boucle label (issue #34):
        #   - terminal (done, human): the loop considers this issue
        #     settled; a close webhook is a no-op.
        #   - split: the parent was split into sub-issues and has no work
        #     left. A diff-size overflow past the first iteration (#345)
        #     leaves the parent's MR open on the preserved branch; closing
        #     it is housekeeping, never a rejection to redo.
        #   - approval: the user closed the MR without merging while
        #     awaiting approval — a human decision, escalate to
        #     boucle:human rather than restarting the worker.
        #   - any other state (todo, working, review, merging, …): a
        #     real rejection — revert to boucle:todo and re-trigger
        #     the worker with feedback.
        MR_LABELS=$(forge_issue_labels_get "$MR_ISSUE_IID")
        CURRENT_BOUCLE=$(echo "$MR_LABELS" | tr ',' '\n' | grep -E '^boucle:(triage|needs-info|spec-review|todo|working|review|approval|merging|done|human|split|blocked)$' | head -1)
        case "$CURRENT_BOUCLE" in
          boucle:done | boucle:human | boucle:split)
            echo "boucle: issue #$MR_ISSUE_IID is already at $CURRENT_BOUCLE (terminal) — close webhook ignored"
            dispatch_noop "terminal"
            ;;
          boucle:approval)
            # User closed the MR without merging while it was awaiting
            # approval. This is a human decision, not a rejection to
            # redo. Escalate to human instead of restarting the worker
            # loop (issue #34).
            echo "boucle: MR !${MR_IID} closed while at $CURRENT_BOUCLE — escalating to boucle:human (user decision)"
            NON_BOUCLE_HUMAN=$(echo "$MR_LABELS" | tr ',' '\n' | grep -v '^boucle:' | tr '\n' ',' | sed 's/,$//')
            HUMAN_LABELS="${NON_BOUCLE_HUMAN:+$NON_BOUCLE_HUMAN,}boucle:human,boucle::status::human"
            # Idempotence: skip the PUT when the target labels are already
            # set (GitLab records a Resource Label Event on every PUT,
            # even no-ops).
            if ! (echo "$MR_LABELS" | tr ',' '\n' | grep -qx "boucle:human" && echo "$MR_LABELS" | tr ',' '\n' | grep -qx "boucle::status::human"); then
              forge_issue_labels_set "$MR_ISSUE_IID" "$HUMAN_LABELS"
              # Refresh the board — this path bypasses set_boucle_label
              # (lesson #97: refresh on transition, not only on doctor sweep).
              boucle_board_upsert || true
            fi
            # Note BEFORE the terminal label — never a muted boucle:human.
            if ! forge_issue_note "$MR_ISSUE_IID" ":warning: $(forge_mr_ref "$MR_IID") was closed while awaiting approval. Escalated to **boucle:human** (user decision, not auto-redo)."; then
              echo "FAIL: escalation note could not be posted on issue #$MR_ISSUE_IID — issue already at human labels, flagging loudly (note missing)." >&2
              exit 1
            fi
            dispatch_noop "escalated"
            ;;
        esac
        # Legitimate rejection: revert the issue to boucle:todo so the
        # worker re-runs and produces a new MR addressing the rejection
        # feedback. Preserve non-boucle labels.
        echo "MR !${MR_IID} closed (rejected) — reverting issue #$MR_ISSUE_IID to boucle:todo for worker re-run"
        NON_BOUCLE=$(echo "$MR_LABELS" | tr ',' '\n' | grep -v '^boucle:' | tr '\n' ',' | sed 's/,$//')
        # Idempotence: skip the PUT when the target labels are already set
        # (GitLab records a Resource Label Event on every PUT, even no-ops).
        if ! (echo "$MR_LABELS" | tr ',' '\n' | grep -qx "boucle:todo" && echo "$MR_LABELS" | tr ',' '\n' | grep -qx "boucle::status::bot"); then
          forge_issue_labels_set "$MR_ISSUE_IID" "${NON_BOUCLE:+$NON_BOUCLE,}boucle:todo,boucle::status::bot"
          # Refresh the board — this path bypasses set_boucle_label
          # (lesson #97: refresh on transition, not only on doctor sweep).
          boucle_board_upsert || true
        fi
        chain_to_role "$MR_ISSUE_IID" "worker"
        dispatch_noop "chained"
        ;;
      reopen)
        # MR reopened — re-trigger the reviewer to re-review it.
        echo "MR !${MR_IID} reopened — re-triggering reviewer for issue #$MR_ISSUE_IID"
        chain_to_role "$MR_ISSUE_IID" "reviewer"
        dispatch_noop "chained"
        ;;
      unapproved)
        # Author revoked approval — revert to boucle:review and re-trigger
        # the reviewer so the MR gets re-reviewed before re-approval.
        echo "MR !${MR_IID} unapproved — reverting issue #$MR_ISSUE_IID to boucle:review"
        MR_LABELS=$(forge_issue_labels_get "$MR_ISSUE_IID")
        NON_BOUCLE=$(echo "$MR_LABELS" | tr ',' '\n' | grep -v '^boucle:' | tr '\n' ',' | sed 's/,$//')
        # Idempotence: skip the PUT when the target labels are already set
        # (GitLab records a Resource Label Event on every PUT, even no-ops).
        if ! (echo "$MR_LABELS" | tr ',' '\n' | grep -qx "boucle:review" && echo "$MR_LABELS" | tr ',' '\n' | grep -qx "boucle::status::bot"); then
          forge_issue_labels_set "$MR_ISSUE_IID" "${NON_BOUCLE:+$NON_BOUCLE,}boucle:review,boucle::status::bot"
          # Refresh the board — this path bypasses set_boucle_label
          # (lesson #97: refresh on transition, not only on doctor sweep).
          boucle_board_upsert || true
        fi
        chain_to_role "$MR_ISSUE_IID" "reviewer"
        dispatch_noop "chained"
        ;;
      merge)
        # A boucle/<iid> MR was merged directly (human clicked Merge in the
        # GitLab UI, bypassing the approval circuit → merger job). The
        # push to $BOUCLE_DEFAULT_BRANCH already triggered deploy → smoke e2e (no issue
        # context). Catch up: trigger the catchup job, which posts an audit
        # note, sets boucle:merging, and chains to post-merge for deploy +
        # e2e verification (same path as an approved merge).
        # MR_ISSUE_IID was extracted from the branch name above (line 173);
        # non-boucle branches already exited at line 174-176.
        echo "MR !${MR_IID} merged directly (action=merge) for issue #$MR_ISSUE_IID — triggering catchup"
        chain_to_role "$MR_ISSUE_IID" "catchup"
        dispatch_noop "chained"
        ;;
      open)
        # open: the worker creates the MR and chains to reviewer itself —
        # no dispatch action needed.
        echo "MR !${MR_IID} action=$MR_ACTION — handled by worker, skipping"
        dispatch_noop "unhandled"
        ;;
      *)
        echo "MR !${MR_IID} action=$MR_ACTION — not handled, skipping"
        dispatch_noop "unhandled"
        ;;
    esac
  fi

  # For note events, .object_attributes.iid is the note's DB id, not the issue IID.
  # The issue IID lives in the sibling key: .issue.iid (classic issues),
  # .work_item.iid (work items), or .epic.iid (epics).
  # Notes on a MR live in .merge_request.iid — handled separately below.
  if [ "$OBJECT_KIND" = "note" ] || [ "$OBJECT_KIND" = "emoji" ]; then
    # Skip system notes (assignee changes, label changes, branch
    # additions, status changes). GitLab fires a note webhook with
    # .object_attributes.system = true for these. They are NOT human
    # replies and must not trigger the loop — otherwise creating an
    # issue + assigning the bot in the same form fires BOTH an `issue`
    # webhook (open → triage) AND a `note` webhook (system "assigned
    # to @<bot>" → triage again), double-triggering triage. The
    # BOT_JUST_ASSIGNED path already handles assignment via the issue
    # update webhook, so the system note is pure redundancy. Emoji
    # events have no `system` field and are unaffected.
    if [ "$OBJECT_KIND" = "note" ]; then
      NOTE_SYSTEM=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" '.object_attributes.system' "false")
      if [ "$NOTE_SYSTEM" = "true" ]; then
        echo "System note (non-human) — skipping"
        dispatch_noop "system-note"
      fi
    fi
    # ── Empty-body note (deleted/absent payload) ───────────────────────
    # A note event with no body carries no human intent: the note was
    # deleted, or the payload was stripped (restricted visibility). It
    # cannot be a reply, an amendment, or a /boucle command — falling
    # through would route it against the issue's current labels and start
    # a pipeline for nothing. Treat it like a system note: a no-op.
    if [ "$OBJECT_KIND" = "note" ] && [ -z "$NOTE_BODY" ]; then
      echo "Note with empty body (deleted/absent payload) — skipping"
      dispatch_noop "empty-note"
    fi
    # ── /boucle command parser (issue comments only, #61) ─────────────
    # After the system-note filter, only genuine human notes reach here.
    # The agent-marker skip already ran upstream, so boucle's own stamped
    # replies (which carry <!-- boucle:agent -->) are skipped — no self-
    # trigger loop (lesson #55). MR notes are handled separately below.
    # Issue comments only at MVP: gate on the note NOT being on a MR
    # (.merge_request.iid empty in the payload).
    if [ "$OBJECT_KIND" = "note" ] && [ -z "${MR_NOTE_IID:-}" ]; then
      CMD_PAYLOAD_MR=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" '.merge_request.iid') || CMD_PAYLOAD_MR=""
      if [ -z "$CMD_PAYLOAD_MR" ]; then
        CMD_PARSED=$(boucle_command_parse "$NOTE_BODY" 2> /dev/null || echo "")
        if [ -n "$CMD_PARSED" ]; then
          CMD_VERB=$(printf '%s' "$CMD_PARSED" | cut -d' ' -f1)
          CMD_ARGS=$(printf '%s' "$CMD_PARSED" | cut -d' ' -f2-)
          # The issue IID for a note lives in .issue.iid / .work_item.iid /
          # .epic.iid (GitLab) or .issue.number (GitHub) — same convention
          # as the IID resolution below (line 637).
          CMD_IID=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" '.issue.iid // .work_item.iid // .epic.iid // .issue.number') || CMD_IID=""
          if [ -n "$CMD_IID" ]; then
            if boucle_command_authorize "$CMD_IID" "$ACTOR" "$CMD_VERB"; then
              boucle_command_run "$CMD_IID" "$CMD_VERB" "$CMD_ARGS"
              dispatch_noop "command"
            else
              forge_issue_note "$CMD_IID" "🔒 @$ACTOR — \`/boucle $CMD_VERB\` is limited to the issue author. Use \`/boucle help\` to see what's available." 2> /dev/null || true
              dispatch_noop "command"
            fi
          fi
        fi
      fi
    fi
    # ── Notes on a MR: human comment → re-trigger worker with feedback ──
    # When a human comments on a boucle MR, they're reviewing it and
    # providing feedback. Re-trigger the worker so it re-runs and can
    # address the comments. Bot notes are filtered by the ACTOR guard.
    # GitLab payload: .merge_request.iid. GitHub PR comments: resolved in
    # the normalisation (issue_comment on a PR carries .issue.number, the
    # branch is fetched via the API — not in the payload).
    PAYLOAD_MR_NOTE_IID=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" '.merge_request.iid') || PAYLOAD_MR_NOTE_IID=""
    if [ -n "$PAYLOAD_MR_NOTE_IID" ]; then
      MR_NOTE_IID="$PAYLOAD_MR_NOTE_IID"
    fi
    if [ -n "${MR_NOTE_IID:-}" ] && [ "$OBJECT_KIND" = "note" ]; then
      # GitLab payload carries .merge_request.source_branch; for GitHub PR
      # comments the branch was already resolved in the normalisation
      # (MR_NOTE_SOURCE_BRANCH set there). Keep whichever is available.
      PAYLOAD_MR_NOTE_SOURCE_BRANCH=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" '.merge_request.source_branch') || PAYLOAD_MR_NOTE_SOURCE_BRANCH=""
      if [ -n "$PAYLOAD_MR_NOTE_SOURCE_BRANCH" ]; then
        MR_NOTE_SOURCE_BRANCH="$PAYLOAD_MR_NOTE_SOURCE_BRANCH"
      fi
      MR_NOTE_ISSUE_IID=$(boucle_branch_issue_iid "$MR_NOTE_SOURCE_BRANCH") || MR_NOTE_ISSUE_IID=""
      if [ -z "$MR_NOTE_ISSUE_IID" ]; then
        if [ -z "$MR_NOTE_SOURCE_BRANCH" ]; then
          # A missing payload field is NOT a foreign branch: name the
          # distinction so an operator can tell them apart (#285).
          boucle_skip "note on MR !${MR_NOTE_IID} but no source_branch in the payload"
        else
          boucle_skip "note on MR !${MR_NOTE_IID} but source_branch '$MR_NOTE_SOURCE_BRANCH' is not a boucle branch"
        fi
      fi
      # Merge-gate approval contract (LESSONS.yml lesson #85 + #89): in
      # mono-user mode on GitHub, the human approves the merge by replying
      # `approved` on the PR (issue_comment webhook fires reliably; reactions
      # have NO webhook on GitHub). If the issue is at boucle:approval AND
      # the PR comment's first line is the magic word, trigger the MERGER,
      # not the worker. Any other comment at boucle:approval is feedback →
      # re-trigger the worker (the human is reviewing, not approving).
      MR_NOTE_LABELS_FOR_GATE=$(forge_issue_labels_get "$MR_NOTE_ISSUE_IID" 2> /dev/null || echo "")
      # Loop-ownership guard (#311): the `boucle/<iid>` branch prefix proves
      # the naming convention, NOT loop ownership — the consumer charter
      # mandates that interactive harness MRs also commit on
      # `boucle/<iid>-<slug>` (a differently-named branch makes the merger
      # unable to resolve it). An issue that carries no boucle label is a
      # plain issue: a human note on its MR MUST NOT label it, assign the
      # bot or summon the worker. Both entry routes (boucle:triage label,
      # bot assignment) leave a boucle label before any loop job runs, so
      # this already-fetched list is the ownership proof — no extra call.
      if ! printf '%s\n' "$MR_NOTE_LABELS_FOR_GATE" | tr ',' '\n' | grep -qE '^boucle:{1,2}[a-z]'; then
        echo "Note on MR !${MR_NOTE_IID} (issue #$MR_NOTE_ISSUE_IID) but the issue carries no boucle label — not the loop's, skipping"
        dispatch_noop "not-owned"
      fi
      # Closed-issue guard (lesson #44): a human note on the MR of a CLOSED
      # issue must not relabel it or chain a role. The worker refuses to run
      # on a closed issue, so without this guard the dispatch mutated the
      # closed issue's labels to boucle:todo and chained a no-op worker while
      # the human waited for an answer (observed on a consumer, 2026-12). Skip
      # BEFORE the approval gate and any label write, and tell the human on
      # the MR why nothing happened (the note carries the agent marker, so it
      # cannot re-trigger dispatch). Fail open on an unreachable issue.
      MR_NOTE_ISSUE_STATE=$(forge_issue_get "$MR_NOTE_ISSUE_IID" | jq -r '.state // "unknown"' 2> /dev/null || echo "unknown")
      if [ "$MR_NOTE_ISSUE_STATE" = "closed" ]; then
        echo "boucle: issue #$MR_NOTE_ISSUE_IID is closed — skipping MR-note re-trigger (no-op on closed issue)"
        forge_mr_note "$MR_NOTE_IID" "ℹ️ Issue #$MR_NOTE_ISSUE_IID is closed — boucle does not run on a closed issue, so this comment does not re-trigger the worker. Reopen the issue to resume work." 2> /dev/null || true
        dispatch_noop "closed-issue"
      fi
      if echo "$MR_NOTE_LABELS_FOR_GATE" | grep -q "boucle:approval"; then
        MR_NOTE_BODY=$(dispatch_note_body)
        MR_NOTE_FIRST_LINE=$(printf '%s' "$MR_NOTE_BODY" | head -n 1 | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
        if printf '%s' "$MR_NOTE_FIRST_LINE" | tr '[:upper:]' '[:lower:]' | grep -qx 'approved'; then
          echo "Note on MR !${MR_NOTE_IID} (issue #$MR_NOTE_ISSUE_IID) at boucle:approval — magic word 'approved' → triggering merger"
          # Transition to boucle:merging so the doctor doesn't re-trigger
          # while the merger is in flight. Preserve non-boucle labels.
          set_boucle_label "$MR_NOTE_ISSUE_IID" "boucle:merging" "boucle::status::bot" 2> /dev/null || true
          forge_trigger_role "$MR_NOTE_ISSUE_IID" "merger"
          dispatch_noop "chained"
        fi
      fi
      echo "Note on MR !${MR_NOTE_IID} (issue #$MR_NOTE_ISSUE_IID) — re-triggering worker with feedback"
      # Count reviewer verdicts on the MR to determine the next iteration
      # number. Each verdict = one completed worker+reviewer cycle, so the
      # next worker run is verdicts + 1. Without this, the MR-note dispatch
      # was the only re-trigger path that omitted BOUCLE_ITERATION, so the
      # worker defaulted to 1 and the MR description always showed
      # "iteration 1" even after multiple feedback rounds.
      MR_NOTE_VERDICTS=$(forge_mr_notes "$MR_NOTE_IID" \
        | jq '[.[] | select(.body | contains("boucle:verdict"))] | length' 2> /dev/null || echo 0)
      MR_NOTE_ITERATION=$((MR_NOTE_VERDICTS + 1))
      echo "MR !${MR_NOTE_IID} has $MR_NOTE_VERDICTS verdict(s) — re-triggering worker as iteration $MR_NOTE_ITERATION"
      # Revert to boucle:todo so the worker re-runs (preserving non-boucle labels)
      MR_NOTE_LABELS=$(forge_issue_labels_get "$MR_NOTE_ISSUE_IID")
      NON_BOUCLE=$(echo "$MR_NOTE_LABELS" | tr ',' '\n' | grep -v '^boucle:' | tr '\n' ',' | sed 's/,$//')
      # Idempotence: skip the PUT when the target labels are already set
      # (GitLab records a Resource Label Event on every PUT, even no-ops).
      if ! (echo "$MR_NOTE_LABELS" | tr ',' '\n' | grep -qx "boucle:todo" && echo "$MR_NOTE_LABELS" | tr ',' '\n' | grep -qx "boucle::status::bot"); then
        forge_issue_labels_set "$MR_NOTE_ISSUE_IID" "${NON_BOUCLE:+$NON_BOUCLE,}boucle:todo,boucle::status::bot"
        # Refresh the board — this path bypasses set_boucle_label
        # (lesson #97: refresh on transition, not only on doctor sweep).
        boucle_board_upsert || true
      fi
      chain_to_role "$MR_NOTE_ISSUE_IID" "worker" "BOUCLE_ITERATION=$MR_NOTE_ITERATION"
      dispatch_noop "chained"
    fi
    IID=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" '.issue.iid // .work_item.iid // .epic.iid // .issue.number') || IID=""
  else
    IID=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" '.object_attributes.iid // .issue.iid // .issue.number') || IID=""
  fi

  if [ -z "$IID" ]; then
    # Recovery path: allow manual triage trigger via BOUCLE_ISSUE variable
    if [ -n "${BOUCLE_ISSUE:-}" ]; then
      echo "No IID in payload, but BOUCLE_ISSUE=$BOUCLE_ISSUE set via trigger. Using it."
      IID="$BOUCLE_ISSUE"
    else
      echo "No issue IID in payload, skipping"
      dispatch_noop "no-iid"
    fi
  fi

  # Closed-issue guard for issue webhooks (update/note/emoji). A closed
  # issue is terminal — label changes and notes on it must NOT re-trigger
  # the loop, otherwise the dispatch no-ops and the EXIT trap flips the
  # exit 0 to exit 1, producing a cascade of failed pipelines. The one
  # exception is BOT_JUST_ASSIGNED: a human assigning the bot to a closed
  # issue is an explicit re-trigger signal (the human wants to reopen and
  # resume work), so we let that path through and check state there.
  # MR webhooks already have their own guard at lines 307-313.
  if [ "$OBJECT_KIND" != "merge_request" ]; then
    echo "dispatch: checking issue state for #$IID (closed-issue guard)"
    ISSUE_STATE_FOR_GUARD=$(forge_issue_get "$IID" | jq -r '.state // "unknown"' 2> /dev/null || echo "unknown")
    if [ "$ISSUE_STATE_FOR_GUARD" = "closed" ]; then
      # Check if this is a BOT_JUST_ASSIGNED event — if so, let it through
      # (the human explicitly assigned the bot to reopen the issue).
      # Read the action from BOTH shapes: .object_attributes.action is
      # GitLab's, .action is GitHub's. The GitLab-only read made this guard
      # blind on GitHub, where it fell through to "not an assignment" and
      # no-oped every re-trigger on a closed issue.
      GUARD_ACTION=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" '.object_attributes.action // .action') || GUARD_ACTION=""
      GUARD_BOT_ASSIGNED=false
      if [ "$OBJECT_KIND" = "issue" ] && dispatch_bot_just_assigned "$GUARD_ACTION"; then
        GUARD_BOT_ASSIGNED=true
      fi
      if [ "$GUARD_BOT_ASSIGNED" != "true" ]; then
        # A close is the one event that must always leave a measurement, even
        # when it never passed through the loop (interactive harness, PR body
        # `Closes #N`, manual close). Collect it BEFORE the no-op — the write
        # is a side effect of the close, not loop work, so the job still exits
        # via dispatch_noop: .boucle-issue would re-trigger triage on a closed
        # issue, and .boucle-noop is precisely what keeps the anti-accumulation
        # EXIT trap from turning a legitimate metadata write into a failure.
        if [ "$OBJECT_KIND" = "issue" ] && dispatch_issue_close_action "$GUARD_ACTION"; then
          dispatch_metrics_close_reconcile "$IID" || true
        fi
        echo "boucle: issue #$IID is closed — skipping $OBJECT_KIND webhook (no-op on closed issue)"
        dispatch_noop "closed-issue"
      fi
      echo "boucle: issue #$IID is closed but bot was just assigned — letting through (human re-trigger)"
    fi
  fi

  # ── Allow-list gate ──────────────────────────────────────────────────
  # Safety net: only issues whose resolved human reporter is in
  # BOUCLE_ALLOWED_USERS are accepted. Fail-open when the variable is
  # unset (legacy consumers). The reporter is resolved through the parent
  # chain (bot-authored sub-issues resolve to their parent's author). On
  # rejection an explanatory note is posted and NO role is triggered — the
  # anti-accumulation EXIT trap turns this no-op exit into a visible
  # pipeline failure. Only applies to issue/note/emoji events: MR and
  # MR-note events already exited above.
  if ! check_allow_list_gate "$IID"; then
    echo "dispatch: issue #$IID rejected by the allow list — skipping"
    dispatch_noop "allow-list"
  fi

  # Label helper: preserve non-boucle labels when writing a boucle label.
  # The jq filter uses startswith("boucle:") which catches BOTH the detail
  # axis (boucle:triage) AND the gross axis (boucle::status::bot, also
  # starts with "boucle:"), so we strip all boucle-managed labels when
  # writing a new pair. Caller passes detail as $2 and gross as $3.
  # Label helper set_boucle_label is sourced from $BOUCLE_HOME/lib/boucle.sh
  # in the before_script (idempotent writes + bot/human reassignment).

  # ── Dependency gate helpers ──────────────────────────────────────────
  # Source the depends-on lib for parse_depends_on.
  # shellcheck source=/dev/null
  source "$BOUCLE_HOME/bin/lib/depends-on.sh"

  # Dependency gate: if the issue has a "## Depends on" section (or the
  # boucle:depends-on marker), check that ALL dep IIDs are closed. If any
  # dep is open → set boucle:blocked (NOT boucle:todo), post an explanatory
  # note, and return 1 (caller must NOT trigger the worker). If all deps
  # are closed (or there are no deps) → return 0 (caller triggers normally).
  #
  # This is a DIFFERENT defer reason than the capacity cap: capacity = "ready
  # but no slot"; blocked = "not ready, waiting for a sibling". The doctor
  # re-triggers boucle:todo on capacity-free; it does NOT re-trigger
  # boucle:blocked (only the unblock path does, when a dep closes).
  check_dependencies_and_gate() {
    local iid="$1"
    local desc deps_iids dep_iid dep_state open_deps
    desc=$(forge_issue_get "$iid" \
      | jq -r '.description // empty' 2> /dev/null || echo "")
    [ -z "$desc" ] && return 0 # can't check → don't block (fail open)
    deps_iids=$(parse_depends_on "$desc")
    [ -z "$deps_iids" ] && return 0 # no deps → not blocked
    open_deps=""
    for dep_iid in $(echo "$deps_iids" | tr ',' ' '); do
      dep_state=$(forge_issue_get "$dep_iid" \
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
      forge_issue_note "$iid" "$blocked_body"
      return 1
    fi
    return 0
  }

  # Get current labels. Guard with || true so a forge_issue_labels_get
  # failure (missing BOUCLE_FORGE_HOST, auth error on shared runner,
  # network issue) does not kill the script under set -e before routing
  # echos fire (lesson #5).
  echo "dispatch: fetching labels for #$IID (forge=$BOUCLE_FORGE_HOST, project=$BOUCLE_PROJECT_ID)"
  LABELS=$(forge_issue_labels_get "$IID")
  # An empty list is NOT a failure: a freshly opened issue has no labels.
  # It is also NOT a dispatch route by itself anymore (#124): routing on
  # empty labels re-appropriated every issue whose boucle: labels were
  # deliberately removed by a human (the removal webhook itself re-triaged
  # and re-labeled — an inescapable ping-pong). Only an explicit
  # open/opened action routes a new issue to triage; the opt-out tombstone
  # below handles human label removal. Empty used to abort here, which
  # made the "new issue with no boucle label" branch unreachable and left
  # every new issue to be rescued by the doctor's orphan scan minutes
  # later. The two states are indistinguishable on stdout —
  # forge_issue_labels_get prints nothing either way — so tell them apart
  # by probing the issue itself. One extra API call, and only on the
  # empty path.
  if [ -z "$LABELS" ]; then
    if [ -z "$(forge_issue_get "$IID" | jq -r '.state // empty' 2> /dev/null)" ]; then
      echo "dispatch: ABORT — cannot reach issue #$IID to read its labels (BOUCLE_FORGE_HOST=${BOUCLE_FORGE_HOST:-unset}, project=${BOUCLE_PROJECT_ID:-unset})"
      exit 1
    fi
    echo "dispatch: #$IID has no labels — routing depends on the event action (open/opened only)"
  fi
  echo "dispatch: labels for #$IID: $LABELS"

  # ── Retro artefact guard (#139, N4) ─────────────────────────────────
  # boucle:retro / boucle:report are boucle's own artefacts, never work.
  # This sits ABOVE every entry route — the bot-assignment triage path, the
  # label routing and the unlabeled-open route — because all three would
  # otherwise adopt the loop's own report: the retro job creates it with the
  # label, but a label edit, a comment or a re-add can land it on any route.
  if dispatch_retro_artifact "$LABELS"; then
    echo "Issue #$IID carries boucle:retro or boucle:report — boucle's own retro artefact, never dispatched."
    dispatch_noop "retro-artifact"
  fi

  # Resolve: issue opened, body edited in triage/needs-info/todo, or author reply on needs-info
  ACTION=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" '.object_attributes.action') || ACTION=""

  # Parent issue split into sub-issues — waiting for them to close.
  # Do not re-triage or re-work; the doctor closes it when sub-issues complete.
  if echo "$LABELS" | grep -q "boucle:split"; then
    echo "Issue #$IID has boucle:split — waiting for sub-issues, skipping"
    dispatch_noop "split"
  fi

  # Emoji reactions that count as spec approval — canonical set only.
  # The webhook carries the raw GitLab award name; the backends normalize
  # via forge_reaction_canonical, so only "thumbsup" counts.
  # Must mirror the doctor job's constant — each CI job runs its own shell.
  BOUCLE_SPEC_APPROVAL_EMOJIS="thumbsup|heart|rocket|tada"

  # Detect if the bot was just assigned to this issue (update action with
  # an assignee change). This lets a human trigger boucle by assigning the
  # issue to the bot, without needing to add a boucle: label. The ACTOR
  # guard above already filters bot-originated events, so this only fires
  # when a HUMAN assigns the bot — no loop risk.
  # Both payload shapes, one predicate — see dispatch_bot_just_assigned.
  # GitLab says action=update + .changes.assignees; GitHub says
  # action=assigned + .assignee. The GitLab-only test that used to live
  # here was structurally false on GitHub, so this entry route did not
  # exist there. It mattered little while every issue was auto-triaged on
  # open; with BOUCLE_ENTRY_MODE defaulting to opt-in it is one of the two
  # ways in, and the docs promise both.
  BOT_JUST_ASSIGNED=false
  if [ "$OBJECT_KIND" = "issue" ] && dispatch_bot_just_assigned "$ACTION"; then
    BOT_JUST_ASSIGNED=true
    echo "Issue #$IID: bot was just assigned — routing"
  fi

  # If the bot was just assigned by a human, trigger triage — unless the
  # loop is already actively processing or has finished this issue. Active
  # states (working/review/merging) and terminal states (done/split) are
  # skipped to avoid disrupting in-progress work. This takes precedence
  # over label-based routing so assigning the bot works from ANY idle state
  # (boucle:human, boucle:needs-info without reply, unlabeled, etc.).
  #
  # boucle:approval is deliberately NOT in that skip list (consumer issue
  # #432): the loop is idle there — reviewer PASS'd, the MR waits on the
  # human — so assigning the bot is the documented "wake the loop" gesture, an
  # explicit take-it-back. It falls through to the label routing below,
  # where the review/approval branch re-triggers the worker on the EXISTING
  # branch/MR. Triage would be wrong here: the implementation already
  # exists, and re-triaging would post a new spec over it.
  if [ "$BOT_JUST_ASSIGNED" = "true" ]; then
    if echo "$LABELS" | grep -qE 'boucle:(working|review|merging|done)'; then
      echo "Issue #$IID: bot assigned but issue is at an active/terminal boucle state ($LABELS) — skipping"
      dispatch_noop "active-state"
    fi
    if ! echo "$LABELS" | grep -qE 'boucle:approval'; then
      echo "Issue #$IID: bot assigned by human — triggering triage"
      echo "$IID" > .boucle-issue
      if ! echo "$LABELS" | grep -q "boucle:triage"; then
        set_boucle_label "$IID" "boucle:triage" "boucle::status::bot"
      fi
      # Skip the label-based routing below — triage is already requested.
      forge_triage_handoff "$IID"
      dispatch_noop "chained"
    fi
    echo "Issue #$IID: bot assigned at boucle:approval — routing to the worker on the existing branch/MR"
  fi

  SHOULD_TRIAGE=false
  SHOULD_WORK=false
  # The status board (#36) is boucle's own artefact, not work. Creating it
  # fires an issue webhook like any other; without this guard the dispatcher
  # would triage the board and the loop would start working on itself.
  if echo "$LABELS" | tr ',' '\n' | grep -qx "boucle:board"; then
    echo "Issue #$IID is the boucle status board — never dispatched."
    dispatch_noop "board"
  fi

  # ── Human opt-out tombstone (#124) ──────────────────────────────────
  # Removing the boucle: labels is the explicit "leave the loop" signal:
  # the human wants to manage the issue interactively, outside boucle.
  # Without this branch the removal webhook re-routed the (now unlabeled)
  # issue to triage, which re-applied boucle:triage + boucle::status::bot
  # and re-assigned the bot — an inescapable re-appropriation ping-pong
  # while any webhook kept arriving. Detect the removal trace:
  #   GitLab: the label-change webhook carries .changes.labels.previous
  #           (the labels BEFORE this event); a boucle:-prefixed entry
  #           there with NO boucle: label alive now = human removal.
  #   GitHub: the `issues: unlabeled` event carries the removed label in
  #           .label.name; same live check.
  # The tombstone note is idempotent: once posted, later events (notes,
  # edits, further label churn) no-op against it. The doctor's unlabeled
  # scan skips tombstones, so the issue stays out of the loop for good.
  # Re-entering the loop is explicit: re-adding boucle:triage or assigning
  # the bot re-triggers triage normally (the tombstone only guards the
  # unlabeled route).
  BOUCLE_LABELS_REMOVED=false
  if [ -n "$(jq -r '.changes.labels.previous // empty' "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null)" ]; then
    # GitLab label-change webhooks carry label OBJECTS ({title,name,...}) in
    # changes.labels.previous, not bare strings. Extract the label name
    # (title//name) before the prefix test; on objects startswith would
    # raise a jq type error (exit 5) and kill the script under set -e.
    # Defensive `|| false` so a payload-shape surprise can never crash
    # the dispatcher — worst case we just skip the tombstone.
    PREV_HAD_BOUCLE=$(jq -r '[.changes.labels.previous[] | (if type == "object" then (.title // .name // "") else tostring end) | select(startswith("boucle:"))] | length > 0' "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null) || PREV_HAD_BOUCLE=false
    if [ "$PREV_HAD_BOUCLE" = "true" ] && ! echo "$LABELS" | grep -q 'boucle:'; then
      BOUCLE_LABELS_REMOVED=true
    fi
  elif [ "$ACTION" = "unlabeled" ]; then
    REMOVED_LABEL=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" '.label.name') || REMOVED_LABEL=""
    if echo "$REMOVED_LABEL" | grep -q '^boucle:' && ! echo "$LABELS" | grep -q 'boucle:'; then
      BOUCLE_LABELS_REMOVED=true
    fi
  fi
  if [ "$BOUCLE_LABELS_REMOVED" = "true" ]; then
    echo "dispatch: #$IID lost its boucle: labels — human opt-out, tombstoning (no re-triage)"
    if ! forge_issue_notes "$IID" | grep -q 'boucle:opt-out'; then
      forge_issue_note "$IID" "Les étiquettes boucle ont été retirées — sortie de la boucle à la demande de l'équipe. Replacer l'étiquette \`boucle:triage\` ou assigner le bot pour reprendre.

<!-- boucle:opt-out v=1 -->" 2> /dev/null || true
    fi
    dispatch_noop "opt-out"
  fi

  if echo "$LABELS" | grep -q "boucle:triage"; then
    SHOULD_TRIAGE=true
  elif echo "$LABELS" | grep -q "boucle:needs-info"; then
    # Re-trigger on author reply (note event by a human) OR on emoji
    # reaction (thumbsup/heart/rocket/tada) on a bot note — the user
    # signals they've taken action (e.g. added an API key after a no-key
    # or quota-exhausted help message). dispatch_human_actor handles
    # mono-user mode (where the human IS the bot account).
    # thumbs_down also re-triggers (issue #186): the first-issue profile
    # determination asks a yes/no question, and 👎 ("stay site") is a
    # decisive answer — without this it would never reach triage.
    if [ "$OBJECT_KIND" = "note" ] && dispatch_human_actor; then
      SHOULD_TRIAGE=true
    elif [ "$OBJECT_KIND" = "emoji" ] && dispatch_human_actor; then
      EMOJI_NAME=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" '.object_attributes.name') || EMOJI_NAME=""
      EMOJI_ACTION=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" '.object_attributes.action') || EMOJI_ACTION=""
      AWARDABLE_TYPE=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" '.object_attributes.awardable_type') || AWARDABLE_TYPE=""
      EMOJI_CANON=$(forge_reaction_canonical "$EMOJI_NAME" 2> /dev/null || echo "")
      if [ "$EMOJI_ACTION" = "award" ] \
        && [ "$AWARDABLE_TYPE" = "Note" ] \
        && { echo "$EMOJI_NAME" | grep -Eq "^($BOUCLE_SPEC_APPROVAL_EMOJIS)$" || [ "$EMOJI_CANON" = "thumbs_down" ]; }; then
        SHOULD_TRIAGE=true
      fi
    fi
  elif echo "$LABELS" | grep -q "boucle:todo"; then
    # If boucle:todo was just added (by triage), triage already triggered
    # the worker — skip to avoid a duplicate worker pipeline. Detect by
    # checking whether boucle:todo was in the previous labels (before
    # this webhook event). If it was already there, this is a re-trigger
    # (body edit, note, manual label toggle) → trigger worker directly.
    # GitLab: .changes.labels.previous lists the labels before this event.
    # GitHub: no .changes.labels — the labeled event carries the added
    # label in .label.name, and any non-labeled event (comment, edit) on
    # a boucle:todo issue means boucle:todo was already there.
    if [ -n "$(jq -r '.changes.labels.previous // empty' "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null)" ]; then
      # Same label-object handling as the opt-out tombstone above: GitLab
      # sends label objects in changes.labels.previous, so extract the
      # name before joining (join on objects would raise a jq type error).
      PREV_LABELS=$(jq -r '[.changes.labels.previous[] | (if type == "object" then (.title // .name // "") else tostring end)] | join(",")' "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null) || PREV_LABELS=""
    elif [ "$ACTION" = "labeled" ]; then
      PREV_LABELS=$(jq -r 'if .label.name == "boucle:todo" then "just-added" else "boucle:todo" end' "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null)
    else
      PREV_LABELS="boucle:todo"
    fi
    if echo "$PREV_LABELS" | grep -q "boucle:todo"; then
      SHOULD_WORK=true
    else
      echo "boucle:todo just added (likely by triage) — worker already triggered, skipping"
      dispatch_noop "already-triggered"
    fi
  elif echo "$LABELS" | grep -q "boucle:spec-review"; then
    # Spec-gate approval contract (A2, LESSONS.yml lesson #83): the spec is
    # approved ONLY by a canonical emoji reaction (👍 ❤️ 🎉 🚀) on the
    # triage/spec-review note. A human TEXT reply is NOT an approval — it is
    # a correction/amendment that re-triggers TRIAGE so the agent re-reads
    # the human's notes and produces an updated spec for another approval
    # round. The old behaviour treated any reply as approval and started the
    # worker whenever the human replied with a correction — the opposite of
    # the triage message's "If not, reply with corrections" promise. We do
    # NOT strip boucle:spec-review here.
    #
    # The label and magic-word paths exist because GitHub Actions does NOT
    # emit a webhook for reactions on issue comments (no `reaction` event),
    # so an emoji approval on GitHub is only ever seen by the doctor's poll.
    # The label uses the already-firing `issues: labeled` webhook; the magic
    # word uses the already-firing `issue_comment: created` webhook. Both
    # retire the doctor-as-primary-path on GitHub. The emoji path stays the
    # primary on GitLab (where `emoji` webhooks fire reliably). The author
    # check (spec_approver_ok) applies to all three signals. See LESSONS.yml
    # lesson #89.
    #
    # And the approval has to be the AUTHOR's: it is their issue, and the
    # criteria commit them. resolve_reporter_username walks the parent chain,
    # so a bot-created sub-issue resolves to the human who owns the parent.
    # An EMPTY lookup means "unknown", never "not the author" — denying on an
    # API hiccup would stall the loop, and the status quo it falls back to is
    # the previous behaviour, not a new risk.
    SPEC_AUTHOR=$(resolve_reporter_username "$IID" 2> /dev/null || echo "")
    spec_approver_ok() {
      # dispatch_human_actor handles mono-user mode (where the human IS the
      # bot account — issue #35).
      dispatch_human_actor || return 1
      [ -z "$SPEC_AUTHOR" ] && {
        echo "WARN: could not resolve the author of #$IID — accepting approval from any non-bot actor (previous behaviour)"
        return 0
      }
      [ "$ACTOR" = "$SPEC_AUTHOR" ] && return 0
      # Silently swallowing a colleague's thumbs-up is the confusing failure
      # here: say who has to act, once.
      echo "[boucle] spec approval from @$ACTOR ignored — #$IID is @$SPEC_AUTHOR's to approve"
      forge_issue_note "$IID" "👀 @$ACTOR — merci, mais la validation du spec revient à l'auteur de l'issue (@$SPEC_AUTHOR). La boucle attend sa réponse." 2> /dev/null || true
      return 1
    }
    if [ "$OBJECT_KIND" = "emoji" ] && spec_approver_ok; then
      EMOJI_NAME=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" '.object_attributes.name') || EMOJI_NAME=""
      EMOJI_ACTION=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" '.object_attributes.action') || EMOJI_ACTION=""
      AWARDABLE_TYPE=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" '.object_attributes.awardable_type') || AWARDABLE_TYPE=""
      if [ "$EMOJI_ACTION" = "award" ] \
        && [ "$AWARDABLE_TYPE" = "Note" ] \
        && echo "$EMOJI_NAME" | grep -Eq "^($BOUCLE_SPEC_APPROVAL_EMOJIS)$"; then
        # Emoji approval → worker (relabels to boucle:todo, then working).
        SHOULD_WORK=true
      fi
    elif [ "$OBJECT_KIND" = "issue" ] && [ "$ACTION" = "labeled" ] && spec_approver_ok; then
      # GitHub `issues: labeled` — the author added the `boucle:approved`
      # label. The label name is in .label.name (GitHub) or
      # .object_attributes.label (GitLab). Match against the canonical
      # approval label. LESSONS.yml lesson #89: GitHub has no reaction
      # webhook, so the label rides on `issues: labeled` instead.
      ADDED_LABEL=$(require_json_field "$BOUCLE_TRIGGER_PAYLOAD" '.label.name // .object_attributes.label') || ADDED_LABEL=""
      if [ "$ADDED_LABEL" = "boucle:approved" ]; then
        # Label approval → worker. The label is consumed (stripped) by the
        # subsequent set_boucle_label "boucle:todo" in the SHOULD_WORK path.
        SHOULD_WORK=true
      fi
    elif [ "$OBJECT_KIND" = "note" ] && spec_approver_ok; then
      # A text reply is either an approval (first line is the magic word
      # `approved`, case-insensitive, standalone) or an amendment (anything
      # else). Re-trigger triage for an amendment so the agent reads the
      # human's notes and produces an updated spec for another approval
      # round. The triage job relabels to boucle:triage (replacing
      # boucle:spec-review) and re-posts the spec. LESSONS.yml lesson #89:
      # the magic word rides on `issue_comment: created` (GitHub fallback).
      NOTE_BODY_FULL=$(dispatch_note_body)
      NOTE_FIRST_LINE=$(printf '%s' "$NOTE_BODY_FULL" | head -n 1 | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
      if printf '%s' "$NOTE_FIRST_LINE" | tr '[:upper:]' '[:lower:]' | grep -qx 'approved'; then
        # Magic-word approval → worker.
        SHOULD_WORK=true
      else
        # Amendment → re-trigger triage.
        SHOULD_TRIAGE=true
      fi
    fi
  elif echo "$LABELS" | grep -q "boucle:human"; then
    # Human comment on an issue at boucle:human — the human is providing
    # feedback or amendments. Re-trigger the worker so it picks up the
    # comments and re-implements. Without this, comments on an issue at
    # boucle:human are silently ignored (the loop is paused, waiting for
    # a terminal action like MR approval or manual re-assignment). The
    # human expects their comment to be acted on, not ignored.
    #
    # But that only holds once a worker run happened. An issue also lands on
    # boucle:human BEFORE any implementation: triage escalates there
    # pre-implementation (size L, NEEDS-SPLIT without sub-issues, unreadable
    # or incomplete spec, model failure), and an author can park an
    # unapproved spec there by swapping boucle:spec-review for
    # boucle:human. There, no spec was ever approved and "re-trigger the
    # worker" makes it implement from the comment alone, with no triage and
    # no spec gate. Route to TRIAGE unless the worker left a durable trace.
    # dispatch_human_actor handles mono-user mode.
    if [ "$OBJECT_KIND" = "note" ] && dispatch_human_actor; then
      if dispatch_human_note_work_exists "$IID"; then
        SHOULD_WORK=true
      else
        SHOULD_TRIAGE=true
      fi
    fi
  elif echo "$LABELS" | grep -q "boucle:working"; then
    # Amend-in-flight (issue #2): a human comment on an issue at
    # boucle:working is a mid-implementation course correction. The worker
    # is in-flight (no MR yet, or the MR is open but has not reached
    # boucle:review). Without this branch the comment is a no-op (falls
    # through to dispatch_noop) and the human must wait for the reviewer
    # FAIL or manually flip to boucle:human.
    #
    # This reuses the existing secondary-worker pattern (the same one the
    # MR-note handler at dispatch.sh:568-636 uses for boucle:review): a
    # fresh worker CI job starts with the full issue note thread (including
    # this comment) injected via BOUCLE_ISSUE_NOTES, plus the prior
    # state.md / iterations.md. The iteration counter is incremented so the
    # amend counts against the cap (BOUCLE_MAX_ITERATIONS).
    #
    # Concurrency: resource_group: boucle-issue-$BOUCLE_ISSUE serializes
    # per-issue jobs. The in-flight worker either (a) has already committed
    # and exited → the amend-worker runs on the preserved branch, or (b) is
    # still running → the amend-worker queues behind it. The worker's
    # terminal transition (set_boucle_label boucle:review) is guarded
    # against clobbering a boucle:todo set by this branch — see the
    # terminal-transition guard in worker.sh (set_boucle_label
    # boucle:review).
    #
    # No new security surface: this is the same amendment mechanism already
    # used for boucle:spec-review / boucle:human (issue-author or
    # maintainer comment). It does not give the commenter bash-on-the-runner
    # any more than the existing body-edit amendment path does.
    # dispatch_human_actor handles mono-user mode.
    if [ "$OBJECT_KIND" = "note" ] && dispatch_human_actor; then
      echo "Amend-in-flight: human comment on issue #$IID at boucle:working — re-triggering worker with the comment as additional context"
      SHOULD_WORK=true
    fi
  elif echo "$LABELS" | grep -qE "boucle:(review|approval)"; then
    # Human feedback at boucle:review / boucle:approval (consumer issue #432).
    # Both are "waiting on a decision" states — at review the reviewer is
    # judging the MR, at approval the human is — but a text note on the
    # ISSUE there is still feedback, a change request or a question the
    # worker must act on. Without this branch it fell through to
    # "No action needed": the comment was silently ignored, and so was
    # re-assigning the bot to wake the loop (BOT_JUST_ASSIGNED skips
    # working|review|merging|done but falls through at approval).
    #
    # Route it exactly like boucle:human: relabel to boucle:todo and
    # re-trigger the worker, which reuses the existing branch/MR — no new
    # implementation. Same amendment mechanism and same security surface as
    # the boucle:working / boucle:human branches. dispatch_human_actor
    # handles mono-user mode; only a text note triggers work (an emoji
    # award or label churn must not).
    if [ "$OBJECT_KIND" = "note" ] && dispatch_human_actor; then
      echo "Human comment on issue #$IID at boucle:review/approval — re-triggering worker with the comment as additional context"
      SHOULD_WORK=true
    elif [ "$BOT_JUST_ASSIGNED" = "true" ]; then
      # Re-assigning the bot at approval is the same take-it-back. Only
      # approval reaches here: working/review/merging/done no-op in the
      # BOT_JUST_ASSIGNED block above.
      echo "Bot re-assigned on issue #$IID at boucle:approval — re-triggering worker"
      SHOULD_WORK=true
    fi
  elif [ "$ACTION" = "open" ] || [ "$ACTION" = "opened" ]; then
    # New issue with no boucle label → triage. Only an explicit open event
    # means "brand-new issue": GitLab sends action=open, GitHub normalizes
    # .action=opened above. An update/note/label-change event on an
    # unlabeled issue is NOT a new issue — the human may have removed the
    # boucle labels deliberately (opt-out, handled by the tombstone above)
    # — and must never re-triage (#124). The rescue of new issues whose
    # open webhook was missed is the doctor's unlabeled scan, not any
    # webhook.
    #
    # And even on an explicit open event, entering the loop is a CHOICE:
    # dispatch_auto_entry_enabled reads BOUCLE_ENTRY_MODE. Opt-in is the
    # default — a plain issue in a shared project is not a work order.
    if dispatch_auto_entry_enabled; then
      SHOULD_TRIAGE=true
    else
      echo "dispatch: #$IID opened with no boucle: label and BOUCLE_ENTRY_MODE=${BOUCLE_ENTRY_MODE:-label} (opt-in) — not entering the loop. Add boucle:triage or assign @${BOUCLE_BOT_USERNAME:-the bot} to hand it over."
      dispatch_noop "entry-opt-in"
    fi
  fi

  if [ "$SHOULD_TRIAGE" = "true" ]; then
    echo "Triggering triage for issue #$IID"
    # `.boucle-issue` is the work marker the EXIT trap checks (anti-
    # accumulation). The stage itself runs in its own pipeline: GitLab hands
    # the issue to the triage role through forge_triage_handoff, so a no-op
    # webhook pipeline costs one job (#371); on GitHub the workflow's triage
    # job reads the marker through the dispatch step's `issue-iid` output.
    echo "$IID" > .boucle-issue
    # Apply boucle:triage + boucle::status::bot if not present (preserving any non-boucle labels)
    if ! echo "$LABELS" | grep -q "boucle:triage"; then
      set_boucle_label "$IID" "boucle:triage" "boucle::status::bot"
    fi
    forge_triage_handoff "$IID"
  elif [ "$SHOULD_WORK" = "true" ]; then
    # Dependency gate: check before triggering. If blocked, the issue
    # stays at boucle:blocked and the worker is NOT triggered. The
    # unblock path (maybe_unblock_dependents) re-triggers when deps close.
    if check_dependencies_and_gate "$IID"; then
      # Sibling serialization gate: sub-issues of the same parent run one
      # at a time (a priori, no file manifest). If a sibling is active,
      # stay boucle:blocked until it reaches done/closed.
      if check_sibling_gate "$IID"; then
        # File-impact gate: defer the worker if its issue claims files
        # already claimed by an in-flight issue (prevents parallel workers
        # editing the same files from conflicting at rebase/merge).
        if check_file_gate "$IID"; then
          # Revert to boucle:todo before chaining — the worker refuses to
          # run on any other label (spec-review, human, etc.). Idempotent:
          # skip the PUT when boucle:todo is already set.
          if ! echo "$LABELS" | tr ',' '\n' | grep -qx "boucle:todo"; then
            set_boucle_label "$IID" "boucle:todo" "boucle::status::bot"
          fi
          echo "Triggering worker for issue #$IID (boucle:todo re-trigger)"
          chain_to_role "$IID" "worker"
        fi
      fi
    fi
    dispatch_noop "deferred"
  else
    echo "No action needed for issue #$IID (labels: $LABELS)"
    dispatch_noop "no-action"
  fi
}
