#!/usr/bin/env bats
# test/onboarding.bats — new-member onboarding (#339).
#
# The welcome issue is created by the doctor's member poll (neither forge has
# a member webhook). These tests stub the forge layer and assert the
# fail-open contract: disabled = zero API calls, first run = baseline only,
# one issue per new eligible member, dedup through the BOUCLE_ONBOARDED CI
# variable, and never a non-zero exit.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  TEST_TMP=$(mktemp -d)
  ONBOARD_ENABLED=true
  ONBOARD_LANG=en
  ONBOARD_USERS=""
  STUBS='
forge_issue_list_by_label() { echo "[]"; }
forge_issue_assign() { printf "%s" "$2" > "$TMP/assignee"; }
forge_ci_var_get() { cat "$TMP/state" 2> /dev/null || true; }
forge_ci_var_set() { printf "%s" "$2" > "$TMP/state"; }
'
}

teardown() {
  rm -rf "$TEST_TMP"
}

# run_onboarding <script> — source lib/boucle-ci/onboarding.sh and run
# boucle_onboarding_run under a fixed forge context. The workspace is the
# test temp dir, so a doc read never falls back to the engine repo's README.
run_onboarding() {
  run env TMP="$TEST_TMP" BOUCLE_HOME="$PWD" BOUCLE_WORKSPACE="$TEST_TMP" \
    BOUCLE_PROJECT_PATH=group/proj BOUCLE_FORGE_HOST=gitlab.example.com \
    BOUCLE_DEFAULT_BRANCH=main BOUCLE_FORGE=gitlab BOUCLE_BOT_USERNAME=up-bot \
    "BOUCLE_ONBOARD_ENABLED=$ONBOARD_ENABLED" \
    "BOUCLE_ONBOARD_LANG=$ONBOARD_LANG" \
    "BOUCLE_ONBOARD_USERS=$ONBOARD_USERS" \
    bash -c "$1"
}

seed_readme() {
  printf '# Test project\n\nHello contributors.\n' > "$TEST_TMP/README.md"
}

# ── Master switch ──────────────────────────────────────────────────────

@test "onboarding: disabled makes zero forge calls" {
  ONBOARD_ENABLED=false
  run_onboarding "$STUBS"'
forge_member_list() { echo "called" >> "$TMP/calls"; }
forge_ci_var_get() { echo "called" >> "$TMP/calls"; }
source lib/boucle-ci/onboarding.sh
boucle_onboarding_run'
  assert_success
  assert_output --partial "onboarding: off (BOUCLE_ONBOARD_ENABLED unset or not true)"
  run test -e "$TEST_TMP/calls"
  assert_failure
}

@test "onboarding: truthy values other than true/1/yes/on stay off" {
  ONBOARD_ENABLED=maybe
  run_onboarding "$STUBS"'
forge_member_list() { echo "called" >> "$TMP/calls"; }
source lib/boucle-ci/onboarding.sh
boucle_onboarding_run'
  assert_success
  assert_output --partial "onboarding: off"
  run test -e "$TEST_TMP/calls"
  assert_failure
}

# ── Baseline ───────────────────────────────────────────────────────────

@test "onboarding: first run records a baseline and sends nothing" {
  run_onboarding "$STUBS"'
forge_member_list() { printf "1\talice\tAlice\t40\n2\tbob\tBob\t30\n3\tup-bot\tBot\t50\n4\tcarol\tCarol\t20\n"; }
forge_issue_create() { echo "CREATE" >> "$TMP/calls"; echo 42; }
source lib/boucle-ci/onboarding.sh
boucle_onboarding_run'
  assert_success
  assert_output --partial "onboarding: baseline recorded (2 members) — nothing sent"
  run test -e "$TEST_TMP/calls"
  assert_failure
  run cat "$TEST_TMP/state"
  assert_output "v1:alice,bob"
}

@test "onboarding: baseline excludes the bot by login and by numeric id" {
  BOT_ID_MEMBER=$(printf '7\trobot\tRobot\t50')
  run_onboarding "$STUBS"'
forge_member_list() { printf "1\talice\tAlice\t40\n'"$BOT_ID_MEMBER"'\n9\tup-bot\tBot\t50\n"; }
forge_issue_create() { echo "CREATE" >> "$TMP/calls"; echo 42; }
source lib/boucle-ci/onboarding.sh
BOUCLE_BOT_ID=7 boucle_onboarding_run'
  assert_success
  assert_output --partial "onboarding: baseline recorded (1 members) — nothing sent"
  run cat "$TEST_TMP/state"
  assert_output "v1:alice"
}

