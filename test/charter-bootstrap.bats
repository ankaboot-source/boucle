#!/usr/bin/env bats
# test/charter-bootstrap.bats — charter bootstrap (#453).
#
# The doctor's charter pass offers to generate a missing CONTEXT.md / DESIGN.md
# as one dispatched issue per missing doc. These tests pin the contract:
# disabled = zero forge calls, the forge marker as the dedup authority in ANY
# state, fail-closed on a failed lookup, "incomplete" is not "missing", the two
# docs are independent, and the pass never fails a doctor sweep.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  TEST_TMP=$(mktemp -d)
  WS="$TEST_TMP/ws"
  ENGINE="$TEST_TMP/engine"
  mkdir -p "$WS" "$ENGINE/bin"
  CHARTER_ENABLED=true
  # The engine's real checker is only used by the tests that pin the exit-code
  # mapping against reality; every other test controls it with a stub.
  CHARTER_HOME="$ENGINE"
  # Default: DESIGN.md is missing (checker exit 2), the only bootstrap case.
  write_design_checker 2
}

teardown() {
  rm -rf "$TEST_TMP"
}

# write_design_checker <exit-code> — a stub engine whose charter checker answers
# <exit-code>, the way bin/check-design-charter answers 0/1/2.
write_design_checker() {
  cat > "$ENGINE/bin/check-design-charter" <<EOF
#!/usr/bin/env bash
exit $1
EOF
  chmod +x "$ENGINE/bin/check-design-charter"
}

# base_stubs — an empty forge: no issue anywhere, creation succeeds and records
# what it was given, assignment and chaining are recorded.
BASE_STUBS='
forge_issue_list_all() { printf "%s\n" "[]"; }
forge_issue_list_closed_recent() { printf "%s\n" "[]"; }
forge_issue_create() {
  local n
  n=$(( $(cat "$TMP/n" 2> /dev/null || echo 0) + 1 ))
  printf "%s" "$n" > "$TMP/n"
  printf "TITLE:%s\nLABELS:%s\n" "$1" "$3" >> "$TMP/created"
  printf "%s\n" "$2" > "$TMP/body.$n"
  printf "%s\n" "$n"
}
forge_issue_assign() { printf "%s %s\n" "$1" "$2" >> "$TMP/assign"; }
chain_to_role() { printf "%s|%s\n" "$1" "$2" >> "$TMP/chain"; }
'

# run_charter <script> — source lib/boucle-ci/charter.sh and run
# boucle_charter_bootstrap_run under a fixed forge context.
run_charter() {
  run env TMP="$TEST_TMP" WS="$WS" \
    BOUCLE_HOME="$CHARTER_HOME" BOUCLE_WORKSPACE="$WS" \
    BOUCLE_PROJECT_PATH=group/proj BOUCLE_PROJECT_ID=42 \
    BOUCLE_FORGE_HOST=gitlab.example.com BOUCLE_FORGE=gitlab \
    BOUCLE_BOT_ID=99 \
    "BOUCLE_CHARTER_BOOTSTRAP=$CHARTER_ENABLED" \
    bash -c "$1"
}

seed_context() {
  printf '# Test project\n\nA context file the project already has.\n' > "$WS/CONTEXT.md"
}

created_count() {
  local n
  n=$(grep -c '^TITLE:' "$TEST_TMP/created" 2> /dev/null) || n=0
  printf '%s\n' "$n"
}

# ── Master switch ──────────────────────────────────────────────────────

@test "charter: disabled makes zero forge calls" {
  CHARTER_ENABLED=false
  run_charter '
forge_issue_list_all() { echo "called" >> "$TMP/calls"; printf "%s\n" "[]"; }
forge_issue_list_closed_recent() { echo "called" >> "$TMP/calls"; printf "%s\n" "[]"; }
forge_issue_create() { echo "called" >> "$TMP/calls"; printf "1\n"; }
forge_issue_assign() { echo "called" >> "$TMP/calls"; }
chain_to_role() { echo "called" >> "$TMP/calls"; }
source lib/boucle-ci/charter.sh
boucle_charter_bootstrap_run'
  assert_success
  assert_output --partial "charter: off (BOUCLE_CHARTER_BOOTSTRAP unset or not true)"
  run test -e "$TEST_TMP/calls"
  assert_failure
}

