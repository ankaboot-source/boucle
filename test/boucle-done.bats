#!/usr/bin/env bats
# bin/boucle done <iid> — interactive-mode housekeeping (#274).
#
# The harness owns an unlabelled issue end-to-end; `done` is the primitive
# that closes it once the work has landed. The forge boundary is faked: the
# test builds a throwaway BOUCLE_HOME whose lib/boucle.sh and
# bin/forge/common.sh record calls into files under $FAKE.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  # shellcheck disable=SC2154 # BATS_TEST_DIRNAME is set by bats at runtime
  REAL_HOME="${BATS_TEST_DIRNAME}/.."
  FAKE=$(mktemp -d)
  export FAKE
  mkdir -p "${FAKE}/home/lib" "${FAKE}/home/bin/forge" "${FAKE}/work"
  cat > "${FAKE}/home/bin/forge/common.sh" << 'STUB'
forge_init() { :; }
forge_issue_get() { cat "$FAKE/state"; }
forge_issue_labels_get() { echo "${FAKE_LABELS:-}"; }
forge_issue_note() { printf '%s\n' "$2" >> "$FAKE/notes"; }
forge_issue_notes() { printf '%s\n' "${FAKE_NOTES_JSON:-[]}"; }
forge_branch_list() { printf '%s\n' "${FAKE_BRANCHES:-}" | grep "^$1"; }
forge_branch_delete() {
  echo "$1" >> "$FAKE/delete_calls"
  [ "${FAKE_DELETE_FAILS:-0}" != "$1" ]
}
forge_mr_lookup_by_branch() { cat "$FAKE/merged_mr_iid" 2> /dev/null || true; }
forge_mr_get() { cat "$FAKE/mr"; }
forge_mr_ref() { echo "!$1"; }
forge_mr_term() { echo "merge request"; }
stamp_agent_marker() { printf '<!-- boucle:agent -->\n%s\n' "$1"; }
STUB
  # Use the REAL lib/boucle.sh (so boucle_interactive_done and the ownership
  # predicate under test are the production ones), then override the few
  # helpers that must record side effects.
  cp "${REAL_HOME}/lib/boucle.sh" "${FAKE}/home/lib/boucle.sh"
  cat >> "${FAKE}/home/lib/boucle.sh" << 'STUB'
close_issue() {
  echo "$1" >> "$FAKE/close_calls"
  [ "${FAKE_CLOSE_LANDS:-1}" = 1 ] && echo '{"state":"closed"}' > "$FAKE/state"
  return 0
}
maybe_close_parent() { echo "parent:$1" >> "$FAKE/cascades"; }
maybe_unblock_dependents() { echo "unblock:$1" >> "$FAKE/cascades"; }
STUB
  echo '{"state":"opened"}' > "${FAKE}/state"
}

teardown() {
  rm -rf "${FAKE}"
}

# bin/boucle runs from the work dir (git evidence is read from the local repo).
run_done() {
  # shellcheck disable=SC2154 # BATS_TEST_DIRNAME is set by bats at runtime
  BOUCLE_BIN="${REAL_HOME}/bin/boucle"
  run env -i PATH="${PATH}" HOME="${HOME}" FAKE="${FAKE}" FAKE_LABELS="${FAKE_LABELS:-}" \
    FAKE_BRANCHES="${FAKE_BRANCHES:-}" FAKE_DELETE_FAILS="${FAKE_DELETE_FAILS:-}" \
    FAKE_CLOSE_LANDS="${FAKE_CLOSE_LANDS:-}" FAKE_NOTES_JSON="${FAKE_NOTES_JSON:-}" \
    BOUCLE_BOT_USERNAME="${BOUCLE_BOT_USERNAME:-}" BOUCLE_BOT_ID="${BOUCLE_BOT_ID:-}" \
    BOUCLE_HOME="${FAKE}/home" BOUCLE_FORGE=gitlab BOUCLE_PROJECT_ID=1 \
    BOUCLE_PROJECT_PATH=o/r BOUCLE_FORGE_HOST=example.test \
    bash -c "cd '${FAKE}/work' && '${BOUCLE_BIN}' done \"\$@\"" bash "$@"
}

# A landed-MR fixture: merged MR !12 on the worker branch.
merged_mr() {
  echo "12" > "${FAKE}/merged_mr_iid"
  echo '{"iid":12,"state":"merged","source_branch":"boucle/7-fix","merge_commit_sha":"deadbeef"}' > "${FAKE}/mr"
}

@test "done: closes an unlabelled issue whose worker-branch MR is merged" {
  merged_mr
  FAKE_BRANCHES="boucle/7-fix
master"
  run_done 7
  assert_success
  assert_output --partial "Issue #7 closed"
  [ "$(wc -l < "${FAKE}/close_calls")" -eq 1 ]
  [ "$(grep -c '^parent:7$' "${FAKE}/cascades")" -eq 1 ]
  [ "$(grep -c '^unblock:7$' "${FAKE}/cascades")" -eq 1 ]
  [ "$(grep -c '^boucle/7-fix$' "${FAKE}/delete_calls")" -eq 1 ]
  # Exactly one stamped evidence note naming the MR and its merge commit.
  [ "$(grep -c 'boucle:interactive v=1' "${FAKE}/notes")" -eq 1 ]
  grep -q 'boucle:agent' "${FAKE}/notes"
  grep -q '!12' "${FAKE}/notes"
  grep -q 'deadbeef' "${FAKE}/notes"
  grep -q 'boucle:interactive v=1' "${FAKE}/notes"
}

