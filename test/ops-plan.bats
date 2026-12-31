#!/usr/bin/env bats
# test/ops-plan.bats — plan on merge, apply on release (#193).
#
# Pins the contract: the plan is a real-host dry-run that CHANGES NOTHING
# (`--check --diff`, no host ever applied), an unreachable host is recorded as
# data and marks the plan incomplete, the release gate refuses a commit no
# plan describes, an incomplete plan is refused unless the release
# description names every unplanned host, and the rollout's canary waves are
# an ORDER whose smoke checks decide whether the next wave is contacted.
#
# The static section reads the two CI files: ops-plan is on the ops runner,
# never on a tag, and its own lane.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  REPO="$BATS_TEST_DIRNAME/.."
  TMP="$BATS_TEST_TMPDIR"
  mkdir -p "$TMP/bin" "$TMP/ws" "$TMP/out"
  CALLS="$TMP/calls"
  CAPTURE="$TMP/forge"
  : > "$CALLS"
  : > "$CAPTURE"

  # shellcheck disable=SC1091
  source "$REPO/lib/boucle-ci/ops-common.sh"
  # shellcheck disable=SC1091
  source "$REPO/lib/boucle-ci/ops-plan.sh"
  # shellcheck disable=SC1091
  source "$REPO/lib/boucle-ci/ops-apply.sh"

  reset_env
  write_inventory
  write_stubs
  export PATH="$TMP/bin:$PATH"
}

reset_env() {
  export BOUCLE_HOME="$REPO"
  export BOUCLE_JOB_URL="https://forge.example/jobs/42"
  export BOUCLE_OPS_INVENTORY="$TMP/ws/inventory.yml"
  export BOUCLE_OPS_KNOWN_HOSTS="$TMP/ws/known_hosts"
  export BOUCLE_OPS_PLAYBOOK="$TMP/ws/site.yml"
  export BOUCLE_OPS_APPLY_USER="boucle-ops"
  export BOUCLE_OPS_SSH_TIMEOUT="5"
  export BOUCLE_RELEASE_TAG_PATTERN="v*"
  export BOUCLE_OPS_PLAN_DIFF_LINES="400"
  export OPS_KEY_FILE="$TMP/key"
  export OPS_KEY_DIR="$TMP/out"
  : > "$TMP/key"
  printf '# pinned\n' > "$BOUCLE_OPS_KNOWN_HOSTS"
  printf -- '- hosts: all\n  tasks: []\n' > "$BOUCLE_OPS_PLAYBOOK"

  export OPS_CALLS="$CALLS"
  export OPS_CAPTURE="$CAPTURE"
  export OPS_PLAN_CHANGED="1"
  export OPS_UNREACHABLE_HOST=""
  export OPS_FAILED_HOST=""
  export OPS_HOSTKEY_HOST=""
  export OPS_TAGS="v1.0.0"
  export OPS_LOG_SUBJECTS=""
  export OPS_SMOKE_FAIL_HOST=""
}

write_inventory() {
  cat > "$BOUCLE_OPS_INVENTORY" << 'YAML'
all:
  children:
    production:
      hosts:
        prod1.example.org:
          ops_wave: 1
          ops_smoke: ["systemctl is-active app"]
        prod2.example.org:
          ops_wave: 2
          ops_smoke: ["systemctl is-active app"]
        prod3.example.org:
          ops_wave: 2
    staging:
      hosts: {}
YAML
}

