#!/usr/bin/env bats
# test/ops-apply.bats — ops-apply stage (#205): the agent-free rollout.
#
# The stage runs ansible-playbook directly, one host at a time, stops at the
# first failed host, and escalates with the merger's note-before-label
# contract. These tests stub ansible-playbook and git on PATH, and the forge
# layer in the test shell: no network, no host.
#
# The static section at the bottom reads the two CI files. It pins the trigger
# (`v*` tag), the no-fallback runner (`BOUCLE_OPS_RUNS_ON`), the tag guards on
# every pre-existing job, and the agent-free boundary of the ops job.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  REPO="$BATS_TEST_DIRNAME/.."
  TMP="$BATS_TEST_TMPDIR"
  mkdir -p "$TMP/bin" "$TMP/ws/ops"
  CALLS="$TMP/calls"
  GIT_CALLS="$TMP/git-calls"
  ENV_LOG="$TMP/env-log"
  CAPTURE="$TMP/forge"
  : > "$CALLS"
  : > "$GIT_CALLS"
  : > "$ENV_LOG"
  : > "$CAPTURE"

  write_stubs
  reset_env
  # shellcheck source=/dev/null
  source "$REPO/lib/boucle-ci/ops-common.sh"
  write_inventory
  printf '# pinned host keys\n' > "$BOUCLE_OPS_KNOWN_HOSTS"
  printf -- '- hosts: all\n  tasks: []\n' > "$BOUCLE_OPS_PLAYBOOK"
  write_stage
}

# ── Fixtures ────────────────────────────────────────────────────────────────

write_stubs() {
  cat > "$TMP/bin/ansible-playbook" << 'EOF'
#!/usr/bin/env bash
{
  printf 'CALL\n'
  printf '%s\n' "$@"
} >> "$OPS_CALLS"
printf 'ANSIBLE_REMOTE_USER=%s\n' "${ANSIBLE_REMOTE_USER:-}" >> "$OPS_ENV_LOG"

host=""
prev=""
for arg in "$@"; do
  [ "$prev" = "--limit" ] && host="$arg"
  prev="$arg"
done

if [ -n "${OPS_FAIL_HOST:-}" ] && [ "$host" = "$OPS_FAIL_HOST" ]; then
  printf 'TASK [%s] ***********************************************************\n' "${OPS_FAIL_TASK:-Apply configuration}"
  printf 'ok: [%s]\n' "$host"
  case "${OPS_FAIL_CAUSE:-generic}" in
    auth)
      printf 'fatal: [%s]: UNREACHABLE! => {"changed": false, "msg": "Failed to connect to the host via ssh: boucle-ops@%s: Permission denied (publickey).", "unreachable": true}\n' "$host" "$host"
      ;;
    hostkey)
      printf 'fatal: [%s]: UNREACHABLE! => {"changed": false, "msg": "Failed to connect to the host via ssh: @@@@ WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED! @@@@\\nHost key verification failed.", "unreachable": true}\n' "$host"
      ;;
    *)
      printf 'fatal: [%s]: FAILED! => {"changed": false, "msg": "stub failure"}\n' "$host"
      ;;
  esac
  exit 2
fi

printf 'TASK [%s] ***********************************************************\n' "${OPS_FAIL_TASK:-Apply configuration}"
printf 'ok: [%s]\n' "$host"
printf 'PLAY RECAP *********************************************************************\n'
printf '%s : ok=1 changed=1 unreachable=0 failed=0\n' "$host"
EOF
  chmod +x "$TMP/bin/ansible-playbook"

  cat > "$TMP/bin/git" << 'EOF'
#!/usr/bin/env bash
printf 'GIT:%s\n' "$*" >> "$OPS_GIT_CALLS"
case "$*" in
  "rev-parse HEAD")
    printf '%s\n' "${OPS_HEAD_SHA:-abc123}"
    ;;
  describe*--exact-match*HEAD*)
    [ -n "${OPS_TAG_AT_HEAD:-}" ] || exit 128
    printf '%s\n' "$OPS_TAG_AT_HEAD"
    ;;
  *)
    exit 0
    ;;
esac
EOF
  chmod +x "$TMP/bin/git"

  cat > "$TMP/bin/ssh-keyscan" << 'EOF'
#!/usr/bin/env bash
printf '%s ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITESTKEY\n' "${!#}"
EOF
  chmod +x "$TMP/bin/ssh-keyscan"

  cat > "$TMP/bin/ssh-keygen" << 'EOF'
#!/usr/bin/env bash
# The real tool reads the keyscan output on stdin; a deterministic line is
# enough for the stage's `awk '{print $2" "$4}'` fingerprint extraction.
printf '256 SHA256:testfingerprint host (ED25519)\n'
EOF
  chmod +x "$TMP/bin/ssh-keygen"
}

