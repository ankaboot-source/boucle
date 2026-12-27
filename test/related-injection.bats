#!/usr/bin/env bats
# test/related-injection.bats — the triage job's related-issues call site.
#
# bin/related-issues selects the past issues the triage spec should know
# about; the triage job runs it BEFORE the agent and exports its standard
# output as BOUCLE_RELATED_ISSUES. Three properties are load-bearing:
#
#   1. The call sits in the triage job, ahead of the agent run, and writes
#      the measurement state file.
#   2. A script failure never stops the job (the block is an aid, not a
#      gate), and the script's stderr is NOT discarded — its warnings are
#      the only signal that the forge scan failed.
#   3. A repository variable that is not mapped in the workflow env block
#      never reaches a GitHub job: the three knobs must be mapped there.
#      On GitLab, project variables reach every job, so .gitlab-ci.yml
#      stays unchanged.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
}

@test "triage job: runs bin/related-issues before the agent and exports its output" {
  run grep -q 'BOUCLE_RELATED_ISSUES=\$("$BOUCLE_HOME/bin/related-issues" "$IID" --state' lib/boucle-ci/triage.sh
  assert_success
  # The export precedes the assignment: bin/jc runs as its own process and
  # reads the block from its environment.
  local assign_line export_line agent_line
  assign_line=$(grep -n 'BOUCLE_RELATED_ISSUES=\$("$BOUCLE_HOME/bin/related-issues"' lib/boucle-ci/triage.sh | head -1 | cut -d: -f1)
  [ -n "$assign_line" ]
  export_line=$((assign_line - 1))
  sed -n "${export_line}p" lib/boucle-ci/triage.sh | grep -qx '[[:space:]]*export BOUCLE_RELATED_ISSUES'
  # The selection happens before the agent runs, so the prompt carries it.
  agent_line=$(grep -n '"\$BOUCLE_HOME/bin/jc" triage' lib/boucle-ci/triage.sh | head -1 | cut -d: -f1)
  [ -n "$agent_line" ]
  [ "$assign_line" -lt "$agent_line" ]
}

@test "triage job: a script failure never stops the job" {
  run grep -q 'related-injected" || true)' lib/boucle-ci/triage.sh
  assert_success
  # stderr is NOT discarded: related-issues warns there when the forge scan
  # fails, and that warning belongs in the job log.
  run grep -q 'related-issues" "\$IID" --state.*2> /dev/null' lib/boucle-ci/triage.sh
  assert_failure
}

@test "workflow: the three related-issues variables are mapped for GitHub" {
  run grep -q "BOUCLE_RELATED_ENABLED: \${{ vars.BOUCLE_RELATED_ENABLED || 'true' }}" .github/workflows/boucle.yml
  assert_success
  run grep -q "BOUCLE_RELATED_MAX: \${{ vars.BOUCLE_RELATED_MAX || '3' }}" .github/workflows/boucle.yml
  assert_success
  run grep -q "BOUCLE_RELATED_MIN_SCORE: \${{ vars.BOUCLE_RELATED_MIN_SCORE || '0.25' }}" .github/workflows/boucle.yml
  assert_success
}
