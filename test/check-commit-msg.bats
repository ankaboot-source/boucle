#!/usr/bin/env bats

# test/check-commit-msg.bats — tests for bin/check-commit-msg (lesson #130)
#
# The check rejects a CI-skip marker in a commit message: a marked commit
# disables the check job that would grade it, on both forges. The bad instances
# below are the ones that actually happened — a marker written by convention in
# every worker commit, and a marker written by inadvertence in a subject that
# NAMED it because the change was about dropping it.
#
# Two modes are covered: --message FILE (the commit-msg hook) and range mode
# (the CI backstop). Each test builds a throwaway git repo.

# shellcheck disable=SC2154 # BATS_TEST_FILENAME is set by bats at runtime
REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
CHECK="$REPO_ROOT/bin/check-commit-msg"

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  TMP_REPO="$(mktemp -d)"
  git -C "$TMP_REPO" init -q -b main
  git -C "$TMP_REPO" config user.email "test@example.com"
  git -C "$TMP_REPO" config user.name "Test"
  echo "base" > "$TMP_REPO/base.txt"
  git -C "$TMP_REPO" add base.txt
  git -C "$TMP_REPO" commit -q -m "chore: base commit"
  BASE_SHA="$(git -C "$TMP_REPO" rev-parse HEAD)"
  MSG="$TMP_REPO/COMMIT_EDITMSG"
}

teardown() {
  rm -rf "$TMP_REPO"
}

# write_msg <text>: stage a commit-message file for --message mode.
write_msg() {
  printf '%s\n' "$1" > "$MSG"
}

# run_message: grade the staged message file (commit-msg hook mode).
run_message() {
  run bash -c "cd '$TMP_REPO' && LC_ALL=C '$CHECK' --message '$MSG'"
}

# make_commit <subject> [body]: a commit in the temp repo. --no-verify is
# irrelevant here (the throwaway repo has no hooks); the message is written
# with -m so the marker lands verbatim.
make_commit() {
  local subject="$1" body="${2:-}"
  echo "change" >> "$TMP_REPO/file.txt"
  git -C "$TMP_REPO" add file.txt
  if [ -n "$body" ]; then
    git -C "$TMP_REPO" commit -q -m "$subject" -m "$body"
  else
    git -C "$TMP_REPO" commit -q -m "$subject"
  fi
}

# run_range <spec>: explicit range mode.
run_range() {
  run bash -c "cd '$TMP_REPO' && LC_ALL=C '$CHECK' --range '$1'"
}

# run_default: range mode with no argument and no CI context (the variables are
# emptied, not inherited: an ambient CI_COMMIT_BEFORE_SHA from a real pipeline
# would otherwise pick the range).
run_default() {
  run bash -c "cd '$TMP_REPO' && LC_ALL=C CI_MERGE_REQUEST_TARGET_BRANCH_NAME= CI_COMMIT_BEFORE_SHA= CI_COMMIT_SHA= GITHUB_BASE_REF= '$CHECK'"
}

# ── Message mode: the commit-msg hook ──────────────────────────────────

@test "message mode: a clean message passes" {
  write_msg "feat: expose the cost telemetry (#1)

Body with no marker at all."
  run_message
  assert_success
  assert_output --partial "no CI-skip marker"
}

@test "message mode: the bad instance — a marker in the subject is rejected" {
  # The inadvertent case: the subject names the marker because the change is
  # about dropping it, and the commit thereby suppresses its own check run.
  write_msg "chore: drop the stale [skip ci] convention (#1)"
  run_message
  assert_failure 1
  assert_output --partial "carries a CI-skip marker"
  assert_output --partial "1:chore: drop the stale [skip ci] convention (#1)"
  # The remediation must say what to write instead, not just that it is wrong.
  assert_output --partial "Write the marker's NAME, never the literal"
}

@test "message mode: a marker in the body is rejected too" {
  # The forges match the marker anywhere in the message, not only the subject.
  write_msg "fix: a clean subject

The deploy commit carries [ci skip] so the push pipeline never fires."
  run_message
  assert_failure 1
  assert_output --partial "carries a CI-skip marker"
}