reset_env() {
  export BOUCLE_HOME="$REPO"
  export BOUCLE_FORGE="github"
  export BOUCLE_PROJECT_ID="example/fleet"
  export BOUCLE_PROJECT_PATH="example/fleet"
  export BOUCLE_DEFAULT_BRANCH="main"
  export BOUCLE_JOB_URL="https://forge.example/jobs/42"

  export BOUCLE_OPS_TARGET=""
  export BOUCLE_OPS_RUNS_ON="ops-runner"
  export BOUCLE_OPS_INVENTORY="$TMP/ws/ops/inventory.yml"
  export BOUCLE_OPS_KNOWN_HOSTS="$TMP/ws/ops/known_hosts"
  export BOUCLE_OPS_PLAYBOOK="$TMP/ws/ops/site.yml"
  # The rollout report artifact (#194) is written outside the checkout in tests.
  export BOUCLE_OPS_REPORT_PATH="$TMP/ops-rollout.md"
  export BOUCLE_OPS_SSH_KEY="test-key"
  export BOUCLE_OPS_SSH_TIMEOUT="5"
  export BOUCLE_OPS_APPLY_USER="boucle-ops"
  export BOUCLE_OPS_APPLY_PUBKEY=""
  export BOUCLE_OPS_SERIAL="1"
  export BOUCLE_RELEASE_TAG_PATTERN="v*"

  export CI_COMMIT_TAG=""
  export CI_COMMIT_BRANCH=""
  export CI_COMMIT_SHA=""
  export GITHUB_REF=""
  export GITHUB_REF_TYPE=""
  export GITHUB_REF_NAME=""
  export GITHUB_SHA=""

  export OPS_CALLS="$CALLS"
  export OPS_GIT_CALLS="$GIT_CALLS"
  export OPS_ENV_LOG="$ENV_LOG"
  export OPS_CAPTURE="$CAPTURE"
  export OPS_HEAD_SHA="abc123"
  export OPS_TAG_AT_HEAD=""
  export OPS_FAIL_HOST=""
  export OPS_FAIL_TASK="Apply configuration"
  export OPS_FAIL_CAUSE="generic"
  export OPS_CREATE_IID="77"
  export OPS_CREATE_FAIL=""
  export OPS_NOTE_RC="0"
  export OPS_LABEL_RC="0"
  # The release gate (#193) is a precondition of every production rollout:
  # the default fixture is a COMPLETE plan for the commit under test, so the
  # rollout tests grade the rollout. The gate's own outcomes (no plan,
  # incomplete plan, ops-skip) are tested explicitly below.
  export OPS_PLAN_JSON='{"version":1,"sha":"abc123","env":"production","status":"complete","changed_hosts":1,"incomplete_hosts":[],"issues":[],"hosts":[]}'
  export OPS_RELEASE_BODY=""
}

write_inventory() {
  local staging_hosts=("$@")
  {
    printf 'all:\n'
    printf '  children:\n'
    printf '    production:\n'
    printf '      hosts:\n'
    printf '        prod1.example.org:\n'
    printf '          ansible_user: custom-ops\n'
    printf '        prod2.example.org: {}\n'
    printf '        prod3.example.org:\n'
    printf '          ansible_user: custom-ops\n'
    printf '    staging:\n'
    if [ "${#staging_hosts[@]}" -eq 0 ]; then
      printf '      hosts: {}\n'
    else
      printf '      hosts:\n'
      local host
      for host in "${staging_hosts[@]}"; do
        printf '        %s: {}\n' "$host"
      done
    fi
  } > "$BOUCLE_OPS_INVENTORY"
}

write_empty_production() {
  cat > "$BOUCLE_OPS_INVENTORY" << 'YAML'
all:
  children:
    production:
      hosts: {}
    staging:
      hosts: {}
YAML
}