# ── Welcome issue ──────────────────────────────────────────────────────

@test "onboarding: a new eligible member gets one welcome issue, assigned, with tutorial, doc link and excerpt" {
  seed_readme
  printf 'v1:alice' > "$TEST_TMP/state"
  run_onboarding "$STUBS"'
forge_member_list() { printf "1\talice\tAlice\t40\n2\tbob\tBob\t30\n"; }
forge_issue_create() { printf "%s" "$2" > "$TMP/body"; printf "%s" "$1" > "$TMP/title"; echo 42; }
source lib/boucle-ci/onboarding.sh
boucle_onboarding_run'
  assert_success
  assert_output --partial "onboarding: welcome issue #42 for @bob"
  refute_output --partial "WARN"
  run cat "$TEST_TMP/title"
  assert_output "Welcome to proj, @bob"
  run cat "$TEST_TMP/assignee"
  assert_output "2"
  run grep -c 'boucle:onboard v=1 user=' "$TEST_TMP/body"
  assert_output "1"
  run grep -q '^# Welcome to proj, @bob$' "$TEST_TMP/body"
  assert_success
  run grep -q 'Read README.md: https://gitlab.example.com/group/proj/-/blob/main/README.md' "$TEST_TMP/body"
  assert_success
  run grep -q '^Excerpt:$' "$TEST_TMP/body"
  assert_success
  run grep -q '^> # Test project$' "$TEST_TMP/body"
  assert_success
  # The interactive-mode guide is linked from the engine's public repository.
  run grep -q 'https://github.com/ankaboot-source/boucle/blob/main/lib/onboarding/harness-en.md$' "$TEST_TMP/body"
  assert_success
  run cat "$TEST_TMP/state"
  assert_output "v1:alice,bob"
}

@test "onboarding: an ONBOARDING.md override can link the boucle:board issue" {
  seed_readme
  printf 'Board: {{BOARD_URL}} for @{{LOGIN}}\n' > "$TEST_TMP/ONBOARDING.md"
  printf 'v1:alice' > "$TEST_TMP/state"
  run_onboarding "$STUBS"'
forge_member_list() { printf "1\talice\tAlice\t40\n2\tbob\tBob\t30\n"; }
forge_issue_list_by_label() { echo "[{\"iid\":77}]"; }
forge_issue_create() { printf "%s" "$2" > "$TMP/body"; echo 42; }
source lib/boucle-ci/onboarding.sh
boucle_onboarding_run'
  assert_success
  run grep -q '^Board: https://gitlab.example.com/group/proj/-/issues/77 for @bob$' "$TEST_TMP/body"
  assert_success
}

@test "onboarding: below-Developer members and the bot are ignored" {
  printf 'v1:alice' > "$TEST_TMP/state"
  run_onboarding "$STUBS"'
forge_member_list() { printf "1\talice\tAlice\t40\n2\tcarol\tCarol\t20\n3\tdave\tDave\t0\n9\tup-bot\tBot\t50\n"; }
forge_issue_create() { echo "CREATE" >> "$TMP/calls"; echo 42; }
source lib/boucle-ci/onboarding.sh
boucle_onboarding_run'
  assert_success
  run test -e "$TEST_TMP/calls"
  assert_failure
  run cat "$TEST_TMP/state"
  assert_output "v1:alice"
}

# ── One-off backfill ───────────────────────────────────────────────────

@test "onboarding: BOUCLE_ONBOARD_USERS works on the first run (after the baseline)" {
  seed_readme
  ONBOARD_USERS=bob
  run_onboarding "$STUBS"'
forge_member_list() { printf "1\talice\tAlice\t40\n2\tbob\tBob\t30\n"; }
forge_issue_create() { printf "%s" "$2" > "$TMP/body"; echo 42; }
source lib/boucle-ci/onboarding.sh
boucle_onboarding_run'
  assert_success
  assert_output --partial "onboarding: baseline recorded (2 members) — nothing sent"
  assert_output --partial "onboarding: welcome issue #42 for @bob"
  run cat "$TEST_TMP/state"
  assert_output "v1:alice,bob"
}

