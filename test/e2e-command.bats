#!/usr/bin/env bats
# test/e2e-command.bats — command-mode e2e (BOUCLE_E2E_COMMAND).
#
# When BOUCLE_E2E_COMMAND is set, the e2e stage runs the consumer's verify
# command instead of the URL-probing agent. Exit 0=PASS, non-zero=FAIL,
# 124=timeout. This is the analog of autonomous-dev-team's E2E_COMMAND
# contract, for non-static repos (Docker-compose backends, Ansible playbook
# repos, CLI tools) where verification is a build+test command, not a URL probe.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  export BOUCLE_HOME="$PWD"
  export BOUCLE_FORGE=gitlab
  export BOUCLE_FORGE_HOST=gitlab.example.com
  export BOUCLE_PROJECT_ID=1
  # shellcheck disable=SC2154 # BATS_TEST_TMPDIR is provided by bats
  export BOUCLE_WORKSPACE="$BATS_TEST_TMPDIR"
  # shellcheck disable=SC1091
  source bin/forge/common.sh
  # shellcheck disable=SC1091
  source lib/boucle.sh
  # shellcheck disable=SC1091
  source lib/boucle-ci/e2e.sh
}

# ── Syntax ────────────────────────────────────────────────────────────

@test "lib/boucle-ci/e2e.sh parses without syntax error" {
  run bash -n lib/boucle-ci/e2e.sh
  assert_success
}

# ── Command-mode smoke test (no issue context) ────────────────────────
# The deploy-triggered smoke test has no BOUCLE_ISSUE: command-mode exits
# 0 on PASS and 1 on FAIL, mirroring the HTTP smoke test it replaces.

@test "command-mode PASS: BOUCLE_E2E_COMMAND=true exits 0" {
  run bash -c '
    export BOUCLE_HOME="$PWD" BOUCLE_FORGE=gitlab BOUCLE_FORGE_HOST=h BOUCLE_PROJECT_ID=1
    export BOUCLE_WORKSPACE="$BATS_TEST_TMPDIR"
    source bin/forge/common.sh
    source lib/boucle.sh
    source lib/boucle-ci/e2e.sh
    BOUCLE_E2E_COMMAND="true"
    boucle_ci_e2e
  '
  assert_success
  assert_output --partial "Command-mode e2e"
  assert_output --partial "PASS"
}

@test "command-mode FAIL: BOUCLE_E2E_COMMAND='exit 1' exits 1" {
  run bash -c '
    export BOUCLE_HOME="$PWD" BOUCLE_FORGE=gitlab BOUCLE_FORGE_HOST=h BOUCLE_PROJECT_ID=1
    export BOUCLE_WORKSPACE="$BATS_TEST_TMPDIR"
    source bin/forge/common.sh
    source lib/boucle.sh
    source lib/boucle-ci/e2e.sh
    BOUCLE_E2E_COMMAND="exit 1"
    boucle_ci_e2e
  '
  assert_failure
  assert_output --partial "FAIL"
}

@test "command-mode timeout: BOUCLE_E2E_COMMAND='sleep 10' with timeout 1 exits 1" {
  run bash -c '
    export BOUCLE_HOME="$PWD" BOUCLE_FORGE=gitlab BOUCLE_FORGE_HOST=h BOUCLE_PROJECT_ID=1
    export BOUCLE_WORKSPACE="$BATS_TEST_TMPDIR"
    source bin/forge/common.sh
    source lib/boucle.sh
    source lib/boucle-ci/e2e.sh
    BOUCLE_E2E_COMMAND="sleep 10"
    BOUCLE_E2E_COMMAND_TIMEOUT=1
    boucle_ci_e2e
  '
  assert_failure
  assert_output --partial "FAIL"
}

@test "command-mode with real command: echo + test exits 0" {
  run bash -c '
    export BOUCLE_HOME="$PWD" BOUCLE_FORGE=gitlab BOUCLE_FORGE_HOST=h BOUCLE_PROJECT_ID=1
    export BOUCLE_WORKSPACE="$BATS_TEST_TMPDIR"
    source bin/forge/common.sh
    source lib/boucle.sh
    source lib/boucle-ci/e2e.sh
    BOUCLE_E2E_COMMAND="echo hello && test -f /etc/hostname"
    boucle_ci_e2e
  '
  assert_success
  assert_output --partial "PASS"
}

