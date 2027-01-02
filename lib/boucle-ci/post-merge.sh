#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2154
# post-merge stage — deploy-wait + e2e trigger (unlocked, runs after merger)
# Extracted from .gitlab-ci.yml post-merge job
# Runs WITHOUT the boucle-merge concurrency lock so the next approved MR can
# start merging immediately instead of waiting for deploy to finish.
#
# Modes:
#   self (default) — run BOUCLE_DEPLOY_CMD, wait for deploy pipeline, extract URL
#   external       — skip deploy, wait for consumer's own CI on merged commit

boucle_ci_post_merge() {
  set +o pipefail
  export BOUCLE_ISSUE="${BOUCLE_ISSUE:?BOUCLE_ISSUE must be set}"
  local live_url=""

  if boucle_is_external_deploy; then
    # ── External mode: wait for consumer's own CI ─────────────────
    echo "External deploy mode — waiting for consumer's own CI on merged commit..."

    # BOUCLE_LIVE_URL is required in external mode UNLESS command-mode e2e is
    # active (BOUCLE_E2E_COMMAND set) — the verify command doesn't need a URL.
    if [ -z "${BOUCLE_LIVE_URL:-}" ] && [ -z "${BOUCLE_E2E_COMMAND:-}" ]; then
      echo "FAIL: BOUCLE_LIVE_URL must be set in external deploy mode (or set BOUCLE_E2E_COMMAND for command-mode e2e)" >&2
      exit 1
    fi
    live_url="${BOUCLE_LIVE_URL:-}"

    # Wait for check suites on the merged commit
    local head_sha wait_sec attempt max_attempts
    head_sha=$(git rev-parse HEAD)
    wait_sec="${BOUCLE_EXTERNAL_DEPLOY_WAIT:-600}"
    wait_sec=$(echo "$wait_sec" | tr -cd '0-9')
    [ -z "$wait_sec" ] || [ "$wait_sec" -eq 0 ] 2> /dev/null && wait_sec=600
    max_attempts=$((wait_sec / 10))
    [ "$max_attempts" -lt 1 ] && max_attempts=1
    attempt=0
    local all_done=true
    while [ "$attempt" -lt "$max_attempts" ]; do
      attempt=$((attempt + 1))
      local check_data all_concluded pending_count
      check_data=$(forge_commit_check_suites "$head_sha")
      # Vocabulary-agnostic pending detection: treat as pending when
      # .conclusion is null OR .status/pending in {queued,in_progress,pending,running}
      pending_count=$(echo "$check_data" | jq -r '
        def is_pending: . == "queued" or . == "in_progress" or . == "pending" or . == "running";
        [.[] | select(.conclusion == null or (.conclusion | is_pending) or (.status | is_pending))]
        | length' 2> /dev/null || echo 1)
      if [ "$pending_count" -eq 0 ]; then
        echo "All check suites concluded for commit ${head_sha:0:12} (after ~$((attempt * 10))s)"
        all_done=true
        break
      fi
      if [ "$attempt" -ge "$max_attempts" ]; then
        all_done=false
        break
      fi
      echo "Waiting for check suites on ${head_sha:0:12} — $pending_count still pending (attempt $attempt/$max_attempts)"
      sleep 10
    done

    if [ "$all_done" != "true" ]; then
      echo "FAIL: external deploy wait timed out after ${wait_sec}s — check suites on ${head_sha:0:12} did not conclude" >&2
      local note_body="⚠️ External deploy wait timed out after ${wait_sec}s. The consumer's own CI/CD did not complete for commit ${head_sha:0:12}. Check the repo's CI/CD status manually.\n\nBOUCLE_LIVE_URL=$live_url"
      if ! forge_issue_note "$BOUCLE_ISSUE" "${note_body}"; then
        echo "FAIL: external deploy wait timed out (note could not be posted)" >&2
        exit 1
      fi
      set_boucle_label "$BOUCLE_ISSUE" "boucle:human" "boucle::status::human"
      exit 1
    fi

    # Check for any suite that concluded with failure/cancelled/timed_out/action_required
    local failed_count
    failed_count=$(echo "$check_data" | jq -r '[.[] | select(.conclusion == "failure" or .conclusion == "cancelled" or .conclusion == "timed_out" or .conclusion == "action_required")] | length' 2> /dev/null || echo 0)
    if [ "$failed_count" -gt 0 ]; then
      echo "FAIL: $failed_count check suite(s) failed for commit ${head_sha:0:12}" >&2
      local note_body="⚠️ External deploy CI failed: $failed_count check suite(s) concluded with failure for commit ${head_sha:0:12}. The consumer's own CI/CD reported errors.\n\nBOUCLE_LIVE_URL=$live_url"
      if ! forge_issue_note "$BOUCLE_ISSUE" "${note_body}"; then
        echo "FAIL: external deploy CI failed (note could not be posted)" >&2
        exit 1
      fi
      set_boucle_label "$BOUCLE_ISSUE" "boucle:human" "boucle::status::human"
      exit 1
    fi

    echo "External deploy complete. Target URL: $live_url"
  else
    # ── Self mode: build + deploy directly ─────────────────────────
    # No push-triggered deploy job ever fires for the merge: every loop job
    # requires CI_PIPELINE_SOURCE == "trigger" (.gitlab-ci.yml), so the push
    # of the merge commit starts nothing. Post-merge performs the deploy
    # itself via boucle_do_deploy instead of polling for a pipeline that can
    # never be observed. (The reason used to be the [skip ci] marker the
    # worker commits carried; that convention is gone and the job rules are
    # what makes the poll dead code — see lesson #110.)
    echo "Self deploy mode — building and deploying..."
    local deploy_url deploy_stderr
    deploy_stderr=$(mktemp)
    deploy_url=$(boucle_do_deploy 2> "${deploy_stderr}") || {
      # Self mode deploy failure: post note first (note-first), then label
      local post_merge_sha post_merge_note attempt_count classification
      post_merge_sha=$(git rev-parse HEAD)
      # Count "attempt N/M" lines in stderr to determine attempts made.
      # NEVER write `grep -c … || echo 1`: grep -c PRINTS 0 and exits 1 when
      # nothing matches, so the fallback is appended to the zero and the
      # variable becomes the two-line string "0\n1".
      attempt_count=$(grep -c "attempt [0-9]*/" "${deploy_stderr}" 2> /dev/null) || true
      case "${attempt_count}" in
        '' | 0 | *[!0-9]*) attempt_count=1 ;;
      esac
      # Extract the last FAIL classification from stderr. The fallback cannot
      # ride a `||` either: sed succeeds on empty input, so the substitution
      # would yield an empty string instead of "unknown".
      classification=$(grep "FAIL:" "${deploy_stderr}" 2> /dev/null | tail -1 | sed 's/.*FAIL: //') || true
      [ -n "${classification}" ] || classification="unknown"
      post_merge_note="⚠️ Deploy failed in self mode on commit ${post_merge_sha:0:12}. Attempts: ${attempt_count}, last classification: ${classification}"
      if ! forge_issue_note "$BOUCLE_ISSUE" "${post_merge_note}"; then
        echo "FAIL: deploy failed in post-merge self mode (note could not be posted)" >&2
        rm -f "${deploy_stderr}"
        exit 1
      fi
      if ! set_boucle_label "$BOUCLE_ISSUE" "boucle:human" "boucle::status::human"; then
        echo "FAIL: deploy failed in post-merge self mode (could not label boucle:human)" >&2
        rm -f "${deploy_stderr}"
        exit 1
      fi
      rm -f "${deploy_stderr}"
      echo "FAIL: deploy failed in post-merge self mode" >&2
      exit 1
    }
    cat "${deploy_stderr}" >&2
    rm -f "${deploy_stderr}"

    # Resolve live URL: use the deploy URL if boucle_do_deploy returned one,
    # otherwise fall through to boucle_resolve_live_url (handles $CI_PAGES_URL
    # for gitlab-pages, boucle_github_pages_url for github-pages, and
    # BOUCLE_LIVE_URL / BOUCLE_PRODUCTION_URL overrides).
    if [ -n "$deploy_url" ]; then
      live_url="$deploy_url"
    else
      live_url=$(boucle_resolve_live_url "")
    fi
  fi

  # Trigger e2e WITH BOUCLE_ISSUE set → enables maybe_close_parent
  chain_to_role "$BOUCLE_ISSUE" "e2e" BOUCLE_LIVE_URL="$live_url"
  echo "Triggered e2e for issue #$BOUCLE_ISSUE with LIVE_URL=$live_url"
}
