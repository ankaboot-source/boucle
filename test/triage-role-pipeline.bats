#!/usr/bin/env bats
# test/triage-role-pipeline.bats — #371: on GitLab a webhook-triggered pipeline
# is intake only (dispatch), and triage is its own role pipeline.
#
# A legitimate no-op of the router exits 0 (the pipeline stays green). The
# triage job used to declare a non-optional `needs: [dispatch]` and to be
# included in every webhook pipeline, so it ran after each successful
# dispatch — measured on a consumer: 505 triage jobs, 4 of them doing work.
# On GitHub the workflow gates its triage job on the dispatch output, so the
# handoff stays in-run there.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  export BOUCLE_HOME="$PWD"
  export BOUCLE_FORGE=gitlab
  if ! command -v python3 > /dev/null 2>&1; then skip "python3 not installed"; fi
  python3 -c 'import yaml' 2> /dev/null || skip "PyYAML not installed"
}

# eval_job <job> [VAR=value ...] → "included" | "excluded"
# Simulates GitLab's first-match-wins `rules:` for one job. A variable the
# caller does not pass is unset, which GitLab compares as an empty string.
eval_job() {
  python3 - "$@" <<'PY'
import re
import sys

import yaml

job = sys.argv[1]
variables = dict(kv.split("=", 1) for kv in sys.argv[2:])
rules = yaml.safe_load(open(".gitlab-ci.yml"))[job].get("rules", [])


def literal(token):
    token = token.strip()
    if token[:1] in ('"', "'"):
        return token[1:-1]
    return token


def clause(text):
    text = text.strip()
    if text == "always":
        return True
    match = re.fullmatch(r"\$(\w+)\s*(==|!=|=~)\s*(.+)", text)
    if match:
        left = variables.get(match.group(1), "")
        op, rhs = match.group(2), match.group(3).strip()
        if op == "=~":
            body = rhs[1:rhs.rfind("/")]
            return re.search(body, left) is not None
        right = variables.get(rhs[1:], "") if rhs.startswith("$") else literal(rhs)
        return left == right if op == "==" else left != right
    match = re.fullmatch(r"\$(\w+)", text)
    if match:
        return variables.get(match.group(1), "") != ""
    raise SystemExit("unsupported rule clause: " + text)


for rule in rules:
    if "if" in rule and all(clause(c) for c in rule["if"].split("&&")):
        print("excluded" if rule.get("when", "on_success") == "never" else "included")
        break
else:
    print("excluded")
PY
}

# ── Pipeline shape ────────────────────────────────────────────────────────

@test "webhook pipeline: dispatch is included, triage is not" {
  run eval_job dispatch CI_PIPELINE_SOURCE=trigger BOUCLE_ENABLED=true BOUCLE_ROLE=
  assert_output "included"
  run eval_job triage CI_PIPELINE_SOURCE=trigger BOUCLE_ENABLED=true BOUCLE_ROLE=
  assert_output "excluded"
}

@test "triage role pipeline: triage is included, dispatch is not" {
  run eval_job triage CI_PIPELINE_SOURCE=trigger BOUCLE_ENABLED=true BOUCLE_ROLE=triage
  assert_output "included"
  run eval_job dispatch CI_PIPELINE_SOURCE=trigger BOUCLE_ENABLED=true BOUCLE_ROLE=triage
  assert_output "excluded"
}

@test "BOUCLE_ENABLED=false excludes triage in a role pipeline too" {
  run eval_job triage CI_PIPELINE_SOURCE=trigger BOUCLE_ENABLED=false BOUCLE_ROLE=triage
  assert_output "excluded"
}

@test "triage has no non-optional need on dispatch" {
  run python3 - <<'PY'
import yaml

needs = yaml.safe_load(open(".gitlab-ci.yml"))["triage"].get("needs") or []
hard = [n for n in needs if not (isinstance(n, dict) and n.get("optional") is True)]
print("non-optional needs:", len(hard))
PY
  assert_success
  assert_output "non-optional needs: 0"
}

