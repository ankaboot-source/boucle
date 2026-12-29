#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2154,SC2250,SC2116
# lib/boucle-ci/e2e.sh — e2e stage: verify the deployment against the live
# (production) URL.
#
# Extracted from the .gitlab-ci.yml e2e job (script block only).
# Sourced by lib/boucle-ci.sh, which provides the forge_* layer
# (bin/forge/common.sh contract) and the lib/boucle.sh helpers
# (set_boucle_label, close_issue, maybe_close_parent, get_work_item_children,
# chain_to_role, ...).
#
# Environment (see lib/boucle-ci.sh):
#   BOUCLE_ISSUE          — issue IID (empty for deploy-triggered smoke test)
#   BOUCLE_LIVE_URL       — deployment URL (falls back to BOUCLE_PRODUCTION_URL)
#   BOUCLE_PROJECT_ID     — forge project identifier
#   BOUCLE_FORGE_HOST     — forge API host
#   BOUCLE_DEFAULT_BRANCH — default branch
#   BOUCLE_WORKSPACE      — checkout directory (agent-output.log lives under it)
#   BOUCLE_HOME           — boucle installation root
#   BOUCLE_E2E_CRITERIA_MAX_CHARS — byte bound on the criteria block the FAIL
#                           arm carries into the follow-up (default 4000)
#
# Two verification modes:
#   Command-mode (BOUCLE_E2E_COMMAND set) — run the consumer's verify command;
#     exit 0=PASS, non-zero=FAIL, 124=timeout. No agent, no URL probe. This is
#     the analog of autonomous-dev-team's E2E_COMMAND contract, for non-static
#     repos (Docker-compose backends, Ansible playbook repos, CLI tools) where
#     verification is a build+test command, not a URL probe.
#   Agent-mode (default) — the URL-probing agent posts a verdict comment.
#
# Verdict contract: the agent posts `<!-- boucle:verdict v=1 role=e2e -->`
# + a `VERDICT: PASS|FAIL|UNCERTAIN` line on the issue. CI parses it from
# issue notes, with a log-scraping fallback (AGENTS.md lessons #41, #43, #47).

# ── Criteria carried into the e2e FAIL follow-up (#454) ─────────────────────
# A FAIL verdict closes the original issue and opens a follow-up in triage,
# and the follow-up's spec is re-derived from the defect statement alone. The
# acceptance criteria, must-haves and non-goals the human validated on the
# original issue live in its triage comment — one forge_issue_notes call away
# — so the second loop can satisfy the regression while violating a non-goal
# the first loop respected. These helpers carry that contract into the
# follow-up body as the baseline the fix must not regress.
#
# Every degradation is tolerated and STATED: no triage comment, an
# unparseable `## Criteria` block and an unreadable notes list each produce a
# body that says no validated criteria were found, with `[boucle] skip:
# <reason>` on stderr. The follow-up issue is the loop's closure path — a
# missing section MUST NEVER block it.
: "${BOUCLE_E2E_CRITERIA_MAX_CHARS:=4000}"

# e2e_issue_ref <issue-json> <iid> — a markdown reference to the issue, or `#N`
# when the forge response carries no web URL (a failed forge_issue_get).
e2e_issue_ref() {
  local json="$1" iid="$2" url
  url=$(printf '%s' "$json" | jq -r '.web_url // .html_url // empty' 2> /dev/null) || url=""
  if [ -n "$url" ]; then
    printf '[#%s](%s)' "$iid" "$url"
  else
    printf '#%s' "$iid"
  fi
}

# e2e_criteria_present <text> — true when a block carries more than whitespace.
e2e_criteria_present() {
  [ -n "$(printf '%s' "${1:-}" | tr -d '[:space:]')" ]
}

# e2e_carried_criteria_absent <link> <slug> <reason> — the degraded form: no
# validated criteria to carry, and the body says why. Prose, not an empty
# `## Criteria carried from #N` section: an empty section reads as "the
# criteria were carried and they are empty".
e2e_carried_criteria_absent() {
  local link="$1" slug="$2" why="$3"
  echo "[boucle] skip: e2e follow-up carries no validated criteria ($slug) — $why" >&2
  printf 'No validated criteria were carried from %s: %s. The fix is specified from the regression trace below — re-derive the contract from %s before closing this follow-up.\n' \
    "$link" "$why" "$link"
}