write_stage() {
  cat > "$TMP/stage.sh" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
# shellcheck source=/dev/null
source "$BOUCLE_HOME/lib/boucle-ci/ops-common.sh"
# shellcheck source=/dev/null
source "$BOUCLE_HOME/lib/boucle-ci/ops-plan.sh"
# shellcheck source=/dev/null
source "$BOUCLE_HOME/lib/boucle-ci/ops-safety.sh"
# shellcheck source=/dev/null
source "$BOUCLE_HOME/lib/boucle-ci/ops-apply.sh"

forge_issue_create() {
  printf 'CREATE\t%s\n' "$1" >> "$OPS_CAPTURE"
  printf 'CREATE-BODY\n%s\nCREATE-BODY-END\n' "$2" >> "$OPS_CAPTURE"
  if [ -n "${OPS_CREATE_FAIL:-}" ]; then
    return 0
  fi
  printf '%s\n' "${OPS_CREATE_IID:-77}"
}

forge_issue_note() {
  printf 'NOTE\t%s\n' "$1" >> "$OPS_CAPTURE"
  [ "${OPS_NOTE_RC:-0}" -eq 0 ]
}

set_boucle_label() {
  printf 'LABEL\t%s\t%s\t%s\n' "$1" "$2" "$3" >> "$OPS_CAPTURE"
  [ "${OPS_LABEL_RC:-0}" -eq 0 ]
}

# The plan store is a git branch (#193). Stub the READ so the gate's decision
# is driven by the fixture, not by a git stub's silence: OPS_PLAN_JSON empty
# means "no plan for this commit", which is a distinct, tested outcome.
ops_plan_store_get() {
  printf 'PLAN-GET\t%s\n' "$1" >> "$OPS_CAPTURE"
  [ -n "${OPS_PLAN_JSON:-}" ] || return 1
  printf '%s\n' "$OPS_PLAN_JSON"
}

forge_release_body() {
  printf 'RELEASE-BODY\t%s\n' "$1" >> "$OPS_CAPTURE"
  printf '%s\n' "${OPS_RELEASE_BODY:-}"
}

boucle_ci_ops_apply
EOF
  chmod +x "$TMP/stage.sh"
}

run_stage() {
  run env "PATH=$TMP/bin:$PATH" bash "$TMP/stage.sh"
}

# ── Call recording helpers ──────────────────────────────────────────────────

call_count() {
  awk '/^CALL$/{n++} END{print n+0}' "$CALLS"
}

call_args() {
  awk -v want="$1" '/^CALL$/{n++; next} n==want{print}' "$CALLS"
}

call_has() {
  call_args "$1" | grep -qxF -- "$2"
}

call_value() {
  awk -v want="$1" -v flag="$2" '
    /^CALL$/ { n++; prev = ""; next }
    n == want {
      if (prev == flag) { print; exit }
      prev = $0
    }
  ' "$CALLS"
}

call_limit() {
  call_value "$1" --limit
}

assert_call_has() {
  run call_has "$1" "$2"
  assert_success
}

assert_call_lacks() {
  run call_has "$1" "$2"
  assert_failure
}

assert_contains() {
  run grep -qF -- "$2" <<< "$1"
  assert_success
}

refute_contains() {
  run grep -qF -- "$2" <<< "$1"
  assert_failure
}

# ── Production rollout ──────────────────────────────────────────────────────

@test "release tag: production hosts only, at the tag commit, one process per host in order" {
  write_inventory stg1.example.org
  export BOUCLE_OPS_TARGET="production"
  export CI_COMMIT_TAG="v1.2.3"
  export CI_COMMIT_SHA="abc123"
  export OPS_HEAD_SHA="abc123"
  export OPS_TAG_AT_HEAD="v1.2.3"

  run_stage
  assert_success
  assert_output --partial "applied=3 hosts (production)"

  assert_equal "$(call_count)" "3"
  assert_equal "$(call_limit 1)" "prod1.example.org"
  assert_equal "$(call_limit 2)" "prod2.example.org"
  assert_equal "$(call_limit 3)" "prod3.example.org"

  # The checkout is proven to be the tag's commit, not merely "some tag".
  run grep -qxF 'GIT:rev-parse HEAD' "$GIT_CALLS"
  assert_success
  run grep -q '^GIT:describe .*--exact-match.*HEAD$' "$GIT_CALLS"
  assert_success

  # One host per process, no parallel forks, strict pinned host keys.
  assert_equal "$(call_value 1 --forks)" "1"
  assert_equal "$(call_value 2 --forks)" "1"
  assert_equal "$(call_value 3 --forks)" "1"
  assert_call_has 1 "$(ops_ssh_opts)"
  assert_equal "$(call_value 1 -i)" "$BOUCLE_OPS_INVENTORY"
  assert_equal "$(call_args 1 | tail -1)" "$BOUCLE_OPS_PLAYBOOK"

  # The inventory ansible_user wins; the identity default only fills the gap.
  assert_call_lacks 1 "-u"
  assert_call_has 2 "-u"
  assert_equal "$(call_value 2 -u)" "boucle-ops"
  assert_call_lacks 3 "-u"

  # Never a dry run or a diff against real hosts from this stage.
  run call_args 1
  refute_output --partial "--check"
  refute_output --partial "--diff"

  # The private key materialises only for the duration of the job.
  key_path="$(call_value 1 --private-key)"
  run test -n "$key_path"
  assert_success
  run test -e "$key_path"
  assert_failure

  # No staging host is reachable from a production roll.
  run grep -q 'stg1' "$CALLS"
  assert_failure
}

@test "release tag with GITHUB_REF instead of CI_COMMIT_TAG is accepted" {
  write_inventory
  export BOUCLE_OPS_TARGET="production"
  export GITHUB_REF="refs/tags/v2.0.0"
  export GITHUB_REF_TYPE="tag"
  export GITHUB_REF_NAME="v2.0.0"
  export GITHUB_SHA="abc123"
  export OPS_HEAD_SHA="abc123"
  export OPS_TAG_AT_HEAD="v2.0.0"

  run_stage
  assert_success
  assert_output --partial "applied=3 hosts (production)"
  assert_equal "$(call_count)" "3"
}