@test "onboarding: the backfill is ignored once the login is recorded" {
  ONBOARD_USERS=alice,bob
  printf 'v1:alice,bob' > "$TEST_TMP/state"
  run_onboarding "$STUBS"'
forge_member_list() { printf "1\talice\tAlice\t40\n2\tbob\tBob\t30\n"; }
forge_issue_create() { echo "CREATE" >> "$TMP/calls"; echo 42; }
source lib/boucle-ci/onboarding.sh
boucle_onboarding_run'
  assert_success
  run test -e "$TEST_TMP/calls"
  assert_failure
}

@test "onboarding: a backfill login that is not an eligible member is ignored" {
  ONBOARD_USERS=ghost
  printf 'v1:alice' > "$TEST_TMP/state"
  run_onboarding "$STUBS"'
forge_member_list() { printf "1\talice\tAlice\t40\n"; }
forge_issue_create() { echo "CREATE" >> "$TMP/calls"; echo 42; }
source lib/boucle-ci/onboarding.sh
boucle_onboarding_run'
  assert_success
  run test -e "$TEST_TMP/calls"
  assert_failure
}

@test "onboarding: logins are compared case-insensitively" {
  ONBOARD_USERS=Bob
  printf 'v1:alice' > "$TEST_TMP/state"
  run_onboarding "$STUBS"'
forge_member_list() { printf "1\talice\tAlice\t40\n2\tBob\tBob\t30\n"; }
forge_issue_create() { printf "%s" "$2" > "$TMP/body"; echo 42; }
source lib/boucle-ci/onboarding.sh
boucle_onboarding_run'
  assert_success
  assert_output --partial "onboarding: welcome issue #42 for @Bob"
  run cat "$TEST_TMP/state"
  assert_output "v1:alice,bob"
}

# ── Fail-open paths ────────────────────────────────────────────────────

@test "onboarding: a member-listing failure warns, writes no state and returns 0" {
  run_onboarding "$STUBS"'
forge_member_list() { return 1; }
forge_ci_var_set() { echo "WRITE" >> "$TMP/calls"; }
source lib/boucle-ci/onboarding.sh
boucle_onboarding_run'
  assert_success
  assert_output --partial "onboarding: WARN — could not list project members"
  run test -e "$TEST_TMP/calls"
  assert_failure
  run test -e "$TEST_TMP/state"
  assert_failure
}

@test "onboarding: a missing doc file still creates the body with a not-found line" {
  printf 'v1:alice' > "$TEST_TMP/state"
  run_onboarding "$STUBS"'
forge_member_list() { printf "1\talice\tAlice\t40\n2\tbob\tBob\t30\n"; }
forge_issue_create() { printf "%s" "$2" > "$TMP/body"; echo 42; }
source lib/boucle-ci/onboarding.sh
boucle_onboarding_run'
  assert_success
  assert_output --partial "onboarding: welcome issue #42 for @bob"
  run grep -q 'The configured documentation file `README.md` was not found on the `main` branch.' "$TEST_TMP/body"
  assert_success
  run grep -c 'boucle:onboard v=1 user=' "$TEST_TMP/body"
  assert_output "1"
}

@test "onboarding: ONBOARDING.md replaces the tutorial template and still gets one marker" {
  seed_readme
  printf 'Welcome aboard, {{LOGIN}}!\n\n{{PROJECT_NAME}} is glad to have you.\n' > "$TEST_TMP/ONBOARDING.md"
  printf 'v1:alice' > "$TEST_TMP/state"
  run_onboarding "$STUBS"'
forge_member_list() { printf "1\talice\tAlice\t40\n2\tbob\tBob\t30\n"; }
forge_issue_create() { printf "%s" "$2" > "$TMP/body"; echo 42; }
source lib/boucle-ci/onboarding.sh
boucle_onboarding_run'
  assert_success
  run grep -q 'Welcome aboard, bob!' "$TEST_TMP/body"
  assert_success
  run grep -q 'proj is glad to have you.' "$TEST_TMP/body"
  assert_success
  run grep -q 'What boucle does' "$TEST_TMP/body"
  assert_failure
  run grep -c 'boucle:onboard v=1 user=' "$TEST_TMP/body"
  assert_output "1"
}

@test "onboarding: a non-persistent BOUCLE_ONBOARDED warns and returns 0" {
  run_onboarding "$STUBS"'
forge_member_list() { printf "1\talice\tAlice\t40\n"; }
forge_ci_var_set() { :; }
forge_ci_var_get() { :; }
source lib/boucle-ci/onboarding.sh
boucle_onboarding_run'
  assert_success
  assert_output --partial "onboarding: baseline recorded (1 members) — nothing sent"
  assert_output --partial "WARN: onboarding: BOUCLE_ONBOARDED did not persist"
}