# ── Evidence parser (issue-triggered path) ────────────────────────────
# The evidence block is only surfaced in the issue-triggered path (posted in
# the verdict comment). Mock forge_issue_note to capture the comment and
# assert the custom evidence parser output is present.

@test "evidence parser is invoked and its output lands in the verdict comment" {
  run bash -c '
    export BOUCLE_HOME="$PWD" BOUCLE_FORGE=gitlab BOUCLE_FORGE_HOST=h BOUCLE_PROJECT_ID=1
    export BOUCLE_WORKSPACE="$BATS_TEST_TMPDIR"
    export BOUCLE_ISSUE=42
    export MR_HEAD=abcdef123456
    source bin/forge/common.sh
    source lib/boucle.sh
    source lib/boucle-ci/e2e.sh
    # Mock the forge layer used by the shared verdict routing.
    forge_issue_note() { echo "NOTE:$1|$2"; }
    forge_issue_get() { echo "{\"title\":\"t\",\"description\":\"\"}"; }
    forge_issue_create() { echo "99"; }
    forge_issue_assign() { :; }
    set_boucle_label() { :; }
    close_issue() { :; }
    maybe_close_parent() { :; }
    maybe_unblock_dependents() { :; }
    forge_pipeline_list_active() { echo "[]"; }
    # A custom evidence parser: reads the log as $1, emits custom markdown.
    BOUCLE_E2E_COMMAND="echo verify-output"
    BOUCLE_E2E_COMMAND_EVIDENCE_PARSER="cat \$1 | sed \"s/verify-output/CUSTOM-EVIDENCE/\""
    boucle_ci_e2e
  '
  assert_success
  assert_output --partial "CUSTOM-EVIDENCE"
  assert_output --partial "VERDICT: PASS"
}

# ── boucle_is_command_e2e helper ─────────────────────────────────────

@test "boucle_is_command_e2e returns true when BOUCLE_E2E_COMMAND is set" {
  run bash -c '
    export BOUCLE_HOME="$PWD" BOUCLE_FORGE=gitlab BOUCLE_FORGE_HOST=h BOUCLE_PROJECT_ID=1
    source bin/forge/common.sh
    source lib/boucle.sh
    BOUCLE_E2E_COMMAND="true"
    boucle_is_command_e2e && echo "TRUE" || echo "FALSE"
  '
  assert_success
  assert_output "TRUE"
}

@test "boucle_is_command_e2e returns false when BOUCLE_E2E_COMMAND is unset" {
  run bash -c '
    export BOUCLE_HOME="$PWD" BOUCLE_FORGE=gitlab BOUCLE_FORGE_HOST=h BOUCLE_PROJECT_ID=1
    source bin/forge/common.sh
    source lib/boucle.sh
    unset BOUCLE_E2E_COMMAND
    boucle_is_command_e2e && echo "TRUE" || echo "FALSE"
  '
  assert_success
  assert_output "FALSE"
}

@test "boucle_is_command_e2e returns false when BOUCLE_E2E_COMMAND is empty" {
  run bash -c '
    export BOUCLE_HOME="$PWD" BOUCLE_FORGE=gitlab BOUCLE_FORGE_HOST=h BOUCLE_PROJECT_ID=1
    source bin/forge/common.sh
    source lib/boucle.sh
    BOUCLE_E2E_COMMAND=""
    boucle_is_command_e2e && echo "TRUE" || echo "FALSE"
  '
  assert_success
  assert_output "FALSE"
}

# ── boucle_resolve_live_url: no pages.dev fallback in command-mode ────

@test "boucle_resolve_live_url returns empty (no pages.dev fallback) when command-mode active" {
  run bash -c '
    export BOUCLE_HOME="$PWD" BOUCLE_FORGE=gitlab BOUCLE_FORGE_HOST=h BOUCLE_PROJECT_ID=1
    source bin/forge/common.sh
    source lib/boucle.sh
    BOUCLE_E2E_COMMAND="true"
    BOUCLE_DEPLOY_MODE=self
    BOUCLE_LIVE_URL=""
    BOUCLE_PRODUCTION_URL=""
    BOUCLE_DEPLOY_PROJECT="my-site"
    boucle_resolve_live_url ""
  '
  assert_success
  assert_output ""
}