# ── Staging rollout ──────────────────────────────────────────────────────────

@test "default-branch push with a non-empty staging group: exactly the staging hosts" {
  write_inventory stg1.example.org stg2.example.org
  export BOUCLE_OPS_TARGET="staging"
  export CI_COMMIT_BRANCH="main"

  run_stage
  assert_success
  assert_output --partial "applied=2 hosts (staging)"

  assert_equal "$(call_count)" "2"
  assert_equal "$(call_limit 1)" "stg1.example.org"
  assert_equal "$(call_limit 2)" "stg2.example.org"
  assert_equal "$(call_value 1 -u)" "boucle-ops"
  assert_equal "$(call_value 2 -u)" "boucle-ops"

  run grep -q 'prod' "$CALLS"
  assert_failure
  # Staging does not prove a tag commit and does not need the git stub.
  run test -s "$GIT_CALLS"
  assert_failure
}

@test "default-branch push with an empty staging group: no host contacted, exit 0" {
  write_inventory
  export BOUCLE_OPS_TARGET="staging"
  export CI_COMMIT_BRANCH="main"
  # A deliberate no-op must not require the environment secret either.
  export BOUCLE_OPS_SSH_KEY=""

  run_stage
  assert_success
  assert_output --partial "staging group is empty"
  assert_output --partial "no host contacted"
  assert_equal "$(call_count)" "0"
  run test -s "$GIT_CALLS"
  assert_failure
}

@test "BOUCLE_OPS_SERIAL=0 runs one process for the group" {
  write_inventory stg1.example.org stg2.example.org
  export BOUCLE_OPS_TARGET="staging"
  export CI_COMMIT_BRANCH="main"
  export BOUCLE_OPS_SERIAL="0"

  run_stage
  assert_success
  assert_output --partial "applied=2 hosts (staging)"

  assert_equal "$(call_count)" "1"
  assert_equal "$(call_limit 1)" "staging"
  assert_call_lacks 1 "--forks"
  assert_call_has 1 "-i"
  run grep -qxF 'ANSIBLE_REMOTE_USER=boucle-ops' "$ENV_LOG"
  assert_success
}

# ── First failure stops the rollout ──────────────────────────────────────────

@test "host 2 of 3 fails: host 3 is never contacted, note first, then boucle:human" {
  write_inventory
  export BOUCLE_OPS_TARGET="production"
  export CI_COMMIT_TAG="v1.2.3"
  export CI_COMMIT_SHA="abc123"
  export OPS_HEAD_SHA="abc123"
  export OPS_TAG_AT_HEAD="v1.2.3"
  export OPS_FAIL_HOST="prod2.example.org"
  export OPS_FAIL_TASK="Reload service"

  run_stage
  assert_failure
  assert_output --partial "Reload service"
  assert_output --partial "prod2.example.org"

  # First-failure-stops: the third host is never contacted.
  assert_equal "$(call_count)" "2"
  assert_equal "$(call_limit 1)" "prod1.example.org"
  assert_equal "$(call_limit 2)" "prod2.example.org"
  run grep -q 'prod3.example.org' "$CALLS"
  assert_failure

  # The failure note names the task, the host, what was applied and what was
  # not, and the job URL.
  body="$(sed -n '/^CREATE-BODY$/,/^CREATE-BODY-END$/p' "$CAPTURE")"
  assert_contains "$body" 'Reload service'
  assert_contains "$body" 'prod2.example.org'
  assert_contains "$body" 'prod1.example.org'
  assert_contains "$body" 'prod3.example.org'
  assert_contains "$body" "$BOUCLE_JOB_URL"

  # Title names the host, the target and the ref.
  run grep -qF -- "$(printf 'CREATE\tops: rollout stopped on prod2.example.org (production, v1.2.3)')" "$CAPTURE"
  assert_success

  # Escalation order: create (the note) → note → label. Never a label first.
  create_line="$(grep -n $'^CREATE\t' "$CAPTURE" | head -1 | cut -d: -f1)"
  note_line="$(grep -n $'^NOTE\t' "$CAPTURE" | head -1 | cut -d: -f1)"
  label_line="$(grep -n $'^LABEL\t' "$CAPTURE" | head -1 | cut -d: -f1)"
  run test -n "$create_line"
  assert_success
  run test -n "$note_line"
  assert_success
  run test -n "$label_line"
  assert_success
  run test "$create_line" -lt "$note_line"
  assert_success
  run test "$note_line" -lt "$label_line"
  assert_success

  # Only the terminal human label: never boucle:triage, never a bot state.
  run grep -qF -- "$(printf 'LABEL\t77\tboucle:human\tboucle::status::human')" "$CAPTURE"
  assert_success
  run grep -qF 'boucle:triage' "$CAPTURE"
  assert_failure
}

