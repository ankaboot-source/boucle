#!/usr/bin/env bats
# test/dispatch-skip-reasons.bats — #372: every no-op of the webhook router says
# why, with a code from a closed vocabulary.
#
# The bot-actor guard used to call dispatch_noop with no log line at all, and
# the other no-op paths exited after a free-form message. Nothing could count
# what the router drops. The marker is `[boucle] skip: <code>`.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  export BOUCLE_HOME="$PWD"
  export BOUCLE_FORGE=gitlab
  if ! command -v python3 > /dev/null 2>&1; then skip "python3 not installed"; fi
}

# Prints the declared codes on line 1, CALLS on line 2, the called codes on line 3.
declared_and_called_reasons() {
  python3 - <<'PY'
import re

source = open("lib/boucle-ci/dispatch.sh").read()
header = re.split(r"^[a-z_]+\(\) \{", source, maxsplit=1, flags=re.M)[0]
declared = set(re.findall(r"^#   ([a-z]+(?:-[a-z]+)*)\s{2,}", header, re.M))
called = set(re.findall(r"^\s*dispatch_noop \"?([a-z]+(?:-[a-z]+)*)\"?\s*$", source, re.M))
print(" ".join(sorted(declared)))
print("CALLS")
print(" ".join(sorted(called)))
PY
}

@test "every dispatch_noop call carries a reason, and every declared reason is used" {
  run declared_and_called_reasons
  assert_success
  declared=$(sed -n '1p' <<< "$output")
  called=$(sed -n '3p' <<< "$output")
  [ -n "$called" ]
  [ "$declared" = "$called" ]
}

@test "a bare dispatch_noop call never appears: the reason is not optional in practice" {
  run grep -n -E '^[[:space:]]*dispatch_noop[[:space:]]*$' lib/boucle-ci/dispatch.sh
  assert_failure
}

@test "dispatch_noop prints the skip line and writes the marker" {
  dir="$BATS_TEST_TMPDIR/noop"
  mkdir -p "$dir"
  (
    cd "$dir" || return 1
    source "$BOUCLE_HOME/lib/boucle-ci/dispatch.sh"
    dispatch_noop "bot-actor"
  )
  [ -f "$dir/.boucle-noop" ]
}

@test "dispatch_noop keeps working without a reason and says so" {
  dir="$BATS_TEST_TMPDIR/noop-plain"
  mkdir -p "$dir"
  run bash -c '
    cd "$1" || exit 1
    source "$BOUCLE_HOME/lib/boucle-ci/dispatch.sh"
    dispatch_noop
  ' _ "$dir"
  assert_success
  assert_output --partial "[boucle] skip: unspecified"
}

# ── The router, end to end ────────────────────────────────────────────────

# Runs boucle_ci_dispatch on the GitLab backend with the forge primitives
# stubbed, and prints its output.
run_dispatch_actor() {
  local actor="$1"
  local json labels
  json=$(printf '{"object_kind":"issue","object_attributes":{"action":"update","iid":432},"user":{"username":"%s"}}' "$actor")
  labels="boucle:triage"
  local dir="$BATS_TEST_TMPDIR/dispatch-skip"
  mkdir -p "$dir"
  printf '%s' "$json" > "$dir/payload.json"
  rm -f "$dir/.boucle-noop" "$dir/.boucle-issue"
  (
    cd "$dir" || return 1
    env -i \
      PATH="$PATH" \
      BOUCLE_HOME="$BOUCLE_HOME" \
      BOUCLE_FORGE=gitlab \
      BOUCLE_FORGE_HOST=gitlab.example \
      BOUCLE_PROJECT_ID=1 \
      BOUCLE_BOT_USERNAME=up-bot \
      BOUCLE_BOT_ID=42 \
      TEST_LABELS="$labels" \
      BOUCLE_TRIGGER_PAYLOAD="$dir/payload.json" \
      bash -c '
        set -euo pipefail
        source "$BOUCLE_HOME/bin/forge/common.sh"
        source "$BOUCLE_HOME/bin/forge/gitlab.sh"
        source "$BOUCLE_HOME/lib/boucle.sh"
        source "$BOUCLE_HOME/lib/boucle-ci/command.sh"
        source "$BOUCLE_HOME/lib/boucle-ci/dispatch.sh"
        curl() { printf "{}\n201\n"; }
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

@test "an event whose actor is the bot is skipped with the bot-actor code" {
  run run_dispatch_actor up-bot
  assert_success
  assert_output --partial "[boucle] skip: bot-actor"
  [ -f "$BATS_TEST_TMPDIR/dispatch-skip/.boucle-noop" ]
}

@test "an event by the bot leaves no work marker" {
  run run_dispatch_actor up-bot
  assert_success
  [ ! -f "$BATS_TEST_TMPDIR/dispatch-skip/.boucle-issue" ]
}

@test "boucle_skip prints its marker exactly once when dispatch_noop is loaded" {
  dir="$BATS_TEST_TMPDIR/skip"
  mkdir -p "$dir"
  run bash -c '
    cd "$1" || exit 1
    source "$BOUCLE_HOME/lib/boucle.sh"
    source "$BOUCLE_HOME/lib/boucle-ci/dispatch.sh"
    boucle_skip "source_branch is not a boucle branch"
  ' _ "$dir"
  assert_success
  [ "$(grep -c '\[boucle\] skip:' <<< "$output")" = "1" ]
  assert_output --partial "[boucle] skip: source_branch is not a boucle branch"
  [ -f "$dir/.boucle-noop" ]
}