@test "charter: unset leaves the pass off (the default)" {
  CHARTER_ENABLED=""
  run env TMP="$TEST_TMP" BOUCLE_HOME="$CHARTER_HOME" BOUCLE_WORKSPACE="$WS" \
    BOUCLE_BOT_ID=99 BOUCLE_FORGE=gitlab \
    bash -c '
forge_issue_create() { echo "called" >> "$TMP/calls"; printf "1\n"; }
forge_issue_assign() { :; }
chain_to_role() { :; }
source lib/boucle-ci/charter.sh
boucle_charter_bootstrap_run'
  assert_success
  assert_output --partial "charter: off"
  run test -e "$TEST_TMP/calls"
  assert_failure
}

@test "charter: truthy values other than true/1/yes/on stay off" {
  CHARTER_ENABLED=maybe
  run_charter "$BASE_STUBS"'
source lib/boucle-ci/charter.sh
boucle_charter_bootstrap_run'
  assert_success
  assert_output --partial "charter: off"
  run test -e "$TEST_TMP/created"
  assert_failure
}

# ── One issue per missing doc ──────────────────────────────────────────

@test "charter: a missing CONTEXT.md opens one dispatched issue" {
  write_design_checker 0
  run_charter "$BASE_STUBS"'
source lib/boucle-ci/charter.sh
boucle_charter_bootstrap_run'
  assert_success
  [ "$(created_count)" -eq 1 ]
  assert_output --partial "charter: CONTEXT.md bootstrap issue #1 created, labelled boucle:triage, assigned and chained"
  run grep -q '^TITLE:docs: write the missing project context charter (CONTEXT.md)$' "$TEST_TMP/created"
  assert_success
  # The split's label pair: the issue enters the loop at triage.
  run grep -qx 'LABELS:boucle:triage,boucle::status::bot' "$TEST_TMP/created"
  assert_success
  # Assigned to the bot (GitLab: the numeric id) and chained with an empty
  # role (a triage launch).
  run cat "$TEST_TMP/assign"
  assert_output "1 99"
  run cat "$TEST_TMP/chain"
  assert_output "1|"
  # The marker is the LAST line of the body: the lookup scans for exactly it.
  run tail -n 1 "$TEST_TMP/body.1"
  assert_output "<!-- boucle:charter v=1 doc=CONTEXT.md -->"
  # The body states what the file must contain, mirroring the engine's §§1-7.
  run grep -q 'Identity' "$TEST_TMP/body.1"
  assert_success
  run grep -q 'Technical constraints' "$TEST_TMP/body.1"
  assert_success
}

@test "charter: a present CONTEXT.md is left alone" {
  seed_context
  write_design_checker 0
  run_charter "$BASE_STUBS"'
source lib/boucle-ci/charter.sh
boucle_charter_bootstrap_run'
  assert_success
  assert_output --partial "charter: CONTEXT.md is present — nothing to bootstrap"
  run test -e "$TEST_TMP/created"
  assert_failure
}