@test "a failed failure note leaves the issue unlabelled and exits non-zero" {
  write_inventory
  export BOUCLE_OPS_TARGET="production"
  export CI_COMMIT_TAG="v1.2.3"
  export CI_COMMIT_SHA="abc123"
  export OPS_HEAD_SHA="abc123"
  export OPS_TAG_AT_HEAD="v1.2.3"
  export OPS_FAIL_HOST="prod1.example.org"
  export OPS_NOTE_RC="1"

  run_stage
  assert_failure
  assert_output --partial "NOT labelling"
  run grep -q $'^CREATE\t' "$CAPTURE"
  assert_success
  run grep -q $'^NOTE\t' "$CAPTURE"
  assert_success
  run grep -q $'^LABEL\t' "$CAPTURE"
  assert_failure
}

@test "a failed failure-issue creation leaves no note and no label" {
  write_inventory
  export BOUCLE_OPS_TARGET="production"
  export CI_COMMIT_TAG="v1.2.3"
  export CI_COMMIT_SHA="abc123"
  export OPS_HEAD_SHA="abc123"
  export OPS_TAG_AT_HEAD="v1.2.3"
  export OPS_FAIL_HOST="prod1.example.org"
  export OPS_CREATE_FAIL="1"

  run_stage
  assert_failure
  assert_output --partial "could not create the failure issue"
  run grep -q $'^NOTE\t' "$CAPTURE"
  assert_failure
  run grep -q $'^LABEL\t' "$CAPTURE"
  assert_failure
}

@test "an apply-identity auth failure names the host and carries the exact fix commands" {
  write_inventory
  export BOUCLE_OPS_TARGET="production"
  export CI_COMMIT_TAG="v1.2.3"
  export CI_COMMIT_SHA="abc123"
  export OPS_HEAD_SHA="abc123"
  export OPS_TAG_AT_HEAD="v1.2.3"
  export OPS_FAIL_HOST="prod2.example.org"
  export OPS_FAIL_CAUSE="auth"

  run_stage
  assert_failure
  body="$(sed -n '/^CREATE-BODY$/,/^CREATE-BODY-END$/p' "$CAPTURE")"
  assert_contains "$body" 'prod2.example.org'
  assert_contains "$body" 'sudo useradd --create-home --shell /bin/bash boucle-ops'
  assert_contains "$body" 'sudo install -d -m 700 -o boucle-ops -g boucle-ops /home/boucle-ops/.ssh'
  assert_contains "$body" "echo '<BOUCLE_OPS_APPLY_PUBKEY value>' | sudo tee -a /home/boucle-ops/.ssh/authorized_keys"
  assert_contains "$body" "echo 'boucle-ops ALL=(ALL:ALL) NOPASSWD:ALL' | sudo tee /etc/sudoers.d/boucle-ops && sudo chmod 440 /etc/sudoers.d/boucle-ops"
  # The variable is written by lane #203; until it exists in this job, point
  # the human at the command that prints it rather than inventing a key.
  assert_contains "$body" 'bin/setup --profile ops'
  # The escalation still happens: this is guidance, not a replacement.
  run grep -qF -- "$(printf 'LABEL\t77\tboucle:human\tboucle::status::human')" "$CAPTURE"
  assert_success
}

@test "an apply-identity auth failure installs the public key variable when it is set" {
  write_inventory
  export BOUCLE_OPS_TARGET="production"
  export CI_COMMIT_TAG="v1.2.3"
  export CI_COMMIT_SHA="abc123"
  export OPS_HEAD_SHA="abc123"
  export OPS_TAG_AT_HEAD="v1.2.3"
  export OPS_FAIL_HOST="prod2.example.org"
  export OPS_FAIL_CAUSE="auth"
  export BOUCLE_OPS_APPLY_PUBKEY='from="192.0.2.10",no-agent-forwarding ssh-ed25519 AAAATEST boucle-apply'

  run_stage
  assert_failure
  body="$(sed -n '/^CREATE-BODY$/,/^CREATE-BODY-END$/p' "$CAPTURE")"
  assert_contains "$body" 'from="192.0.2.10",no-agent-forwarding ssh-ed25519 AAAATEST boucle-apply'
  assert_contains "$body" '| sudo tee -a /home/boucle-ops/.ssh/authorized_keys'
  refute_contains "$body" "echo '<BOUCLE_OPS_APPLY_PUBKEY value>'"
}

