#!/usr/bin/env bats
# test/related-docs.bats — the triage prompt and the charter docs describe the
# related-issues feature (#385). The prompt is the only place the agent learns
# that the injected block exists, what outranks what, and how to call the tool.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
}

@test "triage prompt: names the injected block, both commands and the citation format" {
  local needle
  for needle in \
    'Related past issues (CI-injected' \
    'bin/related-issues show' \
    'bin/related-issues search' \
    'Prior decisions: #'; do
    run grep -qF "$needle" .jcode/agents/triage.md
    assert_success
  done
}

@test "triage prompt: an unvalidated spec is a lead, never a decision" {
  run grep -qF 'not confirmed as validated' .jcode/agents/triage.md
  assert_success
}

@test "triage prompt: recurring-theme detection no longer asks for a raw forge scan" {
  run grep -qF "Scan the forge's recently" .jcode/agents/triage.md
  assert_failure
}

@test "LOOP.md: documents the section and the three variables" {
  local needle
  for needle in \
    '## Related past issues' \
    '| `BOUCLE_RELATED_ENABLED` |' \
    '| `BOUCLE_RELATED_MAX` |' \
    '| `BOUCLE_RELATED_MIN_SCORE` |'; do
    run grep -qF "$needle" LOOP.md
    assert_success
  done
}

@test "ARCHITECTURE.md and CONTEXT.md mention the script" {
  run grep -qF 'related-issues' ARCHITECTURE.md
  assert_success
  run grep -qF 'bin/related-issues' CONTEXT.md
  assert_success
}

@test "triage prompt: a constraining past decision becomes a criterion, the worker never sees the block" {
  run grep -qF 'The worker sees neither this block nor your citations' .jcode/agents/triage.md
  assert_success
}

@test "triage prompt: says when to read a past issue in full" {
  run grep -qF 'bin/related-issues show <iid> --full' .jcode/agents/triage.md
  assert_success
}
