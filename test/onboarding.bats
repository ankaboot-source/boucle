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
  ONBOARD_MAX_PER_RUN=""
  STUBS='
forge_issue_list_by_label() { echo "[]"; }
forge_issue_assign() { printf "%s" "$2" > "$TMP/assignee"; }
forge_ci_var_get() { cat "$TMP/state" 2> /dev/null || true; }
forge_ci_var_set() { printf "%s" "$2" > "$TMP/state"; }
# No welcome issue exists unless a test says otherwise (#410). The lookup is
# the forge-side dedup authority, so every sweep calls it.
forge_onboard_issue_lookup() { :; }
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
    "BOUCLE_ONBOARD_MAX_PER_RUN=$ONBOARD_MAX_PER_RUN" \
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

# ── Forge-side dedup and per-run cap (#410) ────────────────────────────
#
# The incident: the bot was a GitLab Developer, so its BOUCLE_ONBOARDED write
# failed silently. Every sweep re-read an empty state, treated the backfill
# login as a candidate and created one more welcome issue — 693 issues for
# one member. The welcome marker in the forge is the guard that survives a
# lost write, and a failed lookup MUST NOT create.

@test "onboarding: an existing welcome issue marker is recorded, not re-sent" {
  printf 'v1:alice' > "$TEST_TMP/state"
  run_onboarding "$STUBS"'
forge_member_list() { printf "1\talice\tAlice\t40\n2\tbob\tBob\t30\n"; }
forge_onboard_issue_lookup() { [ "$1" = "bob" ] && echo 77; return 0; }
forge_issue_create() { echo "CREATE" >> "$TMP/calls"; echo 42; }
source lib/boucle-ci/onboarding.sh
boucle_onboarding_run'
  assert_success
  assert_output --partial "onboarding: @bob already has welcome issue #77 — recording, not re-sending"
  run test -e "$TEST_TMP/calls"
  assert_failure
  run cat "$TEST_TMP/state"
  assert_output "v1:alice,bob"
}

@test "onboarding: ten sweeps with a non-writable state variable send exactly one welcome per member" {
  seed_readme
  ONBOARD_USERS=bob
  run_onboarding "$STUBS"'
forge_member_list() { printf "1\talice\tAlice\t40\n2\tbob\tBob\t30\n"; }
# A GitLab Developer bot: the variable write fails silently.
forge_ci_var_set() { :; }
forge_ci_var_get() { :; }
# The forge marker is the only durable state.
forge_onboard_issue_lookup() { grep -qixF -- "$1" "$TMP/created" 2> /dev/null && echo 42; return 0; }
forge_issue_create() {
  printf "%s\n" "$2" | grep -o "boucle:onboard v=1 user=[^ ]*" | sed "s/.*user=//" >> "$TMP/created"
  echo 42
}
source lib/boucle-ci/onboarding.sh
for _ in $(seq 10); do boucle_onboarding_run > /dev/null 2>&1 || exit 9; done
boucle_onboarding_run'
  assert_success
  assert_output --partial "WARN: onboarding: BOUCLE_ONBOARDED did not persist"
  run sort "$TEST_TMP/created"
  assert_output "bob"
}

@test "onboarding: one sweep creates at most BOUCLE_ONBOARD_MAX_PER_RUN issues, the rest wait" {
  seed_readme
  printf 'v1:alice' > "$TEST_TMP/state"
  run_onboarding "$STUBS"'
forge_member_list() {
  printf "1\talice\tAlice\t40\n"
  for i in $(seq -w 1 20); do printf "%s\tm$i\tM\t30\n" "$((10#$i + 1))"; done
}
forge_issue_create() { echo "CREATE $1" >> "$TMP/calls"; echo 42; }
source lib/boucle-ci/onboarding.sh
boucle_onboarding_run'
  assert_success
  assert_output --partial "onboarding: capping this sweep at 5 welcome issue(s) — 15 candidate(s) wait for a later sweep"
  run grep -c '^CREATE ' "$TEST_TMP/calls"
  assert_output "5"
  # Only the created logins are recorded: the rest stay candidates.
  run cat "$TEST_TMP/state"
  assert_output "v1:alice,m01,m02,m03,m04,m05"
}

