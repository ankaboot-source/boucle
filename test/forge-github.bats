#!/usr/bin/env bats
# test/forge-github.bats — tests for bin/forge/github.sh.
#
# The GitHub forge backend translates the GitLab-style field names the
# engine's callers use (e.g. "description") into the GitHub REST API's
# field names (e.g. "body"). forge_issue_get already normalises body→
# description on read; forge_issue_update MUST normalise description→body
# on write, or every in-place board refresh and every depends-on marker
# write is a silent no-op (the PATCH returns 200, GitHub ignores the
# unknown field, nothing changes).

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
}

@test "github forge_issue_update maps description→body (the board refresh bug)" {
  run bash -c '
    BOUCLE_PROJECT_ID="test/repo"
    captured=()
    gh() {
      [ "$1" = "api" ] || return 0
      shift
      captured+=("$@")
    }
    _gh_api_silent() { GH_TOKEN=x gh api "$@" > /dev/null 2>&1 || return $?; }
    source bin/forge/github.sh
    forge_issue_update 42 "description" "NEW BODY"
    printf "%s " "${captured[@]}"
  '
  assert_success
  refute_output --partial "description="
  assert_output --partial "body=NEW BODY"
}

@test "github forge_issue_update passes title through unchanged" {
  run bash -c '
    BOUCLE_PROJECT_ID="test/repo"
    captured=()
    gh() {
      [ "$1" = "api" ] || return 0
      shift
      captured+=("$@")
    }
    _gh_api_silent() { GH_TOKEN=x gh api "$@" > /dev/null 2>&1 || return $?; }
    source bin/forge/github.sh
    forge_issue_update 42 "title" "Hello"
    printf "%s " "${captured[@]}"
  '
  assert_success
  assert_output --partial "title=Hello"
}

@test "github forge_issue_get normalises .body into .description on read" {
  run bash -c '
    BOUCLE_PROJECT_ID="test/repo"
    gh() {
      [ "$1" = "api" ] || return 0
      printf '"'"'{"number":7,"body":"read me","title":"t"}'"'"'
    }
    _gh_api() { GH_TOKEN=x gh api --paginate "$@" 2> /dev/null; }
    source bin/forge/github.sh
    forge_issue_get 7 | jq -r ".description"
  '
  assert_success
  assert_output "read me"
}

@test "forge_mr_approve_instruction is forge-aware (GitHub has no Approve button)" {
  # GitHub has no "Approve" button — approval is via an approving code review.
  # GitLab has the Approve button. The instruction MUST match the forge.
  run bash -c 'export BOUCLE_FORGE=github; source bin/forge/common.sh; forge_mr_approve_instruction'
  assert_success
  assert_output --partial "approving review"
  refute_output --partial "Approve button"

  run bash -c 'export BOUCLE_FORGE=gitlab; source bin/forge/common.sh; forge_mr_approve_instruction'
  assert_success
  assert_output --partial "Approve** button"
}

@test "forge_mr_approve_instruction: mono-user is forge-appropriate (approved on GitHub, 👍 on GitLab)" {
  # In mono-user mode the human IS the bot — the PR author is the approver.
  # Neither GitHub nor GitLab reliably counts an author'"'"'s own approval, so
  # a human signal on the PR is the ONLY reliable MR gate. The signal is
  # forge-appropriate: `approved` magic word on GitHub (issue_comment webhook
  # fires reliably; reactions have NO webhook on GitHub) or 👍 emoji on GitLab
  # (emoji webhook fires reliably). The instruction MUST point at the right
  # signal per forge.
  # Regression (on a consumer, 2026-08-18): the doctor auto-merged on the
  # PASS verdict alone — the gate was decorative. The human gate is now mandatory.
  run bash -c 'export BOUCLE_FORGE=github BOUCLE_MONO_USER=true; source bin/forge/common.sh; forge_mr_approve_instruction'
  assert_success
  assert_output --partial "approved"
  refute_output --partial "approving review"
  refute_output --partial "👍"

  run bash -c 'export BOUCLE_FORGE=gitlab BOUCLE_MONO_USER=true; source bin/forge/common.sh; forge_mr_approve_instruction'
  assert_success
  assert_output --partial "👍"
  refute_output --partial "Approve** button"

  # Bot mode stays per-forge (native Approve / approving review works when
  # the approver is a distinct account from the author).
  run bash -c 'export BOUCLE_FORGE=github BOUCLE_MONO_USER=false; source bin/forge/common.sh; forge_mr_approve_instruction'
  assert_success
  assert_output --partial "approving review"

  run bash -c 'export BOUCLE_FORGE=gitlab BOUCLE_MONO_USER=false; source bin/forge/common.sh; forge_mr_approve_instruction'
  assert_success
  assert_output --partial "Approve** button"
}