@test "a host-key mismatch names the host, the presented fingerprint and the re-pin command" {
  write_inventory
  export BOUCLE_OPS_TARGET="production"
  export CI_COMMIT_TAG="v1.2.3"
  export CI_COMMIT_SHA="abc123"
  export OPS_HEAD_SHA="abc123"
  export OPS_TAG_AT_HEAD="v1.2.3"
  export OPS_FAIL_HOST="prod2.example.org"
  export OPS_FAIL_CAUSE="hostkey"

  run_stage
  assert_failure
  body="$(sed -n '/^CREATE-BODY$/,/^CREATE-BODY-END$/p' "$CAPTURE")"
  assert_contains "$body" 'prod2.example.org'
  assert_contains "$body" 'SHA256:testfingerprint'
  assert_contains "$body" 'bin/setup --profile ops --ops-accept-fingerprints'
  assert_contains "$body" 'compromise'
  # Never a weaker check.
  refute_contains "$body" 'StrictHostKeyChecking=no'
  assert_contains "$body" 'NEVER disable `StrictHostKeyChecking`'
}

# ── Refusals ───────────────────────────────────────────────────────────────

@test "a tag outside the configured release pattern refuses before any host is contacted" {
  write_inventory
  export BOUCLE_OPS_TARGET="production"
  export BOUCLE_RELEASE_TAG_PATTERN="release-*"
  export CI_COMMIT_TAG="v1.2.3"
  export CI_COMMIT_SHA="abc123"
  export OPS_HEAD_SHA="abc123"
  export OPS_TAG_AT_HEAD="v1.2.3"

  run_stage
  assert_failure
  assert_output --partial "does not match"
  assert_equal "$(call_count)" "0"
}

@test "a worker discard tag never applies, even under a broad pattern" {
  write_inventory
  export BOUCLE_OPS_TARGET="production"
  export BOUCLE_RELEASE_TAG_PATTERN="*"
  export CI_COMMIT_TAG="boucle/12/discarded-abc123"
  export CI_COMMIT_SHA="abc123"
  export OPS_HEAD_SHA="abc123"
  export OPS_TAG_AT_HEAD="boucle/12/discarded-abc123"

  run_stage
  assert_failure
  assert_equal "$(call_count)" "0"
  # A pattern broad enough to cover worker tags is refused outright.
  assert_output --partial "unsafe"
}

@test "a checkout that is not the pushed tag commit refuses before any host is contacted" {
  write_inventory
  export BOUCLE_OPS_TARGET="production"
  export CI_COMMIT_TAG="v1.2.3"
  export CI_COMMIT_SHA="abc123"
  export OPS_HEAD_SHA="def456"
  export OPS_TAG_AT_HEAD="v1.2.3"

  run_stage
  assert_failure
  assert_output --partial "HEAD"
  assert_equal "$(call_count)" "0"
}

@test "a HEAD carrying a different tag refuses before any host is contacted" {
  write_inventory
  export BOUCLE_OPS_TARGET="production"
  export CI_COMMIT_TAG="v1.2.3"
  export CI_COMMIT_SHA="abc123"
  export OPS_HEAD_SHA="abc123"
  export OPS_TAG_AT_HEAD="v9.9.9"

  run_stage
  assert_failure
  assert_output --partial "v1.2.3"
  assert_equal "$(call_count)" "0"
}

@test "an unknown target refuses" {
  export BOUCLE_OPS_TARGET="canary"
  run_stage
  assert_failure
  assert_output --partial "refusing"
  assert_equal "$(call_count)" "0"
}

@test "an empty production group refuses instead of silently deploying nothing" {
  write_empty_production
  export BOUCLE_OPS_TARGET="production"
  export CI_COMMIT_TAG="v1.2.3"
  export CI_COMMIT_SHA="abc123"
  export OPS_HEAD_SHA="abc123"
  export OPS_TAG_AT_HEAD="v1.2.3"

  run_stage
  assert_failure
  assert_output --partial "production group is empty"
  assert_equal "$(call_count)" "0"
}

@test "a job without BOUCLE_OPS_RUNS_ON refuses with a clear message" {
  write_inventory stg1.example.org
  export BOUCLE_OPS_TARGET="staging"
  export CI_COMMIT_BRANCH="main"
  export BOUCLE_OPS_RUNS_ON=""

  run_stage
  assert_failure
  assert_output --partial "BOUCLE_OPS_RUNS_ON"
  assert_equal "$(call_count)" "0"
}

@test "a job without its environment secret refuses before any host is contacted" {
  write_inventory stg1.example.org
  export BOUCLE_OPS_TARGET="staging"
  export CI_COMMIT_BRANCH="main"
  export BOUCLE_OPS_SSH_KEY=""

  run_stage
  assert_failure
  assert_output --partial "did not receive its environment secret"
  assert_equal "$(call_count)" "0"
}