@test "onboarding: an unknown language warns and falls back to English" {
  seed_readme
  ONBOARD_LANG=de
  printf 'v1:alice' > "$TEST_TMP/state"
  run_onboarding "$STUBS"'
forge_member_list() { printf "1\talice\tAlice\t40\n2\tbob\tBob\t30\n"; }
forge_issue_create() { printf "%s" "$2" > "$TMP/body"; echo 42; }
source lib/boucle-ci/onboarding.sh
boucle_onboarding_run'
  assert_success
  assert_output --partial "unknown BOUCLE_ONBOARD_LANG='de'"
  run grep -q '^# Welcome to proj, @bob$' "$TEST_TMP/body"
  assert_success
}

@test "onboarding: BOUCLE_ONBOARD_LANG=fr uses the French tutorial and section" {
  seed_readme
  ONBOARD_LANG=fr
  printf 'v1:alice' > "$TEST_TMP/state"
  run_onboarding "$STUBS"'
forge_member_list() { printf "1\talice\tAlice\t40\n2\tbob\tBob\t30\n"; }
forge_issue_create() { printf "%s" "$2" > "$TMP/body"; echo 42; }
source lib/boucle-ci/onboarding.sh
boucle_onboarding_run'
  assert_success
  run grep -q '^# Bienvenue dans proj, @bob$' "$TEST_TMP/body"
  assert_success
  run grep -q '^## La documentation de votre projet$' "$TEST_TMP/body"
  assert_success
  # The interactive-mode guide is linked from the engine's public repository.
  run grep -q 'https://github.com/ankaboot-source/boucle/blob/main/lib/onboarding/harness-fr.md$' "$TEST_TMP/body"
  assert_success
  # The title follows the language too: it is the subject of the forge email.
  printf 'v1:alice' > "$TEST_TMP/state"
  run_onboarding "$STUBS"'
forge_member_list() { printf "1\talice\tAlice\t40\n2\tbob\tBob\t30\n"; }
forge_issue_create() { printf "%s" "$1" > "$TMP/title"; echo 42; }
source lib/boucle-ci/onboarding.sh
boucle_onboarding_run'
  assert_success
  run cat "$TEST_TMP/title"
  assert_output "Bienvenue dans proj, @bob"
}

@test "onboarding: a welcome issue left unassigned warns that no email was sent" {
  seed_readme
  printf 'v1:alice' > "$TEST_TMP/state"
  run_onboarding "$STUBS"'
forge_member_list() { printf "1\talice\tAlice\t40\n2\tbob\tBob\t30\n"; }
forge_issue_create() { echo 42; }
forge_issue_get() { echo "{\"assignees\":[{\"username\":\"someone_else\"}]}"; }
source lib/boucle-ci/onboarding.sh
boucle_onboarding_run'
  assert_success
  assert_output --partial "welcome issue #42 for @bob is not assigned to them — the forge notification email was not sent"
  # The issue exists: it counts as sent, so the sweep does not recreate it.
  run cat "$TEST_TMP/state"
  assert_output "v1:alice,bob"
}

@test "onboarding: an assignment that cannot be verified prints no warning" {
  seed_readme
  printf 'v1:alice' > "$TEST_TMP/state"
  run_onboarding "$STUBS"'
forge_member_list() { printf "1\talice\tAlice\t40\n2\tbob\tBob\t30\n"; }
forge_issue_create() { echo 42; }
forge_issue_get() { echo "not json"; }
source lib/boucle-ci/onboarding.sh
boucle_onboarding_run'
  assert_success
  refute_output --partial "not assigned"
  refute_output --partial "WARN"
}

@test "onboarding: an assignment shown by the forge prints no warning" {
  seed_readme
  printf 'v1:alice' > "$TEST_TMP/state"
  run_onboarding "$STUBS"'
forge_member_list() { printf "1\talice\tAlice\t40\n2\tbob\tBob\t30\n"; }
forge_issue_create() { echo 42; }
forge_issue_get() { echo "{\"assignees\":[{\"username\":\"BOB\"}]}"; }
source lib/boucle-ci/onboarding.sh
boucle_onboarding_run'
  assert_success
  refute_output --partial "WARN"
}