@test "boucle_resolve_live_url still returns an explicit BOUCLE_LIVE_URL in command-mode" {
  run bash -c '
    export BOUCLE_HOME="$PWD" BOUCLE_FORGE=gitlab BOUCLE_FORGE_HOST=h BOUCLE_PROJECT_ID=1
    source bin/forge/common.sh
    source lib/boucle.sh
    BOUCLE_E2E_COMMAND="true"
    BOUCLE_LIVE_URL="https://example.com"
    boucle_resolve_live_url ""
  '
  assert_success
  assert_output "https://example.com"
}

# ── post-merge external mode guard ───────────────────────────────────
# In external deploy mode, BOUCLE_LIVE_URL is only required when command-mode
# e2e is NOT active. When BOUCLE_E2E_COMMAND is set, the guard must not fail.

@test "post-merge external mode does not require BOUCLE_LIVE_URL when command-mode active" {
  run bash -c '
    export BOUCLE_HOME="$PWD" BOUCLE_FORGE=gitlab BOUCLE_FORGE_HOST=h BOUCLE_PROJECT_ID=1
    source bin/forge/common.sh
    source lib/boucle.sh
    BOUCLE_E2E_COMMAND="true"
    BOUCLE_LIVE_URL=""
    # The external-mode guard condition from post-merge.sh:
    if [ -z "${BOUCLE_LIVE_URL:-}" ] && [ -z "${BOUCLE_E2E_COMMAND:-}" ]; then
      echo "GUARD_FAIL"
      exit 1
    fi
    echo "GUARD_OK"
  '
  assert_success
  assert_output "GUARD_OK"
}

@test "post-merge external mode still requires BOUCLE_LIVE_URL when command-mode inactive" {
  run bash -c '
    export BOUCLE_HOME="$PWD" BOUCLE_FORGE=gitlab BOUCLE_FORGE_HOST=h BOUCLE_PROJECT_ID=1
    source bin/forge/common.sh
    source lib/boucle.sh
    unset BOUCLE_E2E_COMMAND
    BOUCLE_LIVE_URL=""
    if [ -z "${BOUCLE_LIVE_URL:-}" ] && [ -z "${BOUCLE_E2E_COMMAND:-}" ]; then
      echo "GUARD_FAIL"
      exit 1
    fi
    echo "GUARD_OK"
  '
  assert_failure
  assert_output "GUARD_FAIL"
}

# ── FAIL arm: the follow-up issue (#454) ─────────────────────────────
# A FAIL verdict closes the original issue and opens a follow-up in triage.
# Until #454 nothing exercised that arm: it is the loop's closure path, so it
# gets behavioural coverage here — the follow-up is created unconditionally,
# and it carries the validated spec's criteria (or says why it cannot).
#
# The forge layer is mocked end to end (no network): the follow-up body, the
# notes and labels the arm posts, and the issues it closes all land in files
# under $CAPTURE.* so a test can assert them.