@test "an unsupported BOUCLE_OPS_SERIAL refuses instead of inventing parallelism" {
  write_inventory stg1.example.org
  export BOUCLE_OPS_TARGET="staging"
  export CI_COMMIT_BRANCH="main"
  export BOUCLE_OPS_SERIAL="2"

  run_stage
  assert_failure
  assert_output --partial "BOUCLE_OPS_SERIAL"
  assert_equal "$(call_count)" "0"
}

# ── Static: GitHub workflow ─────────────────────────────────────────────────

need_yaml() {
  command -v python3 > /dev/null 2>&1 || skip "python3 not installed"
  python3 -c 'import yaml' 2> /dev/null || skip "PyYAML not installed"
}

@test "github: the push trigger carries the v* release tags" {
  need_yaml
  run python3 - << 'PY'
import sys
import yaml

doc = yaml.safe_load(open(".github/workflows/boucle.yml"))
on = doc.get("on", doc.get(True))
assert isinstance(on, dict), on
tags = on["push"].get("tags") or []
assert tags == ["v*"], tags
print("ok")
PY
  assert_success
  assert_output "ok"
}

@test "github: every pre-existing job is guarded against a tag push" {
  need_yaml
  run python3 - << 'PY'
import sys
import yaml

doc = yaml.safe_load(open(".github/workflows/boucle.yml"))
bad = []
for name, job in doc["jobs"].items():
    if name == "ops-apply":
        continue
    cond = str(job.get("if", ""))
    if "github.ref_type != 'tag'" not in cond:
        bad.append(name)
assert not bad, "jobs that can start on a tag push: %s" % ", ".join(sorted(bad))
# The three credential-holding ops jobs are the only ones that hold an ops
# environment (#191, #193); no agent job (triage, worker, reviewer, e2e, …)
# may ever declare one. ops-verify is deliberately absent: it verifies an
# unmerged MR and must stay credential-free (#192).
ops_env = sorted(
    name for name, job in doc["jobs"].items()
    if "ops-" in str(job.get("environment") or "")
)
assert ops_env == ["ops-apply", "ops-observe", "ops-plan", "ops-rollback"], "jobs with an ops environment: %s" % ", ".join(ops_env)
print("ok")
PY
  assert_success
  assert_output "ok"
}

@test "github: ops-apply is agent-free, tag/push gated and bound to the ops runner" {
  need_yaml
  run python3 - << 'PY'
import re
import sys
import yaml

doc = yaml.safe_load(open(".github/workflows/boucle.yml"))
job = doc["jobs"]["ops-apply"]

assert job["runs-on"] == "${{ vars.BOUCLE_OPS_RUNS_ON }}", job["runs-on"]
assert "ubuntu-latest" not in str(job["runs-on"])
assert job["concurrency"]["group"] == "boucle-apply", job["concurrency"]
assert job["concurrency"]["cancel-in-progress"] is False
cond = str(job["if"])
assert "vars.BOUCLE_PROFILE == 'ops'" in cond, cond
assert "github.ref_type == 'tag'" in cond, cond
assert "github.event.repository.default_branch" in cond, cond
assert "github.event_name == 'push'" in cond, cond

env_name = job["environment"]["name"]
assert "ops-apply-production" in env_name, env_name
assert "ops-apply-staging" in env_name, env_name

env = job["env"]
assert env["BOUCLE_OPS_SSH_KEY"] == "${{ secrets.BOUCLE_OPS_SSH_KEY }}", env
assert env["BOUCLE_OPS_TARGET"] == "${{ github.ref_type == 'tag' && 'production' || 'staging' }}", env
assert env["BOUCLE_OPS_RUNS_ON"] == "${{ vars.BOUCLE_OPS_RUNS_ON }}", env
for name in ("BOUCLE_OPS_INVENTORY", "BOUCLE_OPS_KNOWN_HOSTS", "BOUCLE_OPS_PLAYBOOK",
             "BOUCLE_OPS_SSH_TIMEOUT", "BOUCLE_OPS_APPLY_USER", "BOUCLE_OPS_SERIAL",
             "BOUCLE_RELEASE_TAG_PATTERN"):
    assert name in env, name

text = yaml.safe_dump(job)
assert "bin/jc" not in text and "jcode" not in text, text
assert "BOUCLE_SCHEDULES_ENABLED" not in text, text
secrets = set(re.findall(r"\$\{\{\s*secrets\.([A-Z0-9_]+)", text))
assert secrets == {"BOUCLE_OPS_SSH_KEY"}, secrets

steps = job["steps"]
checkout = next(s for s in steps if str(s.get("uses", "")).startswith("actions/checkout"))
assert checkout["with"]["fetch-depth"] == 0, checkout
assert checkout["with"]["fetch-tags"] is True, checkout
run = next(s for s in steps if "run" in s)["run"]
assert "boucle-ci" in run and "ops-apply" in run, run
print("ok")
PY
  assert_success
  assert_output "ok"
}

# ── Static: GitLab pipeline ────────────────────────────────────────────────