@test "charter: a missing DESIGN.md opens one issue naming the required sections" {
  seed_context
  run_charter "$BASE_STUBS"'
source lib/boucle-ci/charter.sh
boucle_charter_bootstrap_run'
  assert_success
  [ "$(created_count)" -eq 1 ]
  run grep -q '^TITLE:docs: write the missing design charter (DESIGN.md)$' "$TEST_TMP/created"
  assert_success
  run tail -n 1 "$TEST_TMP/body.1"
  assert_output "<!-- boucle:charter v=1 doc=DESIGN.md -->"
  # What bin/check-design-charter actually enforces, and its starting point.
  run grep -q '## 2. Design tokens' "$TEST_TMP/body.1"
  assert_success
  run grep -q -- '--destructive' "$TEST_TMP/body.1"
  assert_success
  run grep -q '4.5:1' "$TEST_TMP/body.1"
  assert_success
  run grep -q '.jcode/DESIGN-template.md' "$TEST_TMP/body.1"
  assert_success
}

@test "charter: the assignee is BOUCLE_BOT_ID verbatim (it is forge-appropriate already)" {
  write_design_checker 0
  # BOUCLE_BOT_ID is the login on GitHub and the numeric id on GitLab
  # (bin/forge/common.sh), so the pass forwards it untouched — the same
  # convention the e2e follow-up uses.
  run env TMP="$TEST_TMP" BOUCLE_HOME="$CHARTER_HOME" BOUCLE_WORKSPACE="$WS" \
    BOUCLE_FORGE=github BOUCLE_BOT_ID=up-bot BOUCLE_CHARTER_BOOTSTRAP=true \
    bash -c "$BASE_STUBS"'
source lib/boucle-ci/charter.sh
boucle_charter_bootstrap_run'
  assert_success
  run cat "$TEST_TMP/assign"
  assert_output "1 up-bot"
}

# ── Detection: incomplete is not missing ───────────────────────────────

@test "charter: DESIGN.md present but incomplete is NOT a bootstrap case (exit 1)" {
  seed_context
  write_design_checker 1
  run_charter "$BASE_STUBS"'
source lib/boucle-ci/charter.sh
boucle_charter_bootstrap_run'
  assert_success
  assert_output --partial "charter: DESIGN.md is present but incomplete — left to the project"
  run test -e "$TEST_TMP/created"
  assert_failure
}

@test "charter: the real checker's exit codes are read as present/incomplete/missing" {
  # Pins the mapping against the engine's own detector, not a stub: exit 1 is
  # a consumer's partial charter (never generated over), exit 2 is missing.
  CHARTER_HOME="$PWD"
  seed_context
  printf '## 1. Product context\n\nA partial charter a human started.\n' > "$WS/DESIGN.md"
  run "$PWD/bin/check-design-charter" "$WS/DESIGN.md"
  [ "$status" -eq 1 ]
  run_charter "$BASE_STUBS"'
source lib/boucle-ci/charter.sh
boucle_charter_bootstrap_run'
  assert_success
  assert_output --partial "charter: DESIGN.md is present but incomplete"
  run test -e "$TEST_TMP/created"
  assert_failure

  rm -f "$WS/DESIGN.md"
  run "$PWD/bin/check-design-charter" "$WS/DESIGN.md"
  [ "$status" -eq 2 ]
  run_charter "$BASE_STUBS"'
source lib/boucle-ci/charter.sh
boucle_charter_bootstrap_run'
  assert_success
  [ "$(created_count)" -eq 1 ]
  run tail -n 1 "$TEST_TMP/body.1"
  assert_output "<!-- boucle:charter v=1 doc=DESIGN.md -->"
}

@test "charter: an unrecognised detector exit creates nothing and says why" {
  seed_context
  write_design_checker 3
  run_charter "$BASE_STUBS"'
source lib/boucle-ci/charter.sh
boucle_charter_bootstrap_run'
  assert_success
  assert_output --partial "[boucle] skip: charter (DESIGN.md) — bin/check-design-charter exited 3"
  run test -e "$TEST_TMP/created"
  assert_failure
}

@test "charter: a missing detector creates nothing (state cannot be read)" {
  seed_context
  rm -f "$ENGINE/bin/check-design-charter"
  run_charter "$BASE_STUBS"'
source lib/boucle-ci/charter.sh
boucle_charter_bootstrap_run'
  assert_success
  assert_output --partial "[boucle] skip: charter (DESIGN.md) — bin/check-design-charter is unavailable"
  run test -e "$TEST_TMP/created"
  assert_failure
}