@test "done: the merged MR is enough evidence without a local git remote" {
  merged_mr
  run_done 7
  assert_success
  assert_output --partial "Issue #7 closed"
}

@test "done: a commit on the default branch referencing the issue is enough evidence" {
  : > "${FAKE}/merged_mr_iid"
  git -C "${FAKE}/work" init -q
  git -C "${FAKE}/work" -c user.name=t -c user.email=t@t commit --allow-empty -qm "unrelated"
  git -C "${FAKE}/work" -c user.name=t -c user.email=t@t commit --allow-empty -qm "feat: landing (#7)"
  git -C "${FAKE}/work" update-ref refs/remotes/origin/main HEAD
  run_done 7
  assert_success
  assert_output --partial "Issue #7 closed"
  # The note cites the commit SHA that is on the default branch.
  sha=$(git -C "${FAKE}/work" rev-parse HEAD)
  grep -q "$sha" "${FAKE}/notes"
}

@test "done: refuses to close when no landed work can be shown" {
  : > "${FAKE}/merged_mr_iid"
  run_done 7
  assert_failure
  assert_output --partial "no landed work"
  [ ! -e "${FAKE}/close_calls" ]
  [ ! -e "${FAKE}/notes" ]
}

@test "done: refuses an issue the loop owns" {
  merged_mr
  FAKE_LABELS="boucle::status::bot,boucle:working"
  run_done 7
  assert_failure
  assert_output --partial "boucle:working"
  [ ! -e "${FAKE}/close_calls" ]
  [ ! -e "${FAKE}/notes" ]
}

@test "done: refuses an unlabelled issue assigned to the bot (loop-owned)" {
  merged_mr
  echo '{"state":"opened","assignees":[{"username":"up-bot","id":999}]}' > "${FAKE}/state"
  BOUCLE_BOT_USERNAME=up-bot BOUCLE_BOT_ID=999 run_done 7
  assert_failure
  assert_output --partial "assigned to the bot"
  [ ! -e "${FAKE}/close_calls" ]
  [ ! -e "${FAKE}/notes" ]
}

@test "done: deletes only this issue's branches, not a longer-numbered issue's" {
  merged_mr
  FAKE_BRANCHES="boucle/7-fix
boucle/70-other
master"
  run_done 7
  assert_success
  grep -q '^boucle/7-fix$' "${FAKE}/delete_calls"
  ! grep -q '^boucle/70-other$' "${FAKE}/delete_calls"
}

@test "done: an existing evidence note is reused, not duplicated on retry" {
  merged_mr
  FAKE_NOTES_JSON='[{"body":"<!-- boucle:interactive v=1 -->"}]'
  run_done 7
  assert_success
  assert_output --partial "Issue #7 closed"
  [ ! -e "${FAKE}/notes" ]
  [ "$(wc -l < "${FAKE}/close_calls")" -eq 1 ]
}

@test "done: fails loudly when the close request did not land" {
  merged_mr
  FAKE_CLOSE_LANDS=0
  run_done 7
  assert_failure
  assert_output --partial "still open"
  [ "$(wc -l < "${FAKE}/close_calls")" -eq 1 ]
}

@test "done: is a no-op on an already-closed issue" {
  echo '{"state":"closed"}' > "${FAKE}/state"
  run_done 7
  assert_success
  assert_output --partial "already closed"
  [ ! -e "${FAKE}/notes" ]
  [ ! -e "${FAKE}/close_calls" ]
}

@test "done: a failed branch deletion warns but still closes the issue" {
  merged_mr
  FAKE_BRANCHES="boucle/7-fix"
  FAKE_DELETE_FAILS=boucle/7-fix
  run_done 7
  assert_success
  assert_output --partial "WARN"
  [ "$(wc -l < "${FAKE}/close_calls")" -eq 1 ]
}

@test "done: GitHub-shaped MR evidence names head.ref, not boucle/<iid>" {
  echo "12" > "${FAKE}/merged_mr_iid"
  echo '{"number":12,"merged":true,"head":{"ref":"boucle/7-fix"},"merge_commit_sha":"deadbeef"}' > "${FAKE}/mr"
  run_done 7
  assert_success
  grep -q 'boucle/7-fix' "${FAKE}/notes"
  ! grep -q 'branch `boucle/7`' "${FAKE}/notes"
}

@test "done: help lists the command" {
  run env -i PATH="${PATH}" HOME="${HOME}" bash "${REAL_HOME}/bin/boucle" help
  assert_success
  assert_output --partial "done <iid>"
}