@test "github forge_ci_var_set uses gh variable set (not secret set)" {
  # The version needs to be READABLE (bin/update compares current vs upstream),
  # so it must be a GitHub Actions Variable (plaintext), NOT a Secret
  # (write-only). forge_ci_var_set MUST route through `gh variable set`.
  # NOTE: forge_ci_var_set pipes the value into gh (`echo | gh variable set`),
  # so gh runs in a subshell — the mock must echo its args to stdout rather
  # than capture into an array (functions/arrays don't propagate to subshells).
  run bash -c '
    BOUCLE_PROJECT_ID="test/repo"
    gh() {
      printf "%s " "$@"
    }
    source bin/forge/github.sh
    forge_ci_var_set "BOUCLE_VERSION" "abc123"
  '
  assert_success
  assert_output --partial "variable set"
  assert_output --partial "BOUCLE_VERSION"
  assert_output --partial "test/repo"
  refute_output --partial "secret set"
}

@test "github forge_ci_var_get uses gh variable get" {
  run bash -c '
    BOUCLE_PROJECT_ID="test/repo"
    gh() {
      [ "$1" = "variable" ] && [ "$2" = "get" ] || return 0
      printf "abc123"
    }
    source "$PWD/bin/forge/github.sh"
    forge_ci_var_get "BOUCLE_VERSION"
  '
  assert_success
  assert_output "abc123"
}

@test "github forge_ci_var_list uses gh variable list" {
  run bash -c '
    BOUCLE_PROJECT_ID="test/repo"
    gh() {
      [ "$1" = "variable" ] && [ "$2" = "list" ] || return 0
      printf "NAME  VALUE\nBOUCLE_VERSION  abc123\nOTHER  x\n"
    }
    source "$PWD/bin/forge/github.sh"
    forge_ci_var_list
  '
  assert_success
  assert_output --partial "BOUCLE_VERSION"
  assert_output --partial "OTHER"
}

# ── forge_mr_merge: MUST echo the merge commit SHA on success ────────────
# The merger (lib/boucle-ci/merger.sh) captures the output as MERGE_SHA and
# treats an empty value as "merge API call failed" → boucle:human escalation.
# forge_mr_merge used _gh_api_silent (discards the response) and returned 0
# without echoing anything, so EVERY successful GitHub merge was reported as
# a failure. The PR was actually merged, but the loop escalated to human and
# never chained to post-merge (merged code never deployed). Observed on the
# a consumer both merged but reported as failed.

@test "github forge_mr_merge echoes the merge commit SHA on a clean merge" {
  run bash -c '
    BOUCLE_PROJECT_ID="test/repo"
    gh() {
      [ "$1" = "api" ] || return 0
      if [[ " $* " == *"-X PUT"* && " $* " == *"/merge"* ]]; then
        printf "%s" "{\"sha\":\"abc123def456789\",\"merged\":true,\"message\":\"ok\"}"
      elif [[ " $* " == *"/pulls/"* ]]; then
        printf "%s" "{\"mergeable_state\":\"clean\"}"
      fi
    }
    source bin/forge/github.sh
    forge_mr_merge 42
  '
  assert_success
  assert_output "abc123def456789"
}

@test "github forge_mr_merge waits out unstable, then merges once checks go clean" {
  # unstable = mergeable BUT non-required checks failing/pending. The merge
  # MUST wait for the checks to settle and merge on clean — not merge
  # immediately (2026-08: merging on unstable landed red code on main).
  run bash -c '
    BOUCLE_PROJECT_ID="test/repo"
    BOUCLE_MERGE_POLL_SLEEP=0
    cnt=$(mktemp)
    echo 0 > "$cnt"
    gh() {
      [ "$1" = "api" ] || return 0
      if [[ " $* " == *"-X PUT"* && " $* " == *"/merge"* ]]; then
        printf "%s" "{\"sha\":\"deadbeef\",\"merged\":true}"
      elif [[ " $* " == *"/pulls/"* ]]; then
        n=$(cat "$cnt")
        echo $((n + 1)) > "$cnt"
        if [ "$n" -eq 0 ]; then
          printf "%s" "{\"mergeable_state\":\"unstable\"}"
        else
          printf "%s" "{\"mergeable_state\":\"clean\"}"
        fi
      fi
    }
    source bin/forge/github.sh
    forge_mr_merge 42
  '
  assert_success
  assert_output "deadbeef"
}