@test "onboarding: BOUCLE_ONBOARD_MAX_PER_RUN falls back and clamps" {
  run bash -c '
    source lib/boucle-ci/onboarding.sh
    printf "%s " "$(_onboarding_int "" 5 1 50)"
    printf "%s " "$(_onboarding_int bogus 5 1 50)"
    printf "%s " "$(_onboarding_int 0 5 1 50)"
    printf "%s" "$(_onboarding_int 999 5 1 50)"
  '
  assert_success
  assert_output "5 5 1 50"
}

@test "onboarding: a failed welcome lookup creates nothing, warns and leaves the state untouched" {
  seed_readme
  printf 'v1:alice' > "$TEST_TMP/state"
  run_onboarding "$STUBS"'
forge_member_list() { printf "1\talice\tAlice\t40\n2\tbob\tBob\t30\n"; }
forge_onboard_issue_lookup() { return 1; }
forge_issue_create() { echo "CREATE" >> "$TMP/calls"; echo 42; }
forge_ci_var_set() { echo "WRITE" >> "$TMP/calls"; }
source lib/boucle-ci/onboarding.sh
boucle_onboarding_run'
  assert_success
  assert_output --partial "WARN: onboarding: could not look up an existing welcome issue for @bob"
  run test -e "$TEST_TMP/calls"
  assert_failure
  run cat "$TEST_TMP/state"
  assert_output "v1:alice"
}

@test "onboarding: a missing welcome lookup skips the sweep instead of guessing" {
  run_onboarding '
forge_member_list() { printf "1\talice\tAlice\t40\n"; }
forge_issue_create() { echo "CREATE" >> "$TMP/calls"; echo 42; }
source lib/boucle-ci/onboarding.sh
boucle_onboarding_run'
  assert_success
  assert_output --partial "WARN — forge_onboard_issue_lookup is unavailable"
  run test -e "$TEST_TMP/calls"
  assert_failure
}

@test "onboarding: a marker for @alice2 does not make @alice look welcomed" {
  seed_readme
  ONBOARD_USERS=alice
  run_onboarding "$STUBS"'
source bin/forge/common.sh
forge_member_list() { printf "1\talice\tAlice\t40\n2\talice2\tAlice Two\t30\n"; }
forge_onboard_issue_lookup() { forge_onboard_marker_matches "<!-- boucle:onboard v=1 user=alice2 -->" "$1" && echo 55; return 0; }
forge_issue_create() { printf "%s" "$2" > "$TMP/body"; echo 56; }
source lib/boucle-ci/onboarding.sh
boucle_onboarding_run'
  assert_success
  refute_output --partial "already has welcome issue"
  assert_output --partial "onboarding: welcome issue #56 for @alice"
  run grep -c 'boucle:onboard v=1 user=alice -->' "$TEST_TMP/body"
  assert_output "1"
}

@test "onboarding: the body marker is exactly the one the dedup lookup parses" {
  # Pins lib/boucle-ci/onboarding.sh's literal to forge_onboard_marker
  # (bin/forge/common.sh): a format drift would silently disable the dedup.
  run bash -c '
    source bin/forge/common.sh
    source lib/boucle-ci/onboarding.sh
    body=$(_onboarding_body bob proj en 2> /dev/null)
    [ "$(forge_onboard_marker bob)" = "<!-- boucle:onboard v=1 user=bob -->" ] || exit 1
    forge_onboard_marker_matches "$body" bob || exit 2
    [ "$(printf "%s\n" "$body" | grep -c "boucle:onboard v=1 user=")" = "1" ] || exit 3
  '
  assert_success
}

# ── Forge helper: forge_onboard_issue_lookup ───────────────────────────