# ── Handoff from dispatch to triage ───────────────────────────────────────

# Runs boucle_ci_dispatch end to end on the GitLab backend. The forge
# primitives are stubbed; the real forge_triage_handoff runs, and its curl
# call is recorded, so the test asserts the request that reaches the forge.
run_dispatch_gitlab() {
  local json="$1" labels="$2"
  local dir="$BATS_TEST_TMPDIR/triage-handoff"
  mkdir -p "$dir"
  printf '%s' "$json" > "$dir/payload.json"
  rm -f "$dir/.boucle-noop" "$dir/.boucle-issue" "$dir/curl.log"
  (
    cd "$dir" || return 1
    env -i \
      PATH="$PATH" \
      HOME="$dir" \
      BOUCLE_HOME="$BOUCLE_HOME" \
      BOUCLE_FORGE=gitlab \
      BOUCLE_FORGE_HOST=gitlab.example \
      BOUCLE_PROJECT_ID=1 \
      BOUCLE_BOT_USERNAME=up-bot \
      BOUCLE_BOT_ID=42 \
      BOUCLE_TRIGGER_TOKEN=glptt-test \
      BOUCLE_DEFAULT_BRANCH=master \
      TEST_LABELS="$labels" \
      BOUCLE_TRIGGER_PAYLOAD="$dir/payload.json" \
      bash -c '
        set -euo pipefail
        source "$BOUCLE_HOME/bin/forge/common.sh"
        source "$BOUCLE_HOME/bin/forge/gitlab.sh"
        source "$BOUCLE_HOME/lib/boucle.sh"
        source "$BOUCLE_HOME/lib/boucle-ci/command.sh"
        source "$BOUCLE_HOME/lib/boucle-ci/dispatch.sh"
        curl() { printf "%s\n" "$*" >> curl.log; printf "{}\n201\n"; }
        forge_issue_labels_get() { printf "%s\n" "$TEST_LABELS"; }
        forge_issue_get() { printf "{\"state\":\"opened\",\"title\":\"t\",\"description\":\"\"}\n"; }
        forge_issue_notes() { printf "[]\n"; }
        forge_issue_note() { :; }
        forge_issue_assign() { :; }
        forge_issue_labels_set() { :; }
        forge_mr_notes() { printf "[]\n"; }
        boucle_notify() { :; }
        boucle_board_upsert() { :; }
        boucle_ci_dispatch
      '
  )
}

@test "label route: dispatch requests one triage role pipeline and keeps the work marker" {
  local json='{"object_kind":"issue","object_attributes":{"action":"update","iid":432},"user":{"username":"tahrir"}}'
  run run_dispatch_gitlab "$json" "boucle:triage"
  assert_success
  [ -f "$BATS_TEST_TMPDIR/triage-handoff/.boucle-issue" ]
  run grep -c 'trigger/pipeline' "$BATS_TEST_TMPDIR/triage-handoff/curl.log"
  assert_output "1"
  run grep -c 'variables\[BOUCLE_ROLE\]=triage' "$BATS_TEST_TMPDIR/triage-handoff/curl.log"
  assert_output "1"
  run grep -c 'variables\[BOUCLE_ISSUE\]=432' "$BATS_TEST_TMPDIR/triage-handoff/curl.log"
  assert_output "1"
}

@test "bot-assignment route: dispatch requests one triage role pipeline" {
  local json='{"object_kind":"issue","object_attributes":{"action":"update","iid":432},"changes":{"assignees":{"previous":[],"current":[{"id":42,"username":"up-bot"}]}},"user":{"username":"tahrir"}}'
  run run_dispatch_gitlab "$json" ""
  assert_success
  [ -f "$BATS_TEST_TMPDIR/triage-handoff/.boucle-issue" ]
  run grep -c 'variables\[BOUCLE_ROLE\]=triage' "$BATS_TEST_TMPDIR/triage-handoff/curl.log"
  assert_output "1"
}