# e2e_carried_criteria_section <iid> <issue-json>
#   Print the `## Criteria carried from #N` section, or the degraded prose.
#   NEVER returns non-zero: the FAIL arm builds this before creating the
#   follow-up, and the follow-up is created whether or not a contract is
#   available.
e2e_carried_criteria_section() {
  local iid="$1" orig_json="$2" link notes triage_body=""
  local acceptance musthaves nongoals carried sep max bytes kept kept_bytes omitted

  link=$(e2e_issue_ref "$orig_json" "$iid")

  # A forge list helper answers a JSON array or says why: `glab api` prints
  # the response body on stdout even when it exits non-zero, so a throttled
  # or unauthorised call yields prose here, not an empty list. Never pipe the
  # raw call into jq — its exit status would become ours and kill the caller.
  notes=$(forge_issue_notes "$iid" 2> /dev/null) || notes=""
  if ! printf '%s' "$notes" | jq -e 'type == "array"' > /dev/null 2>&1; then
    e2e_carried_criteria_absent "$link" notes-unreadable \
      "the notes of $link could not be read from the forge"
    return 0
  fi

  triage_body=$(printf '%s' "$notes" \
    | jq -r '[.[] | select((.body // "") | contains("<!-- boucle:triage")) | .body] | first // empty' 2> /dev/null) || triage_body=""
  if [ -z "$triage_body" ]; then
    e2e_carried_criteria_absent "$link" no-triage-comment \
      "no triage comment was found on $link"
    return 0
  fi

  acceptance=$(spec_criteria_block "$triage_body" "Acceptance" "Draft acceptance criteria")
  musthaves=$(spec_criteria_block "$triage_body" "Must-haves" "Must-haves")
  nongoals=$(spec_criteria_block "$triage_body" "Non-goals" "Non-goals")

  # Emit only the blocks the spec actually filled: an empty `### Non-goals`
  # reads as "this contract has no non-goals", which is not what a spec that
  # never filled the block means.
  carried=""
  sep=""
  if e2e_criteria_present "$acceptance"; then
    carried="${carried}${sep}### Acceptance criteria
${acceptance}"
    sep=$'\n\n'
  fi
  if e2e_criteria_present "$musthaves"; then
    carried="${carried}${sep}### Must-haves
${musthaves}"
    sep=$'\n\n'
  fi
  if e2e_criteria_present "$nongoals"; then
    carried="${carried}${sep}### Non-goals
${nongoals}"
    sep=$'\n\n'
  fi

  if [ -z "$carried" ]; then
    e2e_carried_criteria_absent "$link" no-criteria-section \
      "the triage comment on $link carries no parseable \`## Criteria\` block"
    return 0
  fi

  # Bound the body: the criteria block can be long and a forge issue body is
  # a description, not an archive. Truncate on a line boundary (a cut
  # mid-line can leave an unterminated code fence or list item that swallows
  # the marker) and state both counts plus where the full contract lives —
  # NEVER a silent tail drop.
  max="${BOUCLE_E2E_CRITERIA_MAX_CHARS:-4000}"
  case "$max" in
    '' | *[!0-9]*) max=4000 ;;
  esac
  bytes=$(printf '%s' "$carried" | wc -c | tr -d ' ')
  if [ "${bytes:-0}" -gt "$max" ]; then
    # Cut on a line boundary (a mid-line cut can leave an unterminated code
    # fence or list item that would swallow the marker), then drop trailing
    # blank lines and a heading whose content was cut — they would dangle
    # above the marker with nothing under them.
    kept=$(printf '%s' "$carried" | head -c "$max")
    kept=$(printf '%s\n' "$kept" | awk '
      { line[NR] = $0 }
      END {
        n = NR - 1
        while (n > 0 && line[n] ~ /^#{1,6}([[:space:]]+[^[:space:]]+)?$/) n--
        while (n > 0 && line[n] ~ /^[[:space:]]*$/) n--
        for (i = 1; i <= n; i++) print line[i]
      }')
    if ! e2e_criteria_present "$kept"; then
      # A single over-long line has no boundary to cut on: keep the cut
      # itself rather than dropping the whole contract.
      kept=$(printf '%s' "$carried" | head -c "$max")
    fi
    kept_bytes=$(printf '%s' "$kept" | wc -c | tr -d ' ')
    omitted=$((bytes - kept_bytes))
    carried="${kept}

> **Truncated.** ${omitted} characters of the criteria were omitted to bound this body (\`BOUCLE_E2E_CRITERIA_MAX_CHARS=${max}\`). The full contract is in ${link}."
  fi

  printf '## Criteria carried from %s\n\n' "$link"
  printf 'The spec validated on %s is the contract this fix MUST still honour. It is carried here because this follow-up was opened from the regression alone: satisfy the trace below AND keep every criterion below true — a fix that passes the trace while breaking a non-goal is not a fix.\n\n' "$link"
  printf '%s\n' "$carried"
}

boucle_ci_e2e() {
  # Shared gate functions (check_sibling_gate, maybe_unblock_dependents) —
  # single source of truth in lib/boucle-ci/gates.sh.
  source "$BOUCLE_HOME/lib/boucle-ci/gates.sh"
  # Shared spec helper (spec_criteria_block) — single source of truth in
  # lib/boucle-ci/spec.sh, shared with the worker stage (#454).
  source "$BOUCLE_HOME/lib/boucle-ci/spec.sh"
  # Disable pipefail: grep in $(...) exits 1 on no-match, killing the script
  # under set -eo pipefail. Without pipefail, the var is just empty (which
  # we handle).
  set +o pipefail
  export BOUCLE_ISSUE="${BOUCLE_ISSUE:-}"

  # ── Ops profile: fleet verification is agent-free (#204) ─────────────
  # The collector holds the observe SSH key in the `ops-observe` job, which is
  # not an agent job. This stage can run inside an agent job (triage/worker/
  # reviewer/e2e all launch under the environment allowlist, #202), and an
  # agent job MUST never receive BOUCLE_OPS_SSH_KEY. In the ops profile the
  # agent-free `ops-observe` job runs the collector + smoke checks and hands
  # its exit code to the verdict path; the in-job command is therefore skipped
  # here instead of failing on a credential it is not allowed to hold.
  if [ -n "${BOUCLE_E2E_COMMAND:-}" ] && [ "${BOUCLE_PROFILE:-}" = "ops" ] && [ -z "${BOUCLE_OPS_SSH_KEY:-}" ]; then
    echo "[boucle] E2E: ops profile — fleet verification runs in the agent-free ops-observe job (no host credential is exposed to an agent job); skipping the in-job command."
    exit 0
  fi

  # Use deployment URL passed from deploy job (production domain may not have
  # DNS yet). BOTH env vars can legitimately be absent — doctor re-runs e2e
  # via workflow_dispatch (recovery path), which carries none of the deploy
  # job's env. Under set -u, expanding an unset default (line 44's
  # "$BOUCLE_PRODUCTION_URL") crashed the whole job ("unbound variable",
  # observed on a consumer) BEFORE any message could be printed, so the
  # recovery pass burned a full runner per retry. Resolution ladder: deploy
  # URL → production URL → Pages URL (the consumer's canonical pages URL,
  # the same thing the worker's deploy step resolves) → empty (skip loudly).
  LIVE_URL="${BOUCLE_LIVE_URL:-${BOUCLE_PRODUCTION_URL:-}}"
  if [ -z "$LIVE_URL" ] && [ "${BOUCLE_FORGE:-}" = "gitlab" ] && [ -n "${CI_PAGES_URL:-}" ]; then
    LIVE_URL="${CI_PAGES_URL%/}/"
  fi
  if [ -z "$LIVE_URL" ] && command -v boucle_github_pages_url > /dev/null 2>&1; then
    LIVE_URL=$(boucle_github_pages_url 2> /dev/null || true)
  fi
  if [ -z "$LIVE_URL" ]; then
    # Command-mode e2e does not need a URL (an Ansible/CLI/backend repo has
    # none); only the URL-probing agent mode skips loudly here.
    if [ -z "${BOUCLE_E2E_COMMAND:-}" ]; then
      echo "[boucle] E2E: no live URL available (BOUCLE_LIVE_URL / BOUCLE_PRODUCTION_URL unset, Pages URL unresolvable) — skipping e2e for issue ${BOUCLE_ISSUE:-?}." >&2
      echo "[boucle] This happens on e2e re-runs that bypass the deploy job. Re-run post-merge instead to re-deploy first." >&2
      exit 0
    fi
    echo "[boucle] E2E: no live URL — command-mode e2e does not require one." >&2
  else
    export BOUCLE_LIVE_URL="$LIVE_URL"
    echo "E2E testing URL: $LIVE_URL"
  fi

  # ── Define MR_HEAD (the deployed commit SHA) ─────────────────────────
  # e2e.sh runs independently from the reviewer (after deploy), so it does
  # not inherit MR_HEAD from the reviewer's environment. Without this
  # definition, line 168 (MR_HEAD_SHORT="${MR_HEAD:0:7}") crashes under
  # set -u with "MR_HEAD: unbound variable" — observed on boucle.dev where
  # every issue-triggered e2e job exited 1 AFTER the agent successfully
  # posted its verdict. Fall back through the CI-provider SHA env vars,
  # then to the git HEAD of the workspace.
  if [ -z "${MR_HEAD:-}" ]; then
    MR_HEAD="${CI_COMMIT_SHA:-${GITHUB_SHA:-$(cd "$BOUCLE_WORKSPACE" && git rev-parse HEAD 2> /dev/null || echo unknown)}}"
  fi
  export MR_HEAD

  # Source the depends-on lib for parse_depends_on.
  source "$BOUCLE_HOME/bin/lib/depends-on.sh"

  # Check if a pipeline with BOUCLE_ISSUE=$iid is already running.
  # Used by maybe_unblock_dependents to prevent double-trigger.
  issue_has_active_pipeline() {
    local iid="$1"
    local active
    # forge_pipeline_list_active filters runs by BOUCLE_ISSUE=$iid (and,
    # on GitLab, by the issue iid of a webhook event); "active" covers the
    # not-yet-started states too (GitLab: created/pending/running; GitHub:
    # queued/pending/in_progress). Mirrors the multi-status loop that
    # the GitLab e2e job used to inline.
    active=$(forge_pipeline_list_active "$iid" 2> /dev/null || echo "[]")
    echo "$active" | jq -e 'length > 0' > /dev/null 2>&1
  }

  # ── Command-mode e2e ────────────────────────────────────────────────
  # When BOUCLE_E2E_COMMAND is set, run the consumer's verify command instead
  # of the URL-probing agent. Exit 0=PASS, non-zero=FAIL, 124=timeout. The
  # command `true` (or `:`) is a no-op = always PASS (the ansible-supabase
  # pattern for repos with no live URL).
  if [ -n "${BOUCLE_E2E_COMMAND:-}" ]; then
    echo "Command-mode e2e — running BOUCLE_E2E_COMMAND instead of the URL-probing agent."
    # Disable errexit: the verify command's non-zero exit IS the verdict, not
    # a script failure. We capture it explicitly below.
    set +e
    e2e_log=$(mktemp)
    e2e_timeout="${BOUCLE_E2E_COMMAND_TIMEOUT:-3600}"
    if [ -n "${BOUCLE_OPS_E2E_EXIT:-}" ]; then
      # The agent-free ops collector (ops-observe --e2e, #204) already ran the
      # fleet checks. Its exit code IS the verdict; this stage only posts and
      # routes it. Never re-run the collector here: the collector holds the
      # host credential, and this job must not.
      e2e_exit="${BOUCLE_OPS_E2E_EXIT}"
      printf 'ops-observe precomputed exit code: %s\n' "$e2e_exit" > "$e2e_log"
    else
      # Run the command with a timeout, capturing stdout+stderr to a temp log
      # (never a fixed path — executors are shared between jobs).
      timeout --kill-after=30s --signal=TERM "$e2e_timeout" bash -c "$BOUCLE_E2E_COMMAND" > "$e2e_log" 2>&1
      e2e_exit=$?
    fi

    # Build the evidence block: the ops fleet snapshot when the agent-free
    # collector produced one, else the consumer's evidence parser, else the
    # last 4000 chars of output + exit code.
    if [ -n "${BOUCLE_OPS_E2E_EVIDENCE_FILE:-}" ] && [ -f "${BOUCLE_OPS_E2E_EVIDENCE_FILE}" ]; then
      evidence=$(cat "${BOUCLE_OPS_E2E_EVIDENCE_FILE}" 2> /dev/null || echo "")
    elif [ -n "${BOUCLE_E2E_COMMAND_EVIDENCE_PARSER:-}" ]; then
      # bash -c treats the first arg after the command string as $0, so pass a
      # dummy $0 so the log path lands in $1 (the documented contract).
      evidence=$(bash -c "$BOUCLE_E2E_COMMAND_EVIDENCE_PARSER" "evidence-parser" "$e2e_log" 2> /dev/null || echo "")
    else
      evidence=$(printf '```\n%s\n```\n\n**Exit code:** %s' "$(tail -c 4000 "$e2e_log")" "$e2e_exit")
    fi

    # Determine the verdict from the exit code.
    case "$e2e_exit" in
      0) verdict="PASS" ;;
      124) verdict="FAIL" ;;
      *) verdict="FAIL" ;;
    esac

    # Deploy-triggered smoke test (no issue context): exit 0/1.
    if [ -z "${BOUCLE_ISSUE:-}" ]; then
      if [ "$verdict" = "PASS" ]; then
        echo "E2E command-mode smoke test PASS (exit 0)"
        exit 0
      else
        echo "E2E command-mode smoke test FAIL (exit $e2e_exit)" >&2
        exit 1
      fi
    fi

    # Issue-triggered: post the verdict comment directly and fall through to
    # the shared verdict routing below. Command-mode posts exactly one verdict,
    # so collapse-duplicate-notes is skipped.
    sha="${MR_HEAD:-${CI_COMMIT_SHA:-unknown}}"
    # shfmt off  # preserve exact string content
    COMMENT="<!-- boucle:verdict v=1 role=e2e sha=$sha -->
VERDICT: $verdict

## Command-mode e2e evidence
$evidence"
    # shfmt on
    VERDICT="$verdict"
    forge_issue_note "$BOUCLE_ISSUE" "$COMMENT"
    echo "Command-mode e2e verdict: $verdict (exit $e2e_exit)"
  else
    # ── Agent-mode e2e (URL probing) ─────────────────────────────────
    # Deploy-triggered e2e: no issue context. Run a deterministic HTTP smoke test.
    if [ -z "${BOUCLE_ISSUE:-}" ]; then
      echo "Deploy-triggered e2e — no issue context. Running HTTP smoke test."
      HTTP_CODE=$(curl -sL -o /dev/null -w "%{http_code}" "$BOUCLE_LIVE_URL")
      if [ "$HTTP_CODE" = "200" ]; then
        echo "E2E smoke test PASS — $BOUCLE_LIVE_URL returns 200"
        exit 0
      else
        echo "E2E smoke test FAIL — $BOUCLE_LIVE_URL returns $HTTP_CODE" >&2
        exit 1
      fi
    fi

    # Run the agent on the live URL.
    # Tolerate non-zero exit: the agent may post a valid verdict (PASS/FAIL)
    # yet exit non-zero (e.g. jcode cleanup, forge CLI "new version" warning on
    # stderr). We verify the verdict from the issue comment below, so the
    # agent exit code is not authoritative.
    # Capture the highest e2e verdict note ID that existed BEFORE this run,
    # so we can collapse duplicate v2 verdicts below.
    PRE_RUN_VERDICT_ID=$(forge_issue_notes "$BOUCLE_ISSUE" \
      | jq -r '[.[] | select(.body | test("<!-- boucle:verdict")) | select(.body | test("role=e2e")) | .id] | max // 0' 2> /dev/null || echo 0)
    echo "PRE_RUN_VERDICT_ID=$PRE_RUN_VERDICT_ID"

    "$BOUCLE_HOME"/bin/jc e2e || true

    # Disable errexit for the post-agent section: the verdict parsing and
    # label/close calls below are all best-effort. GitLab Runner runs - |
    # blocks with `set -eo pipefail`, so a non-zero from grep (no match),
    # a forge API error, or jq (bad JSON) would kill the script before the
    # case statement can route to PASS/FAIL/UNCERTAIN. We handle errors
    # explicitly per-command instead.
    set +e
    # Parse verdict from agent output (bin/jc logs to stdout)
    # If BOUCLE_ISSUE is set, parse from issue comment; otherwise from agent stdout.
    # Tolerate forge CLI / jq non-zero exit (the CLI may warn about version updates on
    # stderr; jq may error on unexpected JSON). An empty COMMENT → empty VERDICT
    # → UNCERTAIN branch, which is safe.
    COMMENT=$(forge_issue_notes "$BOUCLE_ISSUE" 2> /dev/null \
      | jq -r '[.[] | select(.body | contains("<!-- boucle:verdict") and contains("role=e2e"))] | first | .body // empty' 2> /dev/null)
    # Reject a foreign-SHA verdict: a marker whose sha exists but differs from
    # the e2e head is not this run's verdict (AGENTS.md P4). Accept only when
    # the marker carries no sha at all (malformed marker tolerance).
    # Compare PREFIXES, not raw strings: agents post the FULL sha from
    # `git rev-parse` (40 chars, per AGENTS.md §"SHA-anchored verdict") while
    # MR_HEAD_SHORT is 7. A raw != compare rejects the run's OWN verdict
    # every single time (observed on boucle.dev: 100% of e2e verdicts
    # rejected as foreign-SHA, every issue stuck at boucle:merging — issue
    # #117). Prefix equality is the correct P4 test: a different commit
    # shares no short-prefix in practice, and a 7-char prefix collision is
    # vanishingly unlikely on a repo's recent history.
    MR_HEAD_SHORT="${MR_HEAD:0:7}"
    FOUND_SHA=$(printf '%s' "$COMMENT" | grep -oE 'sha=[a-f0-9]+' | head -1 | cut -d= -f2 || true)
    if [ -n "$FOUND_SHA" ] && [ -n "$MR_HEAD_SHORT" ] && [ "${FOUND_SHA:0:7}" != "$MR_HEAD_SHORT" ]; then
      echo "[boucle] REJECTED foreign-SHA e2e verdict: marker sha=$FOUND_SHA != head $MR_HEAD_SHORT. Not accepting."
      COMMENT=""
    fi
    VERDICT=$(echo "$COMMENT" | grep -oE '^VERDICT: (PASS|FAIL|UNCERTAIN)' | cut -d' ' -f2)

    # ── Log-scraping fallback (step-limit recovery) ──────────────────
    # If the agent drafted a verdict but ran out of steps before posting it
    # (VERDICT empty), scrape the drafted verdict from the agent's stdout log
    # and post it ourselves. Mirrors the reviewer job's fallback.
    # All marker patterns are anchored to start-of-line (AGENTS.md lesson
    # #47) so prose that merely quotes the marker is never matched.
    if [ -z "$VERDICT" ]; then
      AGENT_LOG="$BOUCLE_WORKSPACE/.boucle-state/$BOUCLE_ISSUE/agent-output.log"
      if [ -f "$AGENT_LOG" ]; then
        DRAFTED_VERDICT=$(awk '
                  /^<!-- boucle:verdict v=1 role=e2e/ { found=1 }
                  found { print; if ($0 ~ /^VERDICT: (PASS|FAIL|UNCERTAIN)/) { exit } }
              ' "$AGENT_LOG" 2> /dev/null || echo "")
        # If no boucle:verdict found, try the boucle:draft marker (first-pass
        # draft posted early per the post-early rule). Promote it to a
        # verdict by replacing the draft marker with the verdict marker.
        if [ -z "$DRAFTED_VERDICT" ]; then
          DRAFTED_VERDICT=$(awk '
                      /^<!-- boucle:draft role=e2e -->/ { found=1 }
                      found { print; if ($0 ~ /^VERDICT: (PASS|FAIL|UNCERTAIN)/) { exit } }
                  ' "$AGENT_LOG" 2> /dev/null || echo "")
          if [ -n "$DRAFTED_VERDICT" ]; then
            echo "[boucle] WARN: no boucle:verdict in log — promoting boucle:draft to verdict (step-limit fallback)."
            DRAFTED_VERDICT=$(printf '%s' "$DRAFTED_VERDICT" | sed "s|<!-- boucle:draft role=e2e -->|<!-- boucle:verdict v=1 role=e2e sha=$MR_HEAD -->|")
            # If the promoted draft has no VERDICT line, default to UNCERTAIN
            # (the agent posted a draft checklist but ran out of steps before
            # posting a final verdict with a VERDICT: line).
            if ! echo "$DRAFTED_VERDICT" | grep -qiE '^VERDICT: (PASS|FAIL|UNCERTAIN)'; then
              DRAFTED_VERDICT="$(printf '%s\n\nVERDICT: UNCERTAIN\n' "$DRAFTED_VERDICT")"
              echo "[boucle] WARN: promoted e2e draft had no VERDICT line — defaulting to UNCERTAIN."
            fi
          fi
        fi
        if [ -n "$DRAFTED_VERDICT" ] && echo "$DRAFTED_VERDICT" | grep -qiE '^VERDICT: (PASS|FAIL|UNCERTAIN)'; then
          echo "[boucle] Recovering drafted e2e verdict from agent log (step-limit fallback)."
          DRAFTED_VERDICT=$(echo "$DRAFTED_VERDICT" | sed '/^```$/d')
          forge_issue_note "$BOUCLE_ISSUE" "$DRAFTED_VERDICT"
          COMMENT=$(forge_issue_notes "$BOUCLE_ISSUE" 2> /dev/null \
            | jq -r '[.[] | select(.body | contains("<!-- boucle:verdict") and contains("role=e2e"))] | first | .body // empty' 2> /dev/null)
          # Reject a foreign-SHA re-fetch: a marker whose sha exists but differs
          # from the e2e head is not this run's verdict (AGENTS.md P4).
          NEW_FOUND_SHA=$(printf '%s' "$COMMENT" | grep -oE 'sha=[a-f0-9]+' | head -1 | cut -d= -f2 || true)
          if [ -n "$NEW_FOUND_SHA" ] && [ -n "$MR_HEAD_SHORT" ] && [ "$NEW_FOUND_SHA" != "$MR_HEAD_SHORT" ]; then
            echo "[boucle] REJECTED foreign-SHA e2e re-fetch: marker sha=$NEW_FOUND_SHA != head $MR_HEAD_SHORT. Not adopting."
            COMMENT=""
          fi
          VERDICT=$(echo "$COMMENT" | grep -oE '^VERDICT: (PASS|FAIL|UNCERTAIN)' | cut -d' ' -f2)
          if [ -n "$VERDICT" ]; then
            echo "[boucle] Step-limit fallback succeeded: recovered e2e verdict=$VERDICT."
          else
            echo "[boucle] Step-limit fallback failed: drafted verdict had no parsable VERDICT line."
          fi
        fi
      fi
    fi

    # Collapse duplicate e2e verdicts: replace the draft in place (PUT the
    # final verdict body onto the draft's note id so the #note_<id> anchor stays
    # stable) and delete redundant copies. Agent may post a v2; CI replaces the first.
    "$BOUCLE_HOME"/bin/collapse-duplicate-notes e2e "$BOUCLE_PROJECT_ID" "$BOUCLE_ISSUE" "$PRE_RUN_VERDICT_ID" "$BOUCLE_FORGE_HOST"
  fi

  # Record the verdict on the health record (see reviewer.sh for why this
  # exists). Written after every fallback has resolved, so the row carries the
  # verdict the loop acted on.
  # `no-verdict`, not UNCERTAIN — see the same distinction in reviewer.sh:
  # a posted UNCERTAIN is a judgement, an empty one is a run that produced
  # nothing, and only the second is a failure of the agent to do its job.
  boucle_health_outcome "$BOUCLE_ISSUE" "e2e" "${VERDICT:-no-verdict}" "" || true

  # ── Shared verdict routing (command-mode and agent-mode) ────────────
  # boucle:case-exhaustive-ok # PASS/FAIL/UNCERTAIN is the full VERDICT vocabulary; the one after-esac use reassigns the body first.
  case "$VERDICT" in
    PASS)
      # Post a deploy-success note on the issue BEFORE the terminal label so
      # the human sees the production URL. Lesson #59: note FIRST, label
      # SECOND — if the note cannot be posted, abort WITHOUT the label/close
      # so the issue stays in a retryable state (no mute state change).
      # forge_issue_note auto-stamps the <!-- boucle:agent --> marker.
      # shfmt off  # preserve exact string content
      DEPLOY_NOTE_BODY="✅ Successfully deployed to production.

## Production URL
${LIVE_URL:-n/a (command-mode e2e — no live URL)}

## Commit
${CI_COMMIT_SHA:-${MR_HEAD_SHORT:-unknown}}"
      # shfmt on
      if ! forge_issue_note "$BOUCLE_ISSUE" "$DEPLOY_NOTE_BODY"; then
        echo "FAIL: could not post deploy-success note on issue #$BOUCLE_ISSUE — aborting transition (no mute state change)." >&2
        exit 1
      fi
      set_boucle_label "$BOUCLE_ISSUE" "boucle:done" "boucle::status::done"
      # boucle:done is a board label, not a close state — close the issue too
      close_issue "$BOUCLE_ISSUE"
      # Refresh the board — the issue moved to done/closed (lesson #97).
      boucle_board_upsert || true
      # If this issue is a sub-issue, check whether all siblings are closed
      # and close the parent when the last sub-issue completes.
      maybe_close_parent "$BOUCLE_ISSUE" "$LIVE_URL"
      # Unblock dependents: if this sub-issue was a dependency of a sibling,
      # check whether that sibling's deps are now all closed and trigger it.
      maybe_unblock_dependents "$BOUCLE_ISSUE"
      ;;
    FAIL)
      # Loop closure: open a new issue in triage with the trace.
      # Title includes the original issue title so the new issue is
      # identifiable in the board without opening it.
      E2E_ORIG_DATA=$(forge_issue_get "$BOUCLE_ISSUE" 2> /dev/null || true)
      E2E_ORIG_TITLE=$(printf '%s' "$E2E_ORIG_DATA" | jq -r '.title // empty' | tr '\r\n\t' '   ' | sed 's/  */ /g; s/^ //; s/ $//' | cut -c1-60 | sed 's/ [^ ]*$//')
      # Inherit the parent linkage from the original issue so the follow-up
      # resolves to the same human author via resolve_reporter_id (which
      # walks one level up: issue → parent → parent.author.id). Without this,
      # the follow-up's author is the bot and the reviewer PASS branch
      # assigns the MR to the bot instead of the human.
      # Top-level issues have no parent to inherit: the follow-up ALWAYS
      # carries a QUALIFIED origin section (`<!-- boucle:e2e-origin v=1 iid=N -->`)
      # so resolve_reporter_id can still find the original human reporter
      # (consumer regression: MR assigned to up-bot after reviewer PASS).
      E2E_PARENT_IID=$(printf '%s' "$E2E_ORIG_DATA" | jq -r '.description // empty' | awk '/^## Parent issue[[:space:]]*$/{f=1;next}/^## /{f=0}f' | grep -oE '#[0-9]+' | head -1 | tr -d '#')
      # shfmt off  # preserve exact string content (matches the original YAML block-scalar value)
      E2E_PARENT_SECTION=""

      ## Parent issue
      #$E2E_PARENT_IID"
      # shfmt on
      # Carry the validated spec's criteria into the follow-up (#454): the
      # second loop must converge on the original contract PLUS the
      # regression, not on the regression alone. Degrades to a body that says
      # why it carries nothing — the follow-up is still created either way,
      # and the helper never returns non-zero.
      E2E_CRITERIA_SECTION=$(e2e_carried_criteria_section "$BOUCLE_ISSUE" "$E2E_ORIG_DATA" || true)
      E2E_NEW_TITLE="fix: ${E2E_ORIG_TITLE:-issue} — E2E failure (#$BOUCLE_ISSUE)"
      # shfmt off  # preserve exact string content (matches the original YAML block-scalar value)
      E2E_NEW_DESC="E2E verification failed for issue #$BOUCLE_ISSUE.

## Origin — E2E regression
<!-- boucle:e2e-origin v=1 iid=$BOUCLE_ISSUE -->
Follow-up of #$BOUCLE_ISSUE: production E2E verification failed after its $(forge_mr_term) was merged (see Trace below). This is a qualified follow-up link — NOT a parent/child relationship.

${E2E_CRITERIA_SECTION}

## Trace
$(echo "$COMMENT")

## Live URL
$LIVE_URL${E2E_PARENT_SECTION}"
      # shfmt on
      # forge_issue_create returns the new issue IID on stdout (empty on failure).
      E2E_NEW_IID=$(forge_issue_create "$E2E_NEW_TITLE" "$E2E_NEW_DESC" "boucle:triage,boucle::status::bot")
      # Assign the new follow-up issue to the bot (it's on the bot side).
      if [ -n "$E2E_NEW_IID" ] && [ "$E2E_NEW_IID" != "null" ] && [ -n "${BOUCLE_BOT_ID:-}" ]; then
        # forge_issue_assign is best-effort; surface failure loudly
        # (mirrors the original curl || exit 1 guard).
        if ! forge_issue_assign "$E2E_NEW_IID" "$BOUCLE_BOT_ID"; then
          echo "ERROR: bot reassign failed for issue (BOUCLE_BOT_ID=$BOUCLE_BOT_ID set but forge call failed)" >&2
          exit 1
        fi
      fi
      # Close the original issue: work is transferred to the follow-up.
      # Post a link comment so the human can trace from #29 → #32, then
      # close #29 and cascade the parent (mirrors PASS branch behavior).
      # shfmt off  # preserve exact string content (matches the original YAML block-scalar value)
      E2E_LINK_BODY="<!-- boucle:e2e-fail v=1 iid=$BOUCLE_ISSUE followup=$E2E_NEW_IID -->
E2E verification FAILED. A follow-up issue #$E2E_NEW_IID has been opened in triage to fix the defect.

## Live URL
${BOUCLE_LIVE_URL:-unknown}

## E2E trace
\`\`\`
$(printf '%s' "${COMMENT:-}" | head -c 4000)
\`\`\`

Closing this issue — work continues in #$E2E_NEW_IID."
      # shfmt on
      forge_issue_note "$BOUCLE_ISSUE" "$E2E_LINK_BODY"
      set_boucle_label "$BOUCLE_ISSUE" "boucle:done" "boucle::status::done"
      close_issue "$BOUCLE_ISSUE"
      # Refresh the board — the issue moved to done/closed (lesson #97).
      boucle_board_upsert || true
      maybe_close_parent "$BOUCLE_ISSUE"
      maybe_unblock_dependents "$BOUCLE_ISSUE"
      ;;
    UNCERTAIN)
      # Genuinely UNCERTAIN verdict (agent posted VERDICT: UNCERTAIN).
      # NOT a catch-all for empty VERDICT — see reviewer job + AGENTS.md
      # lesson #43. Empty VERDICT is handled by the post-case assertion
      # below (re-trigger e2e or escalate to human).
      # Post a human-facing explanation so the human knows why the issue
      # landed at boucle:human. Without this, the human sees only the label
      # change with no context. Note BEFORE the terminal label — never a
      # muted boucle:human.
      E2E_TRACE=$(printf '%s' "${COMMENT:-}" | head -c 4000)
      # shfmt off  # preserve exact string content (matches the original YAML block-scalar value)
      E2E_ESCALATION_BODY="<!-- boucle:e2e-escalation v=1 iid=$BOUCLE_ISSUE verdict=uncertain -->
E2E verification could not reach a confident verdict. Human review needed.

## Live URL
${BOUCLE_LIVE_URL:-unknown}

## Agent trace (truncated)
\`\`\`
${E2E_TRACE:-no verdict comment was posted by the agent}
\`\`\`"
      # shfmt on
      if ! forge_issue_note "$BOUCLE_ISSUE" "$E2E_ESCALATION_BODY"; then
        echo "FAIL: escalation note could not be posted on issue #$BOUCLE_ISSUE — NOT escalating to boucle:human (retry instead of muting)." >&2
        exit 1
      fi
      set_boucle_label "$BOUCLE_ISSUE" "boucle:human" "boucle::status::human"
      ;;
  esac

  if [ -z "$VERDICT" ]; then
    # Post a human-facing explanation before failing the job. The agent
    # ran but posted no parsable verdict (step limit, crash, or empty
    # output). Without this comment the human sees only a failed pipeline.
    ITERATION="${BOUCLE_ITERATION:-1}"
    MAX_ITER="${BOUCLE_MAX_ITERATIONS:-5}"
    E2E_LOG_TAIL=""
    AGENT_LOG="$BOUCLE_WORKSPACE/.boucle-state/$BOUCLE_ISSUE/agent-output.log"
    if [ -f "$AGENT_LOG" ]; then
      E2E_LOG_TAIL=$(tail -c 4000 "$AGENT_LOG" 2> /dev/null || echo "")
    fi
    if [ "$ITERATION" -lt "$MAX_ITER" ]; then
      echo "Re-triggering e2e (iteration $((ITERATION + 1))/$MAX_ITER)."
      chain_to_role "$BOUCLE_ISSUE" "e2e" BOUCLE_ITERATION=$((ITERATION + 1))
    else
      # Note BEFORE the terminal label — never a muted boucle:human.
      # shfmt off  # preserve exact string content (matches the original YAML block-scalar value)
      E2E_ESCALATION_BODY="<!-- boucle:e2e-escalation v=1 iid=$BOUCLE_ISSUE verdict=empty -->
E2E agent did not post a parsable verdict after $MAX_ITER attempts. Human review needed.

The agent ran against \`${BOUCLE_LIVE_URL:-the live URL}\` but exited without posting a \`VERDICT:\` comment. This usually means it hit the step limit or crashed before completing.

## Live URL
${BOUCLE_LIVE_URL:-unknown}

## Agent log tail (last 4000 chars)
\`\`\`
${E2E_LOG_TAIL:-no agent log was captured}
\`\`\`"
      # shfmt on
      if ! forge_issue_note "$BOUCLE_ISSUE" "$E2E_ESCALATION_BODY"; then
        echo "FAIL: escalation note could not be posted on issue #$BOUCLE_ISSUE — NOT escalating to boucle:human (retry instead of muting)." >&2
        exit 1
      fi
      set_boucle_label "$BOUCLE_ISSUE" "boucle:human" "boucle::status::human"
    fi
    echo "FAIL: e2e verdict not parsable" >&2
    exit 1
  fi
}