@test "gitlab forge_onboard_issue_lookup matches the marker exactly, any state" {
  run bash -c '
    BOUCLE_PROJECT_ID="123"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    glab() {
      printf "%s\n" "[{\"iid\":42,\"description\":\"hello\n<!-- boucle:onboard v=1 user=alice -->\",\"state\":\"closed\"},{\"iid\":43,\"description\":\"<!-- boucle:onboard v=1 user=alice2 -->\"}]"
    }
    source bin/forge/gitlab.sh
    printf "alice=%s\n" "$(forge_onboard_issue_lookup alice)"
    printf "alice2=%s\n" "$(forge_onboard_issue_lookup alice2)"
    printf "any=%s\n" "$(forge_onboard_issue_lookup)"
    printf "none=[%s]\n" "$(forge_onboard_issue_lookup bob)"
  '
  assert_success
  assert_output "$(printf 'alice=42\nalice2=43\nany=42\nnone=[]')"
}

@test "gitlab forge_onboard_issue_lookup fails closed on an API error or garbage" {
  run bash -c '
    BOUCLE_PROJECT_ID="123"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    glab() { return 1; }
    source bin/forge/gitlab.sh
    forge_onboard_issue_lookup alice; printf "error=%s\n" "$?"
    glab() { printf "%s" "not json"; }
    forge_onboard_issue_lookup alice; printf "garbage=%s\n" "$?"
  '
  assert_success
  assert_output "$(printf 'error=1\ngarbage=1')"
}

@test "github forge_onboard_issue_lookup filters the issue list on the body marker" {
  run bash -c '
    BOUCLE_PROJECT_ID="owner/repo"
    BOUCLE_TOKEN="x"
    gh() {
      printf "%s\n" "[{\"number\":7,\"body\":\"hi\n<!-- boucle:onboard v=1 user=alice2 -->\"},{\"number\":9,\"body\":\"hello\n<!-- boucle:onboard v=1 user=alice -->\"},{\"number\":10,\"pull_request\":{},\"body\":\"<!-- boucle:onboard v=1 user=alice -->\"}]"
    }
    source bin/forge/github.sh
    printf "alice=%s\n" "$(forge_onboard_issue_lookup alice)"
    printf "alice2=%s\n" "$(forge_onboard_issue_lookup alice2)"
    printf "none=[%s]\n" "$(forge_onboard_issue_lookup bob)"
    gh() { return 1; }
    forge_onboard_issue_lookup alice; printf "error=%s\n" "$?"
  '
  assert_success
  assert_output "$(printf 'alice=9\nalice2=7\nnone=[]\nerror=1')"
}

# ── Forge helper: forge_marker_issue_lookup (#453) ─────────────────────