# ── Dedup: the forge marker, in any state, fail-closed ─────────────────

@test "charter: an open issue carrying the marker is never re-offered" {
  write_design_checker 0
  run_charter '
forge_issue_list_all() { printf "%s\n" "[{\"iid\":11,\"description\":\"text\n\n<!-- boucle:charter v=1 doc=CONTEXT.md -->\"}]"; }
forge_issue_list_closed_recent() { printf "%s\n" "[]"; }
forge_issue_create() { echo "called" >> "$TMP/calls"; printf "1\n"; }
forge_issue_assign() { :; }
chain_to_role() { :; }
source lib/boucle-ci/charter.sh
boucle_charter_bootstrap_run'
  assert_success
  assert_output --partial "charter: CONTEXT.md already has bootstrap issue #11 — not re-offering"
  run test -e "$TEST_TMP/calls"
  assert_failure
}

@test "charter: a CLOSED issue carrying the marker is never re-offered" {
  write_design_checker 0
  run_charter '
forge_issue_list_all() { printf "%s\n" "[]"; }
forge_issue_list_closed_recent() { printf "%s\n" "[{\"iid\":12,\"description\":\"<!-- boucle:charter v=1 doc=CONTEXT.md -->\"}]"; }
forge_issue_create() { echo "called" >> "$TMP/calls"; printf "1\n"; }
forge_issue_assign() { :; }
chain_to_role() { :; }
source lib/boucle-ci/charter.sh
boucle_charter_bootstrap_run'
  assert_success
  assert_output --partial "charter: CONTEXT.md already has bootstrap issue #12"
  run test -e "$TEST_TMP/calls"
  assert_failure
}

@test "charter: ten further sweeps create no second issue" {
  seed_context
  # A stateful forge: what was created is what the listings answer, so the
  # dedup is exercised end to end against the body the pass actually wrote.
  run_charter '
forge_issue_create() {
  local n body
  n=$(( $(cat "$TMP/n" 2> /dev/null || echo 0) + 1 ))
  printf "%s" "$n" > "$TMP/n"
  body=$(printf "%s" "$2" | base64 -w 0)
  printf "%s\t%s\n" "$n" "$body" >> "$TMP/issues"
  printf "%s\n" "$n"
}
forge_issue_list_all() {
  local out="[]" iid body
  if [ -s "$TMP/issues" ]; then
    while IFS=$(printf "\t") read -r iid body; do
      [ -n "$iid" ] || continue
      body=$(printf "%s" "$body" | base64 -d 2> /dev/null)
      out=$(printf "%s" "$out" | jq -c --argjson iid "$iid" --arg body "$body" ". + [{iid: \$iid, description: \$body}]")
    done < "$TMP/issues"
  fi
  printf "%s\n" "$out"
}
forge_issue_list_closed_recent() { printf "%s\n" "[]"; }
forge_issue_assign() { :; }
chain_to_role() { :; }
source lib/boucle-ci/charter.sh
for i in 1 2 3 4 5 6 7 8 9 10; do boucle_charter_bootstrap_run; done'
  assert_success
  [ "$(grep -c 'created, labelled boucle:triage' <<< "$output")" -eq 1 ]
  run cat "$TEST_TMP/n"
  assert_output "1"
}

@test "charter: a failed lookup creates nothing and warns (fail closed)" {
  write_design_checker 0
  run_charter '
forge_issue_list_all() { printf "%s\n" "[]"; }
forge_issue_list_closed_recent() { printf "%s\n" "[]"; return 1; }
forge_issue_create() { echo "called" >> "$TMP/calls"; printf "1\n"; }
forge_issue_assign() { :; }
chain_to_role() { :; }
source lib/boucle-ci/charter.sh
boucle_charter_bootstrap_run'
  assert_success
  assert_output --partial "charter: WARN — could not look up an existing CONTEXT.md bootstrap issue"
  run test -e "$TEST_TMP/calls"
  assert_failure
}