@test "no-op event: dispatch requests no role pipeline" {
  local json='{"object_kind":"issue","object_attributes":{"action":"update","iid":432},"user":{"username":"tahrir"}}'
  run run_dispatch_gitlab "$json" "content"
  assert_success
  assert_output --partial "No action needed"
  [ ! -f "$BATS_TEST_TMPDIR/triage-handoff/.boucle-issue" ]
  [ ! -f "$BATS_TEST_TMPDIR/triage-handoff/curl.log" ]
}

# ── Forge contract ───────────────────────────────────────────────────────

# The curl call is the request: forge_trigger_role captures curl's stdout
# and discards its stderr, so the stub records its arguments in a file.
curl_log() {
  CURL_LOG="$1" run bash -c "$2"
}

@test "gitlab forge_trigger_role: an empty role launches the triage role" {
  log="$BATS_TEST_TMPDIR/curl-empty-role.log"
  : > "$log"
  curl_log "$log" '
    BOUCLE_PROJECT_ID="1" BOUCLE_FORGE_HOST="gitlab.example" BOUCLE_TRIGGER_TOKEN="glptt-test" BOUCLE_DEFAULT_BRANCH="master"
    source bin/forge/gitlab.sh
    curl() { printf "%s\n" "$*" >> "$CURL_LOG"; printf "{}\n201\n"; }
    forge_trigger_role "432" ""
  '
  assert_success
  run grep -c 'variables\[BOUCLE_ROLE\]=triage' "$log"
  assert_output "1"
  run grep -c 'variables\[BOUCLE_ISSUE\]=432' "$log"
  assert_output "1"
}

@test "gitlab forge_trigger_role: a named role is forwarded unchanged" {
  log="$BATS_TEST_TMPDIR/curl-named-role.log"
  : > "$log"
  curl_log "$log" '
    BOUCLE_PROJECT_ID="1" BOUCLE_FORGE_HOST="gitlab.example" BOUCLE_TRIGGER_TOKEN="glptt-test" BOUCLE_DEFAULT_BRANCH="master"
    source bin/forge/gitlab.sh
    curl() { printf "%s\n" "$*" >> "$CURL_LOG"; printf "{}\n201\n"; }
    forge_trigger_role "432" "worker" "BOUCLE_ITERATION=2"
  '
  assert_success
  run grep -c 'variables\[BOUCLE_ROLE\]=worker' "$log"
  assert_output "1"
  run grep -c 'variables\[BOUCLE_ITERATION\]=2' "$log"
  assert_output "1"
  run grep -q 'variables\[BOUCLE_ROLE\]=triage' "$log"
  assert_failure
}

@test "github forge_triage_handoff: a no-op — the workflow runs triage in the same run" {
  run bash -c '
    source bin/forge/github.sh
    _gh_api_silent() { echo "API MUST NOT BE CALLED"; return 1; }
    forge_triage_handoff "432"
  '
  assert_success
  assert_output ""
}

@test "gitlab forge_triage_handoff: returns 0 and forwards the issue" {
  log="$BATS_TEST_TMPDIR/curl-handoff.log"
  : > "$log"
  curl_log "$log" '
    BOUCLE_PROJECT_ID="1" BOUCLE_FORGE_HOST="gitlab.example" BOUCLE_TRIGGER_TOKEN="glptt-test" BOUCLE_DEFAULT_BRANCH="main"
    source bin/forge/gitlab.sh
    curl() { printf "%s\n" "$*" >> "$CURL_LOG"; printf "{}\n201\n"; }
    forge_triage_handoff "432"
  '
  assert_success
  run grep -c 'variables\[BOUCLE_ISSUE\]=432' "$log"
  assert_output "1"
  run grep -c 'variables\[BOUCLE_ROLE\]=triage' "$log"
  assert_output "1"
}