@test "github forge_mr_merge refuses to merge when checks stay red (unstable)" {
  # If the checks never go green, the merge MUST be refused — merging would
  # put code that fails the repo'"'"'s own gate on the default branch. The
  # merger treats the empty SHA as a failed merge and escalates.
  run bash -c '
    BOUCLE_PROJECT_ID="test/repo"
    BOUCLE_MERGE_POLL_MAX=2
    BOUCLE_MERGE_POLL_SLEEP=0
    gh() {
      [ "$1" = "api" ] || return 0
      if [[ " $* " == *"-X PUT"* && " $* " == *"/merge"* ]]; then
        printf "%s" "{\"sha\":\"must-not-merge\",\"merged\":true}"
      elif [[ " $* " == *"/pulls/"* ]]; then
        printf "%s" "{\"mergeable_state\":\"unstable\"}"
      fi
    }
    source bin/forge/github.sh
    forge_mr_merge 42
  '
  assert_failure
  assert_output --partial "refusing to merge red checks"
  refute_output --partial "must-not-merge"
}

@test "github forge_mr_merge_status maps unstable to checking (never mergeable)" {
  # The merger polls forge_mr_merge_status before merging. Reporting
  # "mergeable" while checks are red let the merger merge PRs that fail the
  # check gate (2026-08: recurring shfmt failures merged through to main).
  run bash -c '
    BOUCLE_PROJECT_ID="test/repo"
    gh() {
      [ "$1" = "api" ] || return 0
      printf "%s" "{\"mergeable_state\":\"unstable\"}"
    }
    source bin/forge/github.sh
    forge_mr_merge_status 42
  '
  assert_success
  assert_output "checking"

  run bash -c '
    BOUCLE_PROJECT_ID="test/repo"
    gh() {
      [ "$1" = "api" ] || return 0
      printf "%s" "{\"mergeable_state\":\"clean\"}"
    }
    source bin/forge/github.sh
    forge_mr_merge_status 42
  '
  assert_success
  assert_output "mergeable"
}

@test "github forge_mr_merge echoes nothing on stdout when the merge PUT fails" {
  run bash -c '
    BOUCLE_PROJECT_ID="test/repo"
    gh() {
      [ "$1" = "api" ] || return 0
      if [[ " $* " == *"-X PUT"* && " $* " == *"/merge"* ]]; then
        echo "gh: HTTP 409: Pull Request is not mergeable" >&2
        return 1
      elif [[ " $* " == *"/pulls/"* ]]; then
        printf "%s" "{\"mergeable_state\":\"clean\"}"
      fi
    }
    source bin/forge/github.sh
    out=$(forge_mr_merge 42 2>/dev/null)
    echo "out=[$out]"
  '
  assert_success
  assert_output --partial "out=[]"
}

@test "github forge_mr_merge surfaces the gh api stderr when the PUT returns no SHA" {
  # Regression: _gh_api added --paginate to a PUT, gh rejected it on
  # stderr (which _gh_api discarded), resp was empty, and the merger
  # reported "merge API call failed" even though the PUT never ran.
  # The fix calls gh api directly and captures stderr so the failure is
  # diagnosable. See an incident on a consumer (merge reported as failed, was
  # actually merged manually as a workaround).
  run bash -c '
    BOUCLE_PROJECT_ID="test/repo"
    gh() {
      [ "$1" = "api" ] || return 0
      if [[ " $* " == *"-X PUT"* && " $* " == *"/merge"* ]]; then
        echo "the \`--paginate\` option is not supported for non-GET requests" >&2
        return 1
      elif [[ " $* " == *"/pulls/"* ]]; then
        printf "%s" "{\"mergeable_state\":\"clean\"}"
      fi
    }
    source bin/forge/github.sh
    forge_mr_merge 42 >/dev/null
  '
  assert_success
  assert_output --partial "returned no SHA"
  assert_output --partial "--paginate"
}