@test "charter: a list helper that says why it could not answer fails the lookup closed" {
  write_design_checker 0
  run_charter '
forge_issue_list_all() { echo "[boucle] skip: issue list — glab exited 1; this list is empty this pass" >&2; printf "%s\n" "[]"; }
forge_issue_list_closed_recent() { printf "%s\n" "[]"; }
forge_issue_create() { echo "called" >> "$TMP/calls"; printf "1\n"; }
forge_issue_assign() { :; }
chain_to_role() { :; }
source lib/boucle-ci/charter.sh
boucle_charter_bootstrap_run'
  assert_success
  assert_output --partial "charter: WARN — could not look up an existing CONTEXT.md bootstrap issue"
  run test -e "$TEST_TMP/calls"
  assert_failure
}

@test "charter: a listing that did not answer with an array fails the lookup closed" {
  write_design_checker 0
  run_charter '
forge_issue_list_all() { printf "%s\n" "<html>rate limited</html>"; }
forge_issue_list_closed_recent() { printf "%s\n" "[]"; }
forge_issue_create() { echo "called" >> "$TMP/calls"; printf "1\n"; }
forge_issue_assign() { :; }
chain_to_role() { :; }
source lib/boucle-ci/charter.sh
boucle_charter_bootstrap_run'
  assert_success
  assert_output --partial "charter: WARN — could not look up an existing CONTEXT.md bootstrap issue"
  run test -e "$TEST_TMP/calls"
  assert_failure
}

@test "charter: a marker quoted inside prose, or for another doc, is not a match" {
  write_design_checker 2
  run_charter '
forge_issue_list_all() { printf "%s\n" "[{\"iid\":13,\"description\":\"see <!-- boucle:charter v=1 doc=CONTEXT.md --> inline\"},{\"iid\":14,\"description\":\"<!-- boucle:charter v=1 doc=DESIGN.md -->\"}]"; }
forge_issue_list_closed_recent() { printf "%s\n" "[]"; }
forge_issue_create() { printf "%s" "$(( $(cat "$TMP/n" 2> /dev/null || echo 0) + 1 ))" > "$TMP/n"; printf "1\n"; }
forge_issue_assign() { :; }
chain_to_role() { :; }
source lib/boucle-ci/charter.sh
boucle_charter_bootstrap_run'
  assert_success
  # CONTEXT.md is offered (inline marker and the DESIGN.md marker do not
  # count); DESIGN.md is not (its own marker exists on #14).
  assert_output --partial "charter: CONTEXT.md bootstrap issue #1 created"
  assert_output --partial "charter: DESIGN.md already has bootstrap issue #14"
  run cat "$TEST_TMP/n"
  assert_output "1"
}

@test "charter: a pull request carrying the marker is not an issue" {
  write_design_checker 0
  run_charter '
forge_issue_list_all() { printf "%s\n" "[{\"number\":21,\"pull_request\":{},\"body\":\"<!-- boucle:charter v=1 doc=CONTEXT.md -->\"}]"; }
forge_issue_list_closed_recent() { printf "%s\n" "[]"; }
forge_issue_create() { printf "1\n"; }
forge_issue_assign() { :; }
chain_to_role() { :; }
source lib/boucle-ci/charter.sh
boucle_charter_bootstrap_run'
  assert_success
  assert_output --partial "charter: CONTEXT.md bootstrap issue #1 created"
}

# ── Independence and fail-open ─────────────────────────────────────────