@test "gitlab forge_marker_issue_lookup matches the exact marker line, any state" {
  run bash -c '
    BOUCLE_PROJECT_ID="123"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    glab() {
      printf "%s\n" "[
        {\"iid\":42,\"state\":\"closed\",\"description\":\"hello\n<!-- boucle:charter v=1 doc=CONTEXT.md -->\"},
        {\"iid\":43,\"state\":\"opened\",\"description\":\"<!-- boucle:charter v=1 doc=DESIGN.md -->\"},
        {\"iid\":44,\"state\":\"opened\",\"description\":\"see <!-- boucle:charter v=1 doc=CONTEXT.md --> inline\"},
        {\"iid\":45,\"state\":\"opened\",\"description\":\"<!-- boucle:charter v=1 doc=CONTEXT.md.bak -->\"}
      ]"
    }
    source bin/forge/gitlab.sh
    printf "context=%s\n" "$(forge_marker_issue_lookup "<!-- boucle:charter v=1 doc=CONTEXT.md -->")"
    printf "design=%s\n" "$(forge_marker_issue_lookup "<!-- boucle:charter v=1 doc=DESIGN.md -->")"
    printf "none=[%s]\n" "$(forge_marker_issue_lookup "<!-- boucle:charter v=1 doc=OTHER.md -->")"
    printf "empty=[%s] rc=%s\n" "$(forge_marker_issue_lookup "")" "$?"
  '
  assert_success
  # An inline mention (#44) and a longer doc name (#45) are not markers: only
  # a line of its own matches, so #42 answers CONTEXT.md even though it is
  # closed.
  assert_output "$(printf 'context=42\ndesign=43\nnone=[]\nempty=[] rc=1')"
}

@test "gitlab forge_marker_issue_lookup fails closed on an API error or garbage" {
  run bash -c '
    BOUCLE_PROJECT_ID="123"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    glab() { return 1; }
    source bin/forge/gitlab.sh
    forge_marker_issue_lookup "<!-- boucle:charter v=1 doc=CONTEXT.md -->"; printf "error=%s\n" "$?"
    glab() { printf "%s" "not json"; }
    forge_marker_issue_lookup "<!-- boucle:charter v=1 doc=CONTEXT.md -->"; printf "garbage=%s\n" "$?"
    glab() { printf "%s" ""; }
    forge_marker_issue_lookup "<!-- boucle:charter v=1 doc=CONTEXT.md -->"; printf "empty=%s\n" "$?"
    glab() { printf "%s" "{\"message\":\"throttled\"}"; }
    forge_marker_issue_lookup "<!-- boucle:charter v=1 doc=CONTEXT.md -->"; printf "nonarray=%s\n" "$?"
    BOUCLE_PROJECT_ID=""
    forge_marker_issue_lookup "<!-- boucle:charter v=1 doc=CONTEXT.md -->"; printf "noproject=%s\n" "$?"
  '
  assert_success
  assert_output "$(printf 'error=1\ngarbage=1\nempty=1\nnonarray=1\nnoproject=1')"
}

@test "github forge_marker_issue_lookup filters on the body and never matches a PR" {
  run bash -c '
    BOUCLE_PROJECT_ID="owner/repo"
    BOUCLE_TOKEN="x"
    gh() {
      printf "%s\n" "[
        {\"number\":7,\"body\":\"hi\n<!-- boucle:charter v=1 doc=CONTEXT.md -->\"},
        {\"number\":10,\"pull_request\":{},\"body\":\"<!-- boucle:charter v=1 doc=DESIGN.md -->\"},
        {\"number\":11,\"body\":\"see <!-- boucle:charter v=1 doc=DESIGN.md --> inline\"}
      ]"
    }
    source bin/forge/github.sh
    printf "context=%s\n" "$(forge_marker_issue_lookup "<!-- boucle:charter v=1 doc=CONTEXT.md -->")"
    printf "design=[%s]\n" "$(forge_marker_issue_lookup "<!-- boucle:charter v=1 doc=DESIGN.md -->")"
    gh() { return 1; }
    forge_marker_issue_lookup "<!-- boucle:charter v=1 doc=CONTEXT.md -->"; printf "error=%s\n" "$?"
  '
  assert_success
  # DESIGN.md is a PR (#10) and an inline mention (#11): neither is an issue
  # carrying the marker.
  assert_output "$(printf 'context=7\ndesign=[]\nerror=1')"
}

# ── Doctor hook ────────────────────────────────────────────────────────

@test "doctor: onboarding is sourced and runs before the adaptive-cadence short-circuit" {
  run grep -q 'source "$BOUCLE_HOME/lib/boucle-ci/onboarding.sh"' lib/boucle-ci/doctor.sh
  assert_success
  entry=$(grep -n 'boucle_onboarding_run || true' lib/boucle-ci/doctor.sh | head -1 | cut -d: -f1)
  cadence=$(grep -n '# ── Adaptive cadence' lib/boucle-ci/doctor.sh | head -1 | cut -d: -f1)
  [ -n "$entry" ] && [ -n "$cadence" ] && [ "$entry" -lt "$cadence" ]
}