@test "github forge_mr_merge never passes --paginate to a PUT (the silent-failure bug)" {
  # The root cause: _gh_api adds --paginate, which gh rejects for non-GET
  # requests. forge_mr_merge MUST call gh api directly for the PUT. This
  # test fails if the merge PUT is ever routed through _gh_api again.
  run bash -c '
    BOUCLE_PROJECT_ID="test/repo"
    gh() {
      [ "$1" = "api" ] || return 0
      if [[ " $* " == *"-X PUT"* && " $* " == *"/merge"* ]]; then
        # If --paginate ever leaks into the PUT, fail loudly.
        if [[ " $* " == *"--paginate"* ]]; then
          echo "BUG: --paginate reached the merge PUT" >&2
          return 1
        fi
        printf "%s" "{\"sha\":\"abc123\",\"merged\":true}"
      elif [[ " $* " == *"/pulls/"* ]]; then
        printf "%s" "{\"mergeable_state\":\"clean\"}"
      fi
    }
    source bin/forge/github.sh
    forge_mr_merge 42
  '
  assert_success
  assert_output "abc123"
}

@test "github forge_mr_merge returns non-zero on a dirty (conflict) state" {
  run bash -c '
    BOUCLE_PROJECT_ID="test/repo"
    gh() {
      [ "$1" = "api" ] || return 0
      printf "%s" "{\"mergeable_state\":\"dirty\"}"
    }
    source bin/forge/github.sh
    forge_mr_merge 42
  '
  assert_failure
  assert_output --partial "merge conflicts"
}

@test "github forge_pipeline_list_active lists queued and pending runs alongside in_progress (#271)" {
  tmp=$(mktemp -d)
  LOG="$tmp/calls.log"
  run env TEST_LOG="$LOG" bash -c '
    BOUCLE_PROJECT_ID="test/repo"
    gh() {
      [ "$1" = "api" ] || return 0
      shift
      printf "%s\n" "$*" >> "$TEST_LOG"
      printf "{\"workflow_runs\":[]}\n"
    }
    source bin/forge/github.sh
    forge_pipeline_list_active 42
  '
  assert_success
  assert_output "[]"
  for st in in_progress queued pending; do
    run grep -q "actions/runs?status=$st" "$LOG"
    assert_success
  done
  rm -rf "$tmp"
}

@test "github forge_issue_label_events returns [] so the doctor label-age guard fails open (#271)" {
  run bash -c '
    BOUCLE_PROJECT_ID="test/repo"
    gh() { return 1; }
    source bin/forge/github.sh
    forge_issue_label_events 42
  '
  assert_success
  assert_output "[]"
}

@test "github forge_mr_lookup_by_branch respects the branch boundary (boucle/7 never matches boucle/70-*)" {
  # Auto-close runs the lookup for every unlabelled issue (#357); a bare
  # startswith prefix would let issue 7 close on issue 70's merged PR.
  run bash -c '
    BOUCLE_PROJECT_ID="test/repo"
    source bin/forge/github.sh
    _gh_api() {
      case "$*" in
        *"head=test:boucle%2F7"*) printf "%s\n" "[]" ;;
        *"pulls?state=closed"*) printf "%s\n" "[{\"number\":99,\"head\":{\"ref\":\"boucle/70-other\"},\"merged_at\":\"2026-01-01T00:00:00Z\"},{\"number\":12,\"head\":{\"ref\":\"boucle/7-fix\"},\"merged_at\":\"2026-01-01T00:00:00Z\"}]" ;;
        *) printf "%s\n" "[]" ;;
      esac
    }
    forge_mr_lookup_by_branch "boucle/7" merged
  '
  assert_success
  assert_output "12"
}

@test "github _gh_api survives an unset BOUCLE_TOKEN under set -u (local gh auth)" {
  run bash -c '
    set -u
    unset BOUCLE_TOKEN
    BOUCLE_PROJECT_ID="test/repo"
    gh() { printf "%s\n" "[]"; }
    source bin/forge/github.sh
    _gh_api "/repos/test/repo/issues/1"
  '
  assert_success
  assert_output "[]"
}

# ── forge_issue_list_closed_recent ───────────────────────────────────────
# Related-issues discovery (#385) lists up to 100 recently closed issues,
# excluding pull requests. GitHub's /issues endpoint returns PRs alongside
# issues (marked by a pull_request key), so they are filtered client-side;
# pages are fetched one at a time, at most three, stopping at 100 gathered
# issues or a page with fewer than 100 raw entries.