@test "message mode: every documented marker spelling is rejected" {
  local variant
  for variant in \
    "[skip ci]" "[ci skip]" "[no ci]" "[skip actions]" "[actions skip]" \
    "[SKIP CI]" "[Ci Skip]" "[ci-skip]" "[skip_ci]" "[ skip ci ]"; do
    write_msg "chore: a subject with ${variant} in it"
    run_message
    assert_failure 1
    assert_output --partial "carries a CI-skip marker"
  done
}

@test "message mode: the skip-checks trailer is rejected" {
  write_msg "chore: a clean subject

Body text.

skip-checks: true"
  run_message
  assert_failure 1
  assert_output --partial "carries a CI-skip marker"
}

@test "message mode: git's comment lines are stripped before grading" {
  # `git commit --verbose` appends the diff as comment lines. Git removes them
  # before storing the message, so a diff that quotes the marker — exactly what
  # a commit touching this check looks like — is not a violation.
  write_msg "feat: add the commit-message check (#1)

# Please enter the commit message for your changes.
# Changes to be committed:
#	new file:   bin/check-commit-msg
# +  MARKER_RE='[skip ci]'"
  run_message
  assert_success
  assert_output --partial "no CI-skip marker"
}

@test "message mode: prose about the marker passes" {
  # The rule is the literal bracketed marker, not the topic. A message that
  # discusses the class must be writable, or the check blocks its own commits.
  write_msg "docs: state that a CI-skip marker disables the check job

Mentions skip ci, ci skip and skipping CI in prose, with no brackets."
  run_message
  assert_success
}

@test "message mode: an unreadable message file is a usage error" {
  run bash -c "cd '$TMP_REPO' && LC_ALL=C '$CHECK' --message '$TMP_REPO/absent'"
  assert_failure 2
  assert_output --partial "cannot read commit-message file"
}

@test "message mode: no file argument is a usage error" {
  run bash -c "cd '$TMP_REPO' && LC_ALL=C '$CHECK' --message"
  assert_failure 2
  assert_output --partial "Usage:"
}

@test "an unknown argument is a usage error" {
  run bash -c "cd '$TMP_REPO' && LC_ALL=C '$CHECK' --wat"
  assert_failure 2
  assert_output --partial "unknown argument"
}

# ── Range mode: the CI backstop ────────────────────────────────────────

@test "range mode: a clean range passes" {
  make_commit "feat: first clean commit (#1)"
  make_commit "feat: second clean commit (#1)"
  run_range "${BASE_SHA}..HEAD"
  assert_success
  assert_output --partial "no CI-skip marker"
}

@test "range mode: a marked commit that is not the head is named" {
  # This is the only case CI can still catch: GitHub consults just the head
  # commit of a pull request, so a marked commit underneath it still runs the
  # workflow — and must still fail.
  make_commit "chore: a marked middle commit [skip ci]"
  local marked
  marked="$(git -C "$TMP_REPO" rev-parse HEAD)"
  make_commit "feat: a clean head commit (#1)"
  run_range "${BASE_SHA}..HEAD"
  assert_failure 1
  assert_output --partial "commit ${marked:0:12}"
  assert_output --partial "carries a CI-skip marker"
}

@test "range mode: an unresolvable explicit range fails closed" {
  make_commit "feat: a clean commit (#1)"
  run_range "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef..HEAD"
  assert_failure 2
  assert_output --partial "FAILING CLOSED"
}

@test "range mode: a symmetric difference is refused" {
  make_commit "feat: a clean commit (#1)"
  run_range "${BASE_SHA}...HEAD"
  assert_failure 2
  assert_output --partial "two dots"
}

@test "default range: a resolvable range is checked" {
  make_commit "chore: a marked commit [ci skip]"
  run_default
  assert_failure 1
  assert_output --partial "range"
  assert_output --partial "carries a CI-skip marker"
}

@test "default range: no range to check passes with a stated reason" {
  # A single-commit repo: HEAD~1 does not resolve and the trunk ref already IS
  # the head, so there is no range. Saying so is the answer — the hook is the
  # gate, and a silent pass would read like a clean verdict.
  run_default
  assert_success
  assert_output --partial "no commit range to check"
  assert_output --partial "make install-hooks"
}