@test "charter: both docs missing create two independent issues, one per marker" {
  run_charter "$BASE_STUBS"'
source lib/boucle-ci/charter.sh
boucle_charter_bootstrap_run'
  assert_success
  [ "$(created_count)" -eq 2 ]
  run tail -n 1 "$TEST_TMP/body.1"
  assert_output "<!-- boucle:charter v=1 doc=CONTEXT.md -->"
  run tail -n 1 "$TEST_TMP/body.2"
  assert_output "<!-- boucle:charter v=1 doc=DESIGN.md -->"
  run cat "$TEST_TMP/chain"
  assert_output "$(printf '1|\n2|')"
}

@test "charter: one failed creation does not block the other doc" {
  run_charter '
forge_issue_list_all() { printf "%s\n" "[]"; }
forge_issue_list_closed_recent() { printf "%s\n" "[]"; }
forge_issue_create() {
  case "$1" in
    *CONTEXT.md*) printf "" ;;
    *) printf "7\n" ;;
  esac
}
forge_issue_assign() { :; }
chain_to_role() { printf "%s\n" "$1" >> "$TMP/chain"; }
source lib/boucle-ci/charter.sh
boucle_charter_bootstrap_run'
  assert_success
  assert_output --partial "charter: WARN — could not create the CONTEXT.md bootstrap issue"
  assert_output --partial "charter: DESIGN.md bootstrap issue #7 created"
  run cat "$TEST_TMP/chain"
  assert_output "7"
}

@test "charter: the pass returns 0 under set -euo pipefail when everything fails" {
  run_charter '
set -euo pipefail
forge_issue_list_all() { printf "%s\n" "[]"; }
forge_issue_list_closed_recent() { printf "%s\n" "[]"; return 1; }
forge_issue_create() { return 1; }
forge_issue_assign() { return 1; }
chain_to_role() { return 1; }
source lib/boucle-ci/charter.sh
boucle_charter_bootstrap_run
echo "rc=$?"'
  assert_success
  assert_output --partial "rc=0"
}

@test "charter: missing forge helpers skip the pass instead of creating blind" {
  run_charter '
source lib/boucle-ci/charter.sh
boucle_charter_bootstrap_run'
  assert_success
  assert_output --partial "charter: WARN — forge_issue_create is unavailable — skipping this pass"
}

@test "charter: no chaining available skips the pass (an un-chained issue is never worked)" {
  run_charter '
forge_issue_list_all() { printf "%s\n" "[]"; }
forge_issue_list_closed_recent() { printf "%s\n" "[]"; }
forge_issue_create() { echo "called" >> "$TMP/calls"; printf "1\n"; }
forge_issue_assign() { :; }
source lib/boucle-ci/charter.sh
boucle_charter_bootstrap_run'
  assert_success
  assert_output --partial "charter: WARN — chain_to_role is unavailable"
  run test -e "$TEST_TMP/calls"
  assert_failure
}

# ── Doctor hook ────────────────────────────────────────────────────────

@test "doctor: the charter pass is sourced and runs before the adaptive-cadence short-circuit" {
  run grep -q 'source "$BOUCLE_HOME/lib/boucle-ci/charter.sh"' lib/boucle-ci/doctor.sh
  assert_success
  run grep -q 'boucle_charter_bootstrap_run || true' lib/boucle-ci/doctor.sh
  assert_success
  entry=$(grep -n 'boucle_charter_bootstrap_run || true' lib/boucle-ci/doctor.sh | head -1 | cut -d: -f1)
  cadence=$(grep -n '# ── Adaptive cadence' lib/boucle-ci/doctor.sh | head -1 | cut -d: -f1)
  [ -n "$entry" ] && [ -n "$cadence" ] && [ "$entry" -lt "$cadence" ]
}

@test "doctor: the charter pass is called fail-open, not bare" {
  run grep -n 'boucle_charter_bootstrap_run' lib/boucle-ci/doctor.sh
  assert_success
  # No bare call: the pass may never abort the sweep.
  refute_line --regexp '^[0-9]+:  boucle_charter_bootstrap_run$'
}