@test "gitlab: every pre-existing job has an explicit tag-pipeline guard" {
  need_yaml
  run python3 - << 'PY'
import yaml

ci = yaml.safe_load(open(".gitlab-ci.yml"))
config = {"stages", "variables", "default", "workflow", "include"}
bad = []
for name, job in ci.items():
    if name in config or name.startswith(".") or not isinstance(job, dict):
        continue
    if name == "ops-apply":
        continue
    rules = job.get("rules") or []
    if not any(r.get("when") == "never" and "CI_COMMIT_TAG" in str(r.get("if", "")) for r in rules):
        bad.append(name)
assert not bad, "jobs that can start on a tag pipeline: %s" % ", ".join(sorted(bad))
print("ok")
PY
  assert_success
  assert_output "ok"
}

@test "gitlab: ops-apply is a DAG root on the ops runner with the two targets" {
  need_yaml
  run python3 - << 'PY'
import yaml

ci = yaml.safe_load(open(".gitlab-ci.yml"))
job = ci["ops-apply"]

assert job["stage"] == "deploy", job["stage"]
assert job["needs"] == [], job["needs"]
assert job["tags"] == ["$BOUCLE_OPS_RUNS_ON"], job["tags"]
assert job["resource_group"] == "boucle-apply", job["resource_group"]
assert str(job["environment"]["name"]) == "ops-apply-$BOUCLE_OPS_TARGET", job["environment"]
assert job["variables"]["GIT_DEPTH"] == "0", job["variables"]
assert "BOUCLE_OPS_SSH_KEY" not in job.get("variables", {})

rules = job["rules"]
tags = [r for r in rules if "CI_COMMIT_TAG" in str(r.get("if", ""))]
assert any(r.get("variables", {}).get("BOUCLE_OPS_TARGET") == "production" for r in tags), rules
push = [r for r in rules if "CI_COMMIT_BRANCH" in str(r.get("if", ""))]
assert any(r.get("variables", {}).get("BOUCLE_OPS_TARGET") == "staging" for r in push), rules
assert not any("BOUCLE_SCHEDULES_ENABLED" in str(r) for r in rules)

script = "\n".join(job["script"])
assert "boucle-ci ops-apply" in script, script
text = yaml.safe_dump(job)
assert "bin/jc" not in text and "jcode" not in text, text
print("ok")
PY
  assert_success
  assert_output "ok"
}

@test "gitlab: the ops job is the only job with an ops environment" {
  need_yaml
  run python3 - << 'PY'
import yaml

ci = yaml.safe_load(open(".gitlab-ci.yml"))
bad = []
for name, job in ci.items():
    if not isinstance(job, dict) or name in {"stages", "variables", "default", "workflow", "include"}:
        continue
    env = job.get("environment")
    if env is not None and "ops-" in str(env) and name not in {"ops-apply", "ops-observe", "ops-plan", "ops-rollback"}:
        bad.append(name)
assert not bad, "agent jobs declaring an ops environment: %s" % ", ".join(sorted(bad))
ops_env = sorted(
    name for name, job in ci.items()
    if isinstance(job, dict) and "ops-" in str(job.get("environment") or "")
)
assert ops_env == ["ops-apply", "ops-observe", "ops-plan", "ops-rollback"], "jobs with an ops environment: %s" % ", ".join(ops_env)
print("ok")
PY
  assert_success
  assert_output "ok"
}

# ── Static: docs package ───────────────────────────────────────────────────

@test "docs: the weekly fleet audit template ships disabled" {
  run python3 - << 'PY'
import re

text = open("docs/schedules-example.md").read()
blocks = re.findall(r"```markdown\n(.*?)```", text, re.S)
matches = [b for b in blocks if 'title: "audit: fleet patch status"' in b]
assert len(matches) == 1, "weekly fleet audit template missing or duplicated"
block = matches[0]
assert 'cron: "0 6 * * 1"' in block, block
assert "enabled: false" in block, block
assert "BOUCLE_SCHEDULES_ENABLED" in text
print("ok")
PY
  assert_success
  assert_output "ok"
}

@test "docs: Recipe 2 stays offline and the ops section states the credential boundary" {
  run grep -q 'ansible-playbook --syntax-check playbook.yml' LOOP.md
  assert_success
  run grep -qF -- '--check --diff' LOOP.md
  assert_success
  run grep -qF 'no host credential is reachable by a boucle agent' LOOP.md
  assert_success
  run grep -q '^### Apply on release: `ops-apply` (#205)' LOOP.md
  assert_success
  # The GitLab BOUCLE_BUILD_CMD example must not teach remote check/diff.
  run grep -q 'ansible check:.*--check --diff' .gitlab-ci.yml
  assert_failure
  run grep -q 'ansible syntax:.*--syntax-check' .gitlab-ci.yml
  assert_success
}