@test "github forge_issue_list_closed_recent: 100 entries with 40 pull requests give the 60 issues" {
  tmp=$(mktemp -d)
  LOG="$tmp/calls.log"
  cat > "$tmp/run.sh" <<'SCRIPT'
set -euo pipefail
BOUCLE_PROJECT_ID="test/repo"
gh() {
  [ "$1" = "api" ] || return 0
  shift
  printf '%s\n' "$*" >> "$TEST_LOG"
  case "$*" in
    *"page=2"*) printf '[]\n' ;;
    *"page=1"*)
      jq -nc '[range(0;100) as $i | (100 - $i) as $n |
        {number: $n, title: "Issue \($n)", body: "Body \($n)",
         state: "closed", labels: [{name: "bug"}],
         closed_at: "2026-12-01T00:00:00Z"}
        + (if ($i % 5) >= 3 then {pull_request: {url: "https://example.invalid/pr"}} else {} end)]'
      ;;
  esac
}
source bin/forge/github.sh
forge_issue_list_closed_recent
SCRIPT
  run env TEST_LOG="$LOG" bash "$tmp/run.sh"
  assert_success
  result="$output"
  run jq -r 'length' <<< "$result"
  assert_output "60"
  run jq -r '[.[] | select(has("pull_request"))] | length' <<< "$result"
  assert_output "0"
  run jq -r '.[0].iid' <<< "$result"
  assert_output "100"
  run jq -r 'all(.[]; .description == ("Body " + (.iid | tostring)))' <<< "$result"
  assert_output "true"
  run jq -cS '.[0]' <<< "$result"
  assert_output '{"closed_at":"2026-12-01T00:00:00Z","description":"Body 100","iid":100,"labels":[{"name":"bug"}],"state":"closed","title":"Issue 100"}'
  run grep -q "page=1" "$LOG"
  assert_success
  run grep -q "page=2" "$LOG"
  assert_success
  run grep -q "state=closed" "$LOG"
  assert_success
  rm -rf "$tmp"
}

@test "github forge_issue_list_closed_recent: [] and a non-zero status on failure" {
  tmp=$(mktemp -d)
  cat > "$tmp/run.sh" <<'SCRIPT'
set -euo pipefail
BOUCLE_PROJECT_ID="test/repo"
case "$1" in
  exit) gh() { [ "$1" = "api" ] || return 0; printf '[{"number":1}]\n'; return 1; } ;;
  empty) gh() { [ "$1" = "api" ] || return 0; :; } ;;
  object) gh() { [ "$1" = "api" ] || return 0; printf '{"message":"Not Found"}\n'; } ;;
  garbage) gh() { [ "$1" = "api" ] || return 0; printf 'not json\n'; } ;;
esac
source bin/forge/github.sh
rc=0
out=$(forge_issue_list_closed_recent) || rc=$?
printf '%s\n' "$out"
exit "$rc"
SCRIPT
  for mode in exit empty object garbage; do
    run bash "$tmp/run.sh" "$mode"
    assert_failure
    assert_output "[]"
  done
  rm -rf "$tmp"
}

@test "github forge_issue_list_closed_recent: failure on page 2 keeps page 1 and returns 0" {
  tmp=$(mktemp -d)
  LOG="$tmp/calls.log"
  cat > "$tmp/run.sh" <<'SCRIPT'
set -euo pipefail
BOUCLE_PROJECT_ID="test/repo"
mode="${1:-exit}"
gh() {
  [ "$1" = "api" ] || return 0
  shift
  printf '%s\n' "$*" >> "$TEST_LOG"
  case "$*" in
    *"page=2"*)
      if [ "$mode" = "object" ]; then
        printf '{"message":"boom"}\n'
        return 0
      fi
      return 1
      ;;
    *"page=1"*)
      jq -nc '[range(0;100) as $i | (100 - $i) as $n |
        {number: $n, title: "Issue \($n)", body: "Body \($n)",
         state: "closed", labels: [], closed_at: "2026-12-01T00:00:00Z"}
        + (if $i == 50 then {pull_request: {url: "https://example.invalid/pr"}} else {} end)]'
      ;;
  esac
}
source bin/forge/github.sh
forge_issue_list_closed_recent
SCRIPT
  for mode in exit object; do
    run env TEST_LOG="$LOG" bash "$tmp/run.sh" "$mode"
    assert_success
    result="$output"
    run jq -r 'length' <<< "$result"
    assert_output "99"
    run jq -r '.[0].iid' <<< "$result"
    assert_output "100"
    run jq -r 'all(.[]; (has("pull_request") | not))' <<< "$result"
    assert_output "true"
  done
  run grep -q "page=2" "$LOG"
  assert_success
  rm -rf "$tmp"
}