write_stubs() {
  # ansible-playbook in CHECK mode: records its argv, then prints a PLAY
  # RECAP the stage parses. A test that sees `--check` missing is the test
  # that catches a plan which would have applied something.
  cat > "$TMP/bin/ansible-playbook" << 'SH'
#!/usr/bin/env bash
{
  printf 'CALL\n'
  printf '%s\n' "$@"
} >> "$OPS_CALLS"

host=""
prev=""
for arg in "$@"; do
  [ "$prev" = "--limit" ] && host="$arg"
  prev="$arg"
done

if [ -n "${OPS_HOSTKEY_HOST:-}" ] && [ "$host" = "$OPS_HOSTKEY_HOST" ]; then
  printf 'fatal: [%s]: UNREACHABLE! => {"msg": "Host key verification failed."}\n' "$host"
  printf 'PLAY RECAP *****\n'
  printf '%s : ok=0 changed=0 unreachable=1 failed=0\n' "$host"
  exit 4
fi
if [ -n "${OPS_UNREACHABLE_HOST:-}" ] && [ "$host" = "$OPS_UNREACHABLE_HOST" ]; then
  printf 'fatal: [%s]: UNREACHABLE! => {"msg": "timed out"}\n' "$host"
  printf 'PLAY RECAP *****\n'
  printf '%s : ok=0 changed=0 unreachable=1 failed=0\n' "$host"
  exit 4
fi
if [ -n "${OPS_FAILED_HOST:-}" ] && [ "$host" = "$OPS_FAILED_HOST" ]; then
  printf 'TASK [Apply configuration] *****\n'
  printf 'fatal: [%s]: FAILED! => {"msg": "boom"}\n' "$host"
  printf 'PLAY RECAP *****\n'
  printf '%s : ok=1 changed=0 unreachable=0 failed=1\n' "$host"
  exit 2
fi

printf 'TASK [Apply configuration] *****\n'
printf -- '--- before: /etc/app.conf\n'
printf -- '+++ after: /etc/app.conf\n'
printf 'changed: [%s]\n' "$host"
printf 'PLAY RECAP *****\n'
printf '%s : ok=2 changed=%s unreachable=0 failed=0\n' "$host" "${OPS_PLAN_CHANGED:-1}"
SH
  chmod +x "$TMP/bin/ansible-playbook"

  cat > "$TMP/bin/git" << 'SH'
#!/usr/bin/env bash
case "$*" in
  "rev-parse HEAD") printf '%s\n' "${OPS_HEAD_SHA:-deadbeef}" ;;
  tag\ --merged*) printf '%s\n' ${OPS_TAGS:-} ;;
  log\ *) printf '%s\n' "${OPS_LOG_SUBJECTS:-}" ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$TMP/bin/git"

  # The canary waves smoke over SSH; a URL check would reach the network.
  cat > "$TMP/bin/ssh" << 'SH'
#!/usr/bin/env bash
host="${*: -2:1}"
for arg in "$@"; do
  case "$arg" in *@*) host="${arg#*@}" ;; esac
done
if [ -n "${OPS_SMOKE_FAIL_HOST:-}" ] && [ "$host" = "$OPS_SMOKE_FAIL_HOST" ]; then
  echo "smoke command failed" >&2
  exit 1
fi
exit 0
SH
  chmod +x "$TMP/bin/ssh"
}

# ── Syntax ──────────────────────────────────────────────────────────────────

@test "lib/boucle-ci/ops-plan.sh parses without syntax error" {
  run bash -n "$REPO/lib/boucle-ci/ops-plan.sh"
  assert_success
}

# ── The dry-run changes nothing ─────────────────────────────────────────────

@test "every plan invocation passes --check --diff: a plan can never apply" {
  run ops_plan_generate production abc123 "$TMP/out"
  assert_success
  run grep -cx -- '--check' "$CALLS"
  assert_success
  assert_output "3"
  run grep -cx -- '--diff' "$CALLS"
  assert_output "3"
}

@test "the plan runs one process per production host, staging untouched" {
  run ops_plan_generate production abc123 "$TMP/out"
  assert_success
  run awk '/^CALL$/{n++} END{print n+0}' "$CALLS"
  assert_output "3"
  run grep -c 'prod' "$CALLS"
  assert_success
}

@test "a host without an inventory ansible_user gets the apply identity" {
  run ops_plan_generate production abc123 "$TMP/out"
  assert_success
  run grep -cx -- '-u' "$CALLS"
  assert_output "3"
}

# ── Plan contents ───────────────────────────────────────────────────────────

@test "a complete plan records every host as ok and is status=complete" {
  ops_plan_generate production abc123 "$TMP/out"
  run jq -r '.status' "$TMP/out/ops-plan.json"
  assert_output "complete"
  run jq -r '.hosts | length' "$TMP/out/ops-plan.json"
  assert_output "3"
  run jq -r '.changed_hosts' "$TMP/out/ops-plan.json"
  assert_output "3"
  run jq -r '.sha' "$TMP/out/ops-plan.json"
  assert_output "abc123"
}

@test "a plan with zero changed tasks everywhere reports zero changed hosts" {
  export OPS_PLAN_CHANGED="0"
  ops_plan_generate production abc123 "$TMP/out"
  run jq -r '.changed_hosts' "$TMP/out/ops-plan.json"
  assert_output "0"
  run jq -r '.status' "$TMP/out/ops-plan.json"
  assert_output "complete"
}