# write_fail_arm_script <path> — emit the fail-arm rig.
#   BOUCLE_ISSUE=42, command-mode FAIL (`BOUCLE_E2E_COMMAND="exit 1"`), run
#   under production's `set -euo pipefail`.
#   NOTES_MODE selects the notes mock: `broken` (non-JSON, a throttled forge),
#   `no-triage` (a human note only) or unset (NOTES_BODY, wrapped as JSON).
write_fail_arm_script() {
  cat > "$1" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail
export BOUCLE_HOME="$PWD" BOUCLE_FORGE=gitlab BOUCLE_FORGE_HOST=h BOUCLE_PROJECT_ID=1
export BOUCLE_WORKSPACE="$CAPTURE.workspace"
export BOUCLE_ISSUE=42
mkdir -p "$BOUCLE_WORKSPACE"
source bin/forge/common.sh
source lib/boucle.sh
source lib/boucle-ci/e2e.sh

forge_issue_get() {
  printf '%s\n' '{"title":"Widget","description":"","web_url":"https://forge.example/g/p/-/issues/42"}'
}
forge_issue_note() { printf '\n=== note on #%s ===\n%s\n' "$1" "$2" >> "$CAPTURE.notes"; }
forge_issue_create() {
  printf '%s\n' "$2" > "$CAPTURE"
  printf '%s | %s\n' "$1" "$3" >> "$CAPTURE.create"
  printf '99\n'
}
forge_issue_assign() { :; }
forge_issue_notes() {
  case "${NOTES_MODE:-}" in
    broken) printf 'GitLab is throttling you\n' ;;
    no-triage) printf '%s\n' '[{"id": 1, "body": "just a human note"}]' ;;
    *) jq -Rs '[{id: 1, body: .}]' < "$NOTES_BODY" ;;
  esac
}
forge_pipeline_list_active() { echo "[]"; }
set_boucle_label() { printf '%s\n' "$1 $2" >> "$CAPTURE.labels"; }
close_issue() { printf '%s\n' "$1" >> "$CAPTURE.closed"; }
maybe_close_parent() { :; }
maybe_unblock_dependents() { :; }
boucle_board_upsert() { :; }

BOUCLE_E2E_COMMAND="exit 1"
boucle_ci_e2e
EOS
  chmod +x "$1"
}

@test "FAIL arm: the follow-up carries the validated criteria (#454)" {
  export CAPTURE="$BATS_TEST_TMPDIR/followup.md"
  export NOTES_BODY="$BATS_TEST_TMPDIR/triage.md"
  # shellcheck disable=SC2154 # BATS_TEST_TMPDIR is provided by bats
  cat > "$NOTES_BODY" <<'EOS'
<!-- boucle:triage v=1 -->
## TL;DR
The widget page drops the saved state.

<details><summary>Detailed spec</summary>

## Criteria

### Acceptance
- **Given** a saved widget, **when** the page loads, **then** the state is restored.
- **Given** an unsaved widget, **when** the page loads, **then** the defaults show.

### Must-haves
- Keep the API on port 8080.

### Non-goals
- Do not touch the auth flow.

</details>
EOS
  write_fail_arm_script "$BATS_TEST_TMPDIR/fail-arm.sh"
  # shellcheck disable=SC2154 # BATS_TEST_TMPDIR is provided by bats
  bash "$BATS_TEST_TMPDIR/fail-arm.sh" > "$BATS_TEST_TMPDIR/stdout.log" 2> "$BATS_TEST_TMPDIR/stderr.log"

  run cat "$CAPTURE"
  assert_success
  # The section names the origin issue and the three inherited blocks.
  assert_output --partial "## Criteria carried from [#42](https://forge.example/g/p/-/issues/42)"
  assert_output --partial "**Given** a saved widget, **when** the page loads, **then** the state is restored."
  assert_output --partial "Keep the API on port 8080."
  assert_output --partial "Do not touch the auth flow."
  # It is marked as inherited, and the regression trace is still there.
  assert_output --partial "MUST still honour"
  assert_output --partial "<!-- boucle:e2e-origin v=1 iid=42 -->"
  assert_output --partial "VERDICT: FAIL"
  assert_output --partial "## Trace"

  # The follow-up still routes into triage, and the original is still closed.
  run cat "$CAPTURE.create"
  assert_output --partial "boucle:triage"

  run cat "$CAPTURE.closed"
  assert_output --partial "42"
}

@test "FAIL arm: no triage comment — the follow-up is created and says why (#454)" {
  export CAPTURE="$BATS_TEST_TMPDIR/followup.md"
  export NOTES_MODE="no-triage"
  write_fail_arm_script "$BATS_TEST_TMPDIR/fail-arm.sh"
  # shellcheck disable=SC2154 # BATS_TEST_TMPDIR is provided by bats
  bash "$BATS_TEST_TMPDIR/fail-arm.sh" > "$BATS_TEST_TMPDIR/stdout.log" 2> "$BATS_TEST_TMPDIR/stderr.log"

  run cat "$CAPTURE"
  assert_success
  # No section: an empty `## Criteria carried from #N` would read as "carried,
  # and empty". The body states that nothing was found, and why.
  refute_output --partial "## Criteria carried from"
  assert_output --partial "No validated criteria were carried from"
  assert_output --partial "no triage comment was found on"

  run cat "$BATS_TEST_TMPDIR/stderr.log"
  assert_output --partial "[boucle] skip: e2e follow-up carries no validated criteria (no-triage-comment)"

  # The regression loop is never blocked by the missing contract.
  run cat "$CAPTURE.create"
  assert_output --partial "boucle:triage"

  run cat "$CAPTURE.closed"
  assert_output --partial "42"
}