@test "github forge_issue_list_closed_recent: stops at 100 issues" {
  tmp=$(mktemp -d)
  LOG="$tmp/calls.log"
  cat > "$tmp/run.sh" <<'SCRIPT'
set -euo pipefail
BOUCLE_PROJECT_ID="test/repo"
gh() {
  [ "$1" = "api" ] || return 0
  shift
  printf '%s\n' "$*" >> "$TEST_LOG"
  case "$*" in
    *"page=1"*)
      jq -nc '[range(0;100) as $i | (100 - $i) as $n |
        {number: $n, title: "Issue \($n)", body: "Body \($n)",
         state: "closed", labels: [], closed_at: "2026-12-01T00:00:00Z"}]'
      ;;
    *)
      jq -nc '[range(0;100) as $i |
        {number: 1000 + $i, title: "Extra", body: "x",
         state: "closed", labels: [], closed_at: "2026-12-01T00:00:00Z"}]'
      ;;
  esac
}
source bin/forge/github.sh
forge_issue_list_closed_recent
SCRIPT
  run env TEST_LOG="$LOG" bash "$tmp/run.sh"
  assert_success
  result="$output"
  run jq -r 'length' <<< "$result"
  assert_output "100"
  run jq -r '.[0].iid' <<< "$result"
  assert_output "100"
  run jq -r '.[99].iid' <<< "$result"
  assert_output "1"
  run grep -c . "$LOG"
  assert_output "1"
  run grep -q "page=2" "$LOG"
  assert_failure
  rm -rf "$tmp"
}

@test "github forge_issue_list_closed_recent: truncates to 100 issues across pages" {
  tmp=$(mktemp -d)
  LOG="$tmp/calls.log"
  cat > "$tmp/run.sh" <<'SCRIPT'
set -euo pipefail
BOUCLE_PROJECT_ID="test/repo"
gh() {
  [ "$1" = "api" ] || return 0
  shift
  printf '%s\n' "$*" >> "$TEST_LOG"
  local base
  case "$*" in
    *"page=1"*) base=200 ;;
    *"page=2"*) base=100 ;;
    *) return 1 ;;
  esac
  jq -nc --argjson base "$base" '[range(0;100) as $i | ($base - $i) as $n |
    {number: $n, title: "Issue \($n)", body: "Body \($n)",
     state: "closed", labels: [], closed_at: "2026-12-01T00:00:00Z"}
    + (if ($i % 5) >= 3 then {pull_request: {url: "https://example.invalid/pr"}} else {} end)]'
}
source bin/forge/github.sh
forge_issue_list_closed_recent
SCRIPT
  run env TEST_LOG="$LOG" bash "$tmp/run.sh"
  assert_success
  result="$output"
  run jq -r 'length' <<< "$result"
  assert_output "100"
  run jq -r '.[0].iid' <<< "$result"
  assert_output "200"
  run grep -q "page=2" "$LOG"
  assert_success
  run grep -q "page=3" "$LOG"
  assert_failure
  rm -rf "$tmp"
}

@test "github forge_issue_list_closed_recent: reads at most three pages" {
  tmp=$(mktemp -d)
  LOG="$tmp/calls.log"
  cat > "$tmp/run.sh" <<'SCRIPT'
set -euo pipefail
BOUCLE_PROJECT_ID="test/repo"
gh() {
  [ "$1" = "api" ] || return 0
  shift
  printf '%s\n' "$*" >> "$TEST_LOG"
  local base
  case "$*" in
    *"page=1"*) base=300 ;;
    *"page=2"*) base=200 ;;
    *"page=3"*) base=100 ;;
    *) return 1 ;;
  esac
  # 70 pull requests and 30 issues per page: three pages gather only 90
  # issues, so an uncapped loop would ask for a fourth page.
  jq -nc --argjson base "$base" '[range(0;100) as $i | ($base - $i) as $n |
    {number: $n, title: "Issue \($n)", body: "Body \($n)",
     state: "closed", labels: [], closed_at: "2026-12-01T00:00:00Z"}
    + (if ($i % 10) < 7 then {pull_request: {url: "https://example.invalid/pr"}} else {} end)]'
}
source bin/forge/github.sh
forge_issue_list_closed_recent
SCRIPT
  run env TEST_LOG="$LOG" bash "$tmp/run.sh"
  assert_success
  result="$output"
  run jq -r 'length' <<< "$result"
  assert_output "90"
  run grep -c . "$LOG"
  assert_output "3"
  run grep -q "page=4" "$LOG"
  assert_failure
  rm -rf "$tmp"
}