@test "an unreachable host is DATA: the other hosts are still planned" {
  export OPS_UNREACHABLE_HOST="prod2.example.org"
  run ops_plan_generate production abc123 "$TMP/out"
  assert_success
  run jq -r '.status' "$TMP/out/ops-plan.json"
  assert_output "incomplete"
  run jq -r '.incomplete_hosts | join(",")' "$TMP/out/ops-plan.json"
  assert_output "prod2.example.org"
  # The hosts after the unreachable one were still planned: a plan is not a
  # rollout, so one dead host must not blind the human to the rest.
  run jq -r '[.hosts[] | select(.status == "ok")] | length' "$TMP/out/ops-plan.json"
  assert_output "2"
}

@test "a host-key mismatch is recorded as such, never as a plain unreachable" {
  export OPS_HOSTKEY_HOST="prod1.example.org"
  ops_plan_generate production abc123 "$TMP/out"
  run jq -r '.hosts[] | select(.host == "prod1.example.org") | .status' "$TMP/out/ops-plan.json"
  assert_output "host_key_mismatch"
}

@test "a task failure in check mode marks the host failed and the plan incomplete" {
  export OPS_FAILED_HOST="prod3.example.org"
  ops_plan_generate production abc123 "$TMP/out"
  run jq -r '.hosts[] | select(.host == "prod3.example.org") | .status' "$TMP/out/ops-plan.json"
  assert_output "failed"
  run jq -r '.status' "$TMP/out/ops-plan.json"
  assert_output "incomplete"
}

@test "an empty group produces no plan instead of an empty one" {
  run ops_plan_generate staging abc123 "$TMP/out"
  assert_failure
  assert_output --partial "is empty"
}

# ── Release window ──────────────────────────────────────────────────────────

@test "ops_plan_last_release_tag picks the newest tag matching the pattern" {
  export OPS_TAGS="v2.0.0 v1.0.0"
  run ops_plan_last_release_tag
  assert_success
  assert_output "v2.0.0"
}

@test "ops_plan_last_release_tag ignores a worker discarded tag" {
  export OPS_TAGS="boucle/12/discarded-abc123 v1.0.0"
  run ops_plan_last_release_tag
  assert_output "v1.0.0"
}

@test "ops_plan_last_release_tag answers nothing when the fleet was never released" {
  export OPS_TAGS=""
  run ops_plan_last_release_tag
  assert_success
  assert_output ""
}