@test "onboarding: the excerpt is clamped to BOUCLE_ONBOARD_EXCERPT_LINES" {
  seed_readme
  printf 'line one\nline two\nline three\n' > "$TEST_TMP/DOC.md"
  printf 'v1:alice' > "$TEST_TMP/state"
  run env TMP="$TEST_TMP" BOUCLE_HOME="$PWD" BOUCLE_WORKSPACE="$TEST_TMP" \
    BOUCLE_PROJECT_PATH=group/proj BOUCLE_FORGE_HOST=gitlab.example.com \
    BOUCLE_DEFAULT_BRANCH=main BOUCLE_FORGE=gitlab BOUCLE_ONBOARD_ENABLED=true \
    BOUCLE_ONBOARD_DOC=DOC.md BOUCLE_ONBOARD_EXCERPT_LINES=1 \
    bash -c "$STUBS"'
forge_member_list() { printf "1\talice\tAlice\t40\n2\tbob\tBob\t30\n"; }
forge_issue_create() { printf "%s" "$2" > "$TMP/body"; echo 42; }
source lib/boucle-ci/onboarding.sh
boucle_onboarding_run'
  assert_success
  run grep -q '^> line one$' "$TEST_TMP/body"
  assert_success
  run grep -q 'line two' "$TEST_TMP/body"
  assert_failure
}

# ── Forge helper: forge_member_list ────────────────────────────────────

@test "gitlab forge_member_list prints active members as id/login/name/level TSV" {
  run bash -c '
    BOUCLE_PROJECT_ID="123"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    glab() {
      printf "%s\n" "[{\"id\":1,\"username\":\"alice\",\"name\":\"Alice A\",\"access_level\":40,\"state\":\"active\"},{\"id\":2,\"username\":\"blocked\",\"name\":\"B\",\"access_level\":40,\"state\":\"blocked\"},{\"id\":3,\"username\":\"\",\"name\":\"No Login\",\"access_level\":40,\"state\":\"active\"},{\"id\":4,\"username\":\"bob\",\"name\":\"\",\"access_level\":30,\"state\":\"active\"}]"
    }
    source bin/forge/gitlab.sh
    forge_member_list
  '
  assert_success
  assert_output "$(printf '1\talice\tAlice A\t40\n4\tbob\t\t30')"
}

@test "github forge_member_list maps permissions to access levels" {
  run bash -c '
    BOUCLE_PROJECT_ID="owner/repo"
    BOUCLE_TOKEN="x"
    gh() {
      printf "%s\n" "[{\"id\":10,\"login\":\"admin1\",\"name\":\"A\",\"permissions\":{\"admin\":true,\"maintain\":true,\"push\":true,\"pull\":true}},{\"id\":11,\"login\":\"maintain1\",\"name\":\"M\",\"permissions\":{\"admin\":false,\"maintain\":true,\"push\":true,\"pull\":true}},{\"id\":12,\"login\":\"push1\",\"name\":\"\",\"permissions\":{\"admin\":false,\"maintain\":false,\"push\":true,\"pull\":true}},{\"id\":13,\"login\":\"pull1\",\"name\":\"\",\"permissions\":{\"admin\":false,\"maintain\":false,\"push\":false,\"pull\":true}},{\"id\":14,\"login\":\"none1\",\"name\":\"\",\"permissions\":{\"admin\":false,\"maintain\":false,\"push\":false,\"pull\":false}}]"
    }
    source bin/forge/github.sh
    forge_member_list
  '
  assert_success
  assert_output "$(printf '10\tadmin1\tA\t40\n11\tmaintain1\tM\t40\n12\tpush1\t\t30\n13\tpull1\t\t20\n14\tnone1\t\t10')"
}

# ── Doctor hook ────────────────────────────────────────────────────────

@test "doctor: onboarding is sourced and runs before the adaptive-cadence short-circuit" {
  run grep -q 'source "$BOUCLE_HOME/lib/boucle-ci/onboarding.sh"' lib/boucle-ci/doctor.sh
  assert_success
  entry=$(grep -n 'boucle_onboarding_run || true' lib/boucle-ci/doctor.sh | head -1 | cut -d: -f1)
  cadence=$(grep -n '# ── Adaptive cadence' lib/boucle-ci/doctor.sh | head -1 | cut -d: -f1)
  [ -n "$entry" ] && [ -n "$cadence" ] && [ "$entry" -lt "$cadence" ]
}