@test "FAIL arm: unreadable notes — follow-up created, original closed, skip on stderr (#454)" {
  export CAPTURE="$BATS_TEST_TMPDIR/followup.md"
  export NOTES_MODE="broken"
  write_fail_arm_script "$BATS_TEST_TMPDIR/fail-arm.sh"
  # shellcheck disable=SC2154 # BATS_TEST_TMPDIR is provided by bats
  bash "$BATS_TEST_TMPDIR/fail-arm.sh" > "$BATS_TEST_TMPDIR/stdout.log" 2> "$BATS_TEST_TMPDIR/stderr.log"

  run cat "$CAPTURE"
  assert_success
  refute_output --partial "## Criteria carried from"
  assert_output --partial "No validated criteria were carried from"

  run cat "$BATS_TEST_TMPDIR/stderr.log"
  assert_output --partial "[boucle] skip: e2e follow-up carries no validated criteria (notes-unreadable)"

  run cat "$CAPTURE.closed"
  assert_output --partial "42"
}

@test "FAIL arm: an over-long criteria block is truncated with a marker and a link (#454)" {
  export CAPTURE="$BATS_TEST_TMPDIR/followup.md"
  export NOTES_BODY="$BATS_TEST_TMPDIR/triage.md"
  export BOUCLE_E2E_CRITERIA_MAX_CHARS=400
  # shellcheck disable=SC2154 # BATS_TEST_TMPDIR is provided by bats
  {
    printf '%s\n' '<!-- boucle:triage v=1 -->' '## Criteria' '' '### Acceptance'
    for i in $(seq 1 40); do
      printf -- '- **Given** item %s, **when** the page loads, **then** it renders correctly.\n' "$i"
    done
    printf '%s\n' '' '### Non-goals' '- LAST-CRITERION-MARKER'
  } > "$NOTES_BODY"
  write_fail_arm_script "$BATS_TEST_TMPDIR/fail-arm.sh"
  bash "$BATS_TEST_TMPDIR/fail-arm.sh" > "$BATS_TEST_TMPDIR/stdout.log" 2> "$BATS_TEST_TMPDIR/stderr.log"

  run cat "$CAPTURE"
  assert_success
  assert_output --partial "## Criteria carried from [#42](https://forge.example/g/p/-/issues/42)"
  # Explicit marker, the bound, and the link back to the full contract.
  assert_output --partial "> **Truncated.**"
  assert_output --partial "characters of the criteria were omitted"
  assert_output --partial "BOUCLE_E2E_CRITERIA_MAX_CHARS=400"
  assert_output --partial "The full contract is in [#42](https://forge.example/g/p/-/issues/42)."
  # The tail is reported as omitted, never silently dropped as if it were absent.
  refute_output --partial "LAST-CRITERION-MARKER"
}

@test "spec_criteria_block has one definition site, sourced by both stages (#454)" {
  # The FAIL arm reads the same parser the worker seeds state.md with. A copy
  # in either stage file is the regression the move exists to prevent.
  run grep -c '^spec_criteria_block() {' lib/boucle-ci/spec.sh
  assert_output "1"
  run grep -c '^spec_criteria_block() {' lib/boucle-ci/worker.sh
  assert_output "0"
  run grep -c '^spec_criteria_block() {' lib/boucle-ci/e2e.sh
  assert_output "0"
  # Each stage sources it explicitly, so a stage sourced on its own resolves it.
  run grep -c 'source "$BOUCLE_HOME/lib/boucle-ci/spec.sh"' lib/boucle-ci/worker.sh
  assert_output "1"
  run grep -c 'source "$BOUCLE_HOME/lib/boucle-ci/spec.sh"' lib/boucle-ci/e2e.sh
  assert_output "1"
}