@test "ops_plan_issues_since collects the issue iids of the release window" {
  export OPS_LOG_SUBJECTS="feat: a thing (#41)
fix: another (#42)
chore: same issue again (#41)"
  run ops_plan_issues_since v1.0.0
  assert_success
  assert_line --index 0 "41"
  assert_line --index 1 "42"
  run ops_plan_issues_since v1.0.0
  assert_equal "${#lines[@]}" "2"
}

# ── The note ────────────────────────────────────────────────────────────────

@test "the plan note is SHA-anchored, names the environment and says nothing changed" {
  export OPS_LOG_SUBJECTS="feat: a thing (#41)"
  ops_plan_generate production abc123def456 "$TMP/out"
  run ops_plan_note_body "$TMP/out/ops-plan.json" "$TMP/out/ops-plan.diff"
  assert_success
  assert_output --partial "<!-- boucle:plan v=1 sha=abc123def456 env=production -->"
  assert_output --partial "Nothing was changed."
  assert_output --partial "would change 3 of 3 host(s)"
  assert_output --partial "#41"
}

@test "an incomplete plan note prints the exact ops-skip line for each unplanned host" {
  export OPS_UNREACHABLE_HOST="prod2.example.org"
  ops_plan_generate production abc123 "$TMP/out"
  run ops_plan_note_body "$TMP/out/ops-plan.json" "$TMP/out/ops-plan.diff"
  assert_success
  assert_output --partial "Incomplete plan"
  assert_output --partial "ops-skip: prod2.example.org"
}

@test "the note carries the collapsed diff, bounded by BOUCLE_OPS_PLAN_DIFF_LINES" {
  export BOUCLE_OPS_PLAN_DIFF_LINES="2"
  ops_plan_generate production abc123 "$TMP/out"
  run ops_plan_note_body "$TMP/out/ops-plan.json" "$TMP/out/ops-plan.diff"
  assert_success
  assert_output --partial "<details>"
  assert_output --partial "first 2 lines"
}

@test "ops_plan_post_note updates the existing plan note instead of posting a second" {
  forge_issue_notes() {
    printf '[{"id": 9, "body": "<!-- boucle:plan v=1 sha=old env=production -->"}]'
  }
  forge_issue_note_update() { printf 'UPDATE\t%s\t%s\n' "$1" "$2" >> "$OPS_CAPTURE"; }
  forge_issue_note() { printf 'NOTE\t%s\n' "$1" >> "$OPS_CAPTURE"; }
  run ops_plan_post_note 41 "body"
  assert_success
  run grep -c '^UPDATE' "$CAPTURE"
  assert_output "1"
  run grep -c '^NOTE' "$CAPTURE"
  assert_output "0"
}

@test "ops_plan_post_note posts a first note when the issue has none" {
  forge_issue_notes() { printf '[]'; }
  forge_issue_note_update() { printf 'UPDATE\t%s\n' "$1" >> "$OPS_CAPTURE"; }
  forge_issue_note() { printf 'NOTE\t%s\n' "$1" >> "$OPS_CAPTURE"; }
  run ops_plan_post_note 41 "body"
  assert_success
  run grep -c '^NOTE' "$CAPTURE"
  assert_output "1"
}

# ── The board line ──────────────────────────────────────────────────────────

@test "boucle_board_ops_plan_line prints the stored summary, never a computed one" {
  # shellcheck disable=SC1091
  source "$REPO/lib/boucle.sh" 2> /dev/null || true
  run boucle_board_ops_plan_line "abc123def456|2|5|complete|3"
  assert_success
  assert_output --partial "would change 2 of 5 host(s)"
  assert_output --partial "3 issues"
}

@test "boucle_board_ops_plan_line warns on an incomplete plan" {
  # shellcheck disable=SC1091
  source "$REPO/lib/boucle.sh" 2> /dev/null || true
  run boucle_board_ops_plan_line "abc123|1|5|incomplete|1"
  assert_success
  assert_output --partial "incomplete plan"
}

@test "boucle_board_ops_plan_line prints nothing for an absent or malformed summary" {
  # shellcheck disable=SC1091
  source "$REPO/lib/boucle.sh" 2> /dev/null || true
  run boucle_board_ops_plan_line ""
  assert_success
  assert_output ""
  run boucle_board_ops_plan_line "not-a-sha|x|y|complete|0"
  assert_success
  assert_output ""
  # A plan over zero hosts is not a fleet: never render "0 of 0".
  run boucle_board_ops_plan_line "abc123|0|0|complete|0"
  assert_success
  assert_output ""
}

# ── The release gate ────────────────────────────────────────────────────────

@test "a release on a commit with no plan is REFUSED and the plan is produced" {
  ops_plan_store_get() { return 1; }
  ops_plan_publish_plan() { printf 'PUBLISH\t%s\n' "$1" >> "$OPS_CAPTURE"; }
  run ops_plan_gate abc123 v1.2.3 production
  assert_failure
  assert_output --partial "no plan for abc123"
  assert_output --partial "REFUSED"
  run grep -c '^PUBLISH' "$CAPTURE"
  assert_output "1"
}

@test "a release on a commit with a complete plan proceeds" {
  ops_plan_store_get() {
    printf '{"status":"complete","incomplete_hosts":[]}'
  }
  run ops_plan_gate abc123 v1.2.3 production
  assert_success
  assert_output --partial "is complete — proceeding"
}

@test "an incomplete plan is REFUSED when the release description grants no skip" {
  ops_plan_store_get() {
    printf '{"status":"incomplete","incomplete_hosts":["prod2.example.org"]}'
  }
  forge_release_body() { printf ''; }
  run ops_plan_gate abc123 v1.2.3 production
  assert_failure
  assert_output --partial "prod2.example.org has no plan"
  assert_output --partial "ops-skip: prod2.example.org"
}

@test "an incomplete plan proceeds when the release description names every unplanned host" {
  ops_plan_store_get() {
    printf '{"status":"incomplete","incomplete_hosts":["prod2.example.org"]}'
  }
  forge_release_body() { printf 'Release notes\n\nops-skip: prod2.example.org\n'; }
  run ops_plan_gate abc123 v1.2.3 production
  assert_success
  assert_output --partial "accepted by the release description"
}

@test "a partial ops-skip list still refuses: every unplanned host must be named" {
  ops_plan_store_get() {
    printf '{"status":"incomplete","incomplete_hosts":["prod2.example.org","prod3.example.org"]}'
  }
  forge_release_body() { printf 'ops-skip: prod2.example.org\n'; }
  run ops_plan_gate abc123 v1.2.3 production
  assert_failure
  assert_output --partial "prod3.example.org has no plan"
}

@test "ops_plan_release_skips reads one host per ops-skip line and ignores prose" {
  forge_release_body() {
    printf 'We are shipping X.\n\nops-skip: prod2.example.org\nops-skip:   prod3.example.org\nnot an ops-skip line\n'
  }
  run ops_plan_release_skips v1.2.3
  assert_success
  assert_line --index 0 "prod2.example.org"
  assert_line --index 1 "prod3.example.org"
  assert_equal "${#lines[@]}" "2"
}

# ── Canary waves (rollout order) ────────────────────────────────────────────

@test "ops_apply_host_wave reads the inventory ops_wave and defaults to 1" {
  run ops_apply_host_wave prod2.example.org
  assert_output "2"
  run ops_apply_host_wave unknown.example.org
  assert_output "1"
}

@test "ops_apply_wave_order sorts by wave and keeps inventory order inside a wave" {
  run ops_apply_wave_order prod3.example.org prod2.example.org prod1.example.org
  assert_line --index 0 "prod1.example.org"
  # Both are wave 2: the order they were given is preserved (stable sort).
  assert_line --index 1 "prod3.example.org"
  assert_line --index 2 "prod2.example.org"
}

@test "a smoke failure body says the host WAS changed and names changed vs untouched" {
  run ops_apply_smoke_body prod1.example.org 1 production v1.2.3 "prod1.example.org" "prod2.example.org, prod3.example.org"
  assert_success
  assert_output --partial "This host was changed."
  assert_output --partial "| Hosts changed | prod1.example.org |"
  assert_output --partial "| Hosts left untouched | prod2.example.org, prod3.example.org |"
  assert_output --partial "wave 1"
}

# ── Static: the CI job definitions (#193) ──────────────────────────────────

need_yaml() {
  python3 -c 'import yaml' 2> /dev/null || skip "PyYAML not available"
}

@test "gitlab: ops-plan runs on the ops runner, never on a tag, in its own lane" {
  need_yaml
  run python3 - << 'PY'
import yaml

ci = yaml.safe_load(open(".gitlab-ci.yml"))
job = ci["ops-plan"]

assert job["tags"] == ["$BOUCLE_OPS_RUNS_ON"], job["tags"]
assert job["resource_group"] == "boucle-ops-plan", job["resource_group"]
assert job["needs"] == [], job["needs"]
assert job["variables"]["GIT_DEPTH"] == "0", job["variables"]

rules = job["rules"]
# First-match-wins: a tag pipeline must be excluded BEFORE any other rule,
# or a release would plan instead of letting the gate decide.
assert "CI_COMMIT_TAG" in str(rules[0].get("if", "")), rules[0]
assert rules[0].get("when") == "never", rules[0]
assert rules[-1] == {"when": "never"}, rules[-1]
assert any("CI_DEFAULT_BRANCH" in str(r.get("if", "")) for r in rules), rules

script = "\n".join(job["script"])
assert "boucle-ci ops-plan" in script, script
text = yaml.safe_dump(job)
assert "bin/jc" not in text and "jcode" not in text, text
print("ok")
PY
  assert_success
  assert_output "ok"
}

@test "github: ops-plan is agent-free, default-branch only and bound to the ops runner" {
  need_yaml
  run python3 - << 'PY'
import yaml

doc = yaml.safe_load(open(".github/workflows/boucle.yml"))
job = doc["jobs"]["ops-plan"]

cond = str(job["if"])
assert "github.ref_type != 'tag'" in cond, cond
assert "default_branch" in cond, cond
assert "vars.BOUCLE_PROFILE == 'ops'" in cond, cond
assert job["concurrency"]["group"] == "boucle-ops-plan", job["concurrency"]
assert "needs" not in job, job.get("needs")

text = yaml.safe_dump(job)
assert "bin/jc" not in text and "jcode" not in text, text
assert "boucle-ci\" ops-plan" in text or "boucle-ci ops-plan" in text, text
print("ok")
PY
  assert_success
  assert_output "ok"
}

@test "docs: ARCHITECTURE.md shows plan-on-merge and apply-on-release" {
  run grep -c 'ops-plan' "$REPO/ARCHITECTURE.md"
  assert_success
  run grep -q 'ops-plan' "$REPO/LOOP.md"
  assert_success
}
