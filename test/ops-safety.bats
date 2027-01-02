#!/usr/bin/env bats
# test/ops-safety.bats — the rollout's safety net (#194).
#
# Pins the contract: a `critical` host is never applied without its own
# approval line, never changed without a usable snapshot, every change is
# preceded by a digest record, and a rollback NEVER runs without a human 👍 —
# re-verified by the job that holds the credential, never by the poll that
# triggered it.
#
# The static section reads both CI files: ops-rollback is a deploy-stage job
# on the ops runner, trigger-only, and never a tag job.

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
  source "$REPO/lib/boucle-ci/ops-safety.sh"
  # shellcheck disable=SC1091
  source "$REPO/lib/boucle-ci/ops-apply.sh"

  export BOUCLE_HOME="$REPO"
  export BOUCLE_JOB_URL="https://forge.example/jobs/42"
  export BOUCLE_OPS_INVENTORY="$TMP/ws/inventory.yml"
  export BOUCLE_OPS_KNOWN_HOSTS="$TMP/ws/known_hosts"
  export BOUCLE_OPS_PLAYBOOK="$TMP/ws/site.yml"
  export BOUCLE_OPS_RUNS_ON="ops-runner"
  export BOUCLE_OPS_APPLY_USER="boucle-ops"
  export BOUCLE_OPS_SSH_KEY="test-key"
  export BOUCLE_OPS_SSH_TIMEOUT="5"
  export BOUCLE_RELEASE_TAG_PATTERN="v*"
  export BOUCLE_OPS_REPORT_PATH="$TMP/ops-rollout.md"
  export BOUCLE_BOT_USERNAME="up-bot"
  export OPS_KEY_FILE="$TMP/key"
  export OPS_KEY_DIR="$TMP/out"
  : > "$OPS_KEY_FILE"
  printf '# pinned\n' > "$BOUCLE_OPS_KNOWN_HOSTS"
  printf -- '- hosts: all\n  tasks: []\n' > "$BOUCLE_OPS_PLAYBOOK"
  export OPS_CALLS="$CALLS"
  export OPS_CAPTURE="$CAPTURE"
  export OPS_RELEASE_BODY=""
  export OPS_SMOKE_FAIL_HOST=""
  export OPS_SNAPSHOT_FAIL_HOST=""
  export OPS_CREATE_IID="77"
  export OPS_PLAN_JSON='{"version":1,"sha":"abc123","env":"production","status":"complete","incomplete_hosts":[],"issues":[],"hosts":[]}'

  write_inventory
  write_stubs
  export PATH="$TMP/bin:$PATH"
}

write_inventory() {
  cat > "$BOUCLE_OPS_INVENTORY" << 'YAML'
all:
  children:
    production:
      hosts:
        prod1.example.org:
          ops_tier: critical
        prod2.example.org:
          ops_rollback_cmd: "/usr/local/sbin/rollback-app"
        prod3.example.org: {}
    staging:
      hosts: {}
YAML
}

# set_host_var <host> <yaml-lines> — add host vars to one host of the fixture.
set_host_var() {
  local host="$1" lines="$2"
  python3 - "$BOUCLE_OPS_INVENTORY" "$host" "$lines" << 'PY'
import sys
path, host, lines = sys.argv[1], sys.argv[2], sys.argv[3]
text = open(path).read()
old = f"        {host}:\n"
new = old + "".join(f"          {l}\n" for l in lines.split(";"))
assert text.count(old) == 1 or f"        {host}: {{}}\n" in text, host
text = text.replace(f"        {host}: {{}}\n", old)
assert text.count(old) == 1, host
open(path, "w").write(text.replace(old, new))
PY
}

write_stubs() {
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
printf 'PLAY RECAP *****\n'
printf '%s : ok=2 changed=1 unreachable=0 failed=0\n' "$host"
SH
  chmod +x "$TMP/bin/ansible-playbook"

  cat > "$TMP/bin/git" << 'SH'
#!/usr/bin/env bash
case "$*" in
  "rev-parse HEAD") printf '%s\n' "${OPS_HEAD_SHA:-abc123}" ;;
  describe*) printf '%s\n' "${OPS_TAG_AT_HEAD:-v1.2.3}" ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$TMP/bin/git"

  # One ssh stub for every remote command (snapshot, digests, smoke, rollback):
  # each is recorded, and behaviour is keyed by the command's own text.
  cat > "$TMP/bin/ssh" << 'SH'
#!/usr/bin/env bash
cmd="${!#}"
host=""
for arg in "$@"; do
  case "${arg}" in *@*) host="${arg#*@}" ;; esac
done
{
  printf 'SSH\n%s\n' "$cmd"
} >> "$OPS_CALLS"
case "${cmd}" in
  *"snapshot-fail"*) echo "provider unavailable" >&2; exit 1 ;;
  *"snapshot-ok"*) printf 'snap-42\n' ;;
  *"docker ps"*) printf 'web\tregistry/app:1.2.3\tregistry/app@sha256:aaa\n' ;;
  *"systemctl is-active"*)
    if [ -n "${OPS_SMOKE_FAIL_HOST:-}" ] && [ "${host}" = "${OPS_SMOKE_FAIL_HOST}" ]; then
      printf 'inactive\n' >&2
      exit 3
    fi ;;
  *"/usr/local/sbin/rollback-app"*) printf 'rolled back\n' ;;
esac
exit 0
SH
  chmod +x "$TMP/bin/ssh"

  # forge stubs: every forge write is recorded, none reaches the network.
  forge_issue_create() {
    printf 'CREATE\t%s\t%s\t%s\n' "$1" "$2" "$3" >> "$OPS_CAPTURE"
    printf '%s\n' "${OPS_CREATE_IID}"
  }
  forge_issue_note() { printf 'NOTE\t%s\t%s\n' "$1" "$2" >> "$OPS_CAPTURE"; }
  forge_issue_note_update() { printf 'UPDATE\t%s\t%s\t%s\n' "$1" "$2" "$3" >> "$OPS_CAPTURE"; }
  set_boucle_label() { printf 'LABEL\t%s\t%s\n' "$1" "$2" >> "$OPS_CAPTURE"; }
  # iid-aware by default (issue 77); OPS_NOTES_ANY=1 makes every issue answer.
  forge_issue_notes() { if [ "$1" = "77" ] || [ -n "${OPS_NOTES_ANY:-}" ]; then printf '%s\n' "${OPS_NOTES:-[]}"; else printf '[]\n'; fi }
  forge_note_reactions() { printf '%s\n' "${OPS_REACTIONS:-[]}"; }
  forge_release_body() { printf '%s\n' "${OPS_RELEASE_BODY}"; }
  ops_plan_store_get() { [ -n "${OPS_PLAN_JSON:-}" ] || return 1; printf '%s\n' "$OPS_PLAN_JSON"; }
  chain_to_role() { printf 'CHAIN\t%s\t%s\n' "$1" "$2" >> "$OPS_CAPTURE"; }
}

need_yaml() {
  python3 -c 'import yaml' 2> /dev/null || skip "PyYAML not available"
}

# ── Syntax ──────────────────────────────────────────────────────────────────

@test "lib/boucle-ci/ops-safety.sh parses without syntax error" {
  run bash -n "$REPO/lib/boucle-ci/ops-safety.sh"
  assert_success
}

# ── Tiers ────────────────────────────────────────────────────────────────────

@test "ops_host_tier: critical only when declared; absent or misspelt is standard" {
  run ops_host_tier prod1.example.org
  assert_output "critical"
  run ops_host_tier prod2.example.org
  assert_output "standard"
  run ops_host_tier prod3.example.org
  assert_output "standard"
  set_host_var prod3.example.org "ops_tier: Critical"
  run ops_host_tier prod3.example.org
  assert_output "standard"
}

@test "a critical host is approved only by its own ops-approve line" {
  export OPS_RELEASE_BODY="Release notes\nops-approve: prod2.example.org\n"
  run ops_tier_is_approved prod1.example.org v1.2.3
  assert_failure
  export OPS_RELEASE_BODY="ops-approve: prod1.example.org"
  run ops_tier_is_approved prod1.example.org v1.2.3
  assert_success
}

@test "a standard host needs nothing beyond the release" {
  export OPS_RELEASE_BODY=""
  run ops_tier_is_approved prod2.example.org v1.2.3
  assert_success
}

@test "an unreadable release grants no approval" {
  forge_release_body() { return 1; }
  run ops_tier_is_approved prod1.example.org v1.2.3
  assert_failure
}

# ── Snapshot ─────────────────────────────────────────────────────────────────

@test "ops_snapshot_run: 0 taken, 2 none declared, 1 the command failed" {
  set_host_var prod2.example.org "ops_snapshot_cmd: snapshot-ok"
  run ops_snapshot_run prod2.example.org "$TMP/out"
  assert_success
  assert_output "snap-42"
  run ops_snapshot_run prod3.example.org "$TMP/out"
  assert_failure 2
  set_host_var prod3.example.org "ops_snapshot_cmd: snapshot-fail"
  run ops_snapshot_run prod3.example.org "$TMP/out"
  assert_failure 1
}

@test "ops_snapshot_run runs the declared command on the host with the apply identity" {
  set_host_var prod2.example.org "ops_snapshot_cmd: snapshot-ok"
  ops_snapshot_run prod2.example.org "$TMP/out" > /dev/null
  run awk '/^SSH$/{getline; if ($0 == "snapshot-ok") n++} END{print n+0}' "$CALLS"
  assert_output "1"
}

# ── Digests ──────────────────────────────────────────────────────────────────

@test "ops_digests_table: a row per container, and an honest line when nothing ran" {
  printf 'web\tregistry/app:1.2.3\tregistry/app@sha256:aaa\ndb\tpg:16\t\n' > "$TMP/d.tsv"
  run ops_digests_table "$TMP/d.tsv"
  assert_success
  assert_output --partial '| `web` | `registry/app:1.2.3` | `registry/app@sha256:aaa` |'
  assert_output --partial '| `db` | `pg:16` | `— (not pinned by digest)` |'
  : > "$TMP/empty.tsv"
  run ops_digests_table "$TMP/empty.tsv"
  assert_output "_No container digest was recorded on this host._"
}

@test "ops_digest_cmd is overridable for a fleet that does not run Docker" {
  export BOUCLE_OPS_DIGEST_CMD="rpm -qa"
  run ops_digest_cmd
  assert_output "rpm -qa"
}

@test "ops_digests_record reads the running images on the host and never fails a rollout" {
  run ops_digests_record prod2.example.org "$TMP/out"
  assert_success
  assert_output --partial 'web	registry/app:1.2.3	registry/app@sha256:aaa'
  run awk '/^SSH$/{getline; if (index($0, "docker ps")) n++} END{print n+0}' "$CALLS"
  assert_output "1"
}

# ── Rollout report ───────────────────────────────────────────────────────────

@test "a report cell is one line and never breaks the table" {
  run ops_rollout_cell "snap|42
second line   "
  assert_output 'snap\|42 second line'
}

@test "the report carries the marker, one row per host and the digest record" {
  printf '| `prod2` | 1 | standard | no snapshot | applied; smoke checks PASS |\n' > "$TMP/rows.md"
  printf 'web\tregistry/app:1.2.3\tregistry/app@sha256:aaa\n' > "$TMP/out/digests-prod2.example.org.tsv"
  run ops_rollout_report_body v1.2.3 production "$TMP/rows.md" "$TMP/out"
  assert_success
  assert_output --partial "<!-- boucle:ops-rollout v=1 -->"
  assert_output --partial 'Rollout — `v1.2.3` on `production`'
  assert_output --partial '| `prod2` | 1 | standard | no snapshot | applied; smoke checks PASS |'
  assert_output --partial 'Image digests recorded before the change — `prod2.example.org`'
}

@test "ops_rollout_report_post: one note per issue, updated in place, never fatal" {
  printf '41\n42\n' > "$TMP/issues.txt"
  export OPS_NOTES_ANY=1
  export OPS_NOTES='[{"id":9,"body":"<!-- boucle:ops-rollout v=1 -->"}]'
  run ops_rollout_report_post "$TMP/issues.txt" "body"
  assert_success
  run grep -c '^UPDATE.' "$CAPTURE"
  assert_output "2"
  export OPS_NOTES='[]'
  : > "$CAPTURE"
  run ops_rollout_report_post "$TMP/issues.txt" "body"
  run grep -c '^NOTE.' "$CAPTURE"
  assert_output "2"
}

# ── The rollback offer ───────────────────────────────────────────────────────

@test "a host with ops_rollback_cmd gets the trigger marker and the exact re-pin contract" {
  run ops_rollback_offer_body prod2.example.org v1.2.3 "| table |" "web	img	dig"
  assert_success
  assert_output --partial "<!-- boucle:ops-rollback v=1 host=prod2.example.org ref=v1.2.3 -->"
  assert_output --partial '**Nothing is rolled back without you**'
  assert_output --partial '/usr/local/sbin/rollback-app'
  assert_output --partial 'BOUCLE_PREV_DIGESTS_B64'
  assert_output --partial '```boucle-digests
web	img	dig
```'
}

@test "a host without ops_rollback_cmd gets NO trigger marker and tells the human not to react" {
  run ops_rollback_offer_body prod3.example.org v1.2.3 "| table |" ""
  assert_success
  assert_output --partial "<!-- boucle:ops-rollback-ref v=1 host=prod3.example.org"
  refute_output --partial 'boucle:ops-rollback v=1 host'
  assert_output --partial '**Do not react.**'
  assert_output --partial 'refuses to invent a rollback command'
}

@test "ops_rollback_prev_digests reads the fenced block back from the offer" {
  export OPS_NOTES='[{"id":5,"body":"<!-- boucle:ops-rollback v=1 host=prod2.example.org ref=v1.2.3 -->\n```boucle-digests\nweb\timg\tdig\n```\n"}]'
  run ops_rollback_prev_digests 77
  assert_success
  assert_output --partial "img"
  run ops_rollback_offer_host 77
  assert_output "prod2.example.org"
}

# ── The approval ─────────────────────────────────────────────────────────────

offer_notes() {
  printf '[{"id":5,"body":"<!-- boucle:ops-rollback v=1 host=prod2.example.org ref=v1.2.3 -->"}%s]' "${1:-}"
}

@test "no reaction: nobody approved anything" {
  export OPS_NOTES="$(offer_notes)"
  export OPS_REACTIONS='[]'
  run ops_rollback_approved 77
  assert_failure
}

@test "a reaction from the bot account or from an agent-marker author is not a human approval" {
  export OPS_NOTES='[{"id":5,"body":"<!-- boucle:ops-rollback v=1 host=prod2.example.org -->"},{"id":6,"body":"<!-- boucle:agent -->","author":{"username":"up-bot"}}]'
  export OPS_REACTIONS='[{"name":"thumbsup","user":{"id":1,"username":"up-bot"}}]'
  run ops_rollback_approved 77
  assert_failure
  export OPS_NOTES='[{"id":5,"body":"<!-- boucle:ops-rollback v=1 host=prod2.example.org -->"},{"id":6,"body":"<!-- boucle:agent -->","author":{"username":"agent-runner"}}]'
  export OPS_REACTIONS='[{"name":"thumbsup","user":{"id":2,"username":"agent-runner"}}]'
  run ops_rollback_approved 77
  assert_failure
}

@test "a human thumbsup approves; another emoji does not" {
  export OPS_NOTES='[{"id":5,"body":"<!-- boucle:ops-rollback v=1 host=prod2.example.org -->"}]'
  export OPS_REACTIONS='[{"name":"heart","user":{"id":9,"username":"alice"}}]'
  run ops_rollback_approved 77
  assert_failure
  export OPS_REACTIONS='[{"name":"heart","user":{"id":9,"username":"alice"}},{"name":"thumbsup","user":{"id":9,"username":"alice"}}]'
  run ops_rollback_approved 77
  assert_success
}

@test "an issue without a trigger offer is never approved" {
  export OPS_NOTES='[{"id":5,"body":"<!-- boucle:ops-rollback-ref v=1 host=prod3.example.org -->"}]'
  export OPS_REACTIONS='[{"name":"thumbsup","user":{"id":9,"username":"alice"}}]'
  run ops_rollback_approved 77
  assert_failure
}

# ── The doctor's trigger ─────────────────────────────────────────────────────

pending_fixture() {
  export OPS_NOTES='[{"id":5,"body":"<!-- boucle:ops-rollback v=1 host=prod2.example.org -->"}]'
  export OPS_REACTIONS='[{"name":"thumbsup","user":{"id":9,"username":"alice"}}]'
}

@test "a human-approved, unspent offer is pending" {
  pending_fixture
  run ops_rollback_pending 77
  assert_success
}

@test "a spent offer (result note present) is not pending whatever the result was" {
  pending_fixture
  export OPS_NOTES='[{"id":5,"body":"<!-- boucle:ops-rollback v=1 host=prod2.example.org -->"},{"id":8,"body":"<!-- boucle:ops-rollback-done v=1 host=prod2.example.org -->"}]'
  run ops_rollback_pending 77
  assert_failure
  run ops_rollback_is_done 77
  assert_success
}

@test "ops_rollback_doctor_chain chains only on the ops profile and only a pending offer" {
  pending_fixture
  doctor_issue_ids() { printf '77\n78\n'; }
  export BOUCLE_PROFILE=""
  run ops_rollback_doctor_chain
  refute_output --partial 'CHAIN'
  export BOUCLE_PROFILE="ops"
  run ops_rollback_doctor_chain
  assert_success
  run grep -c '^CHAIN.77.ops-rollback$' "$CAPTURE"
  assert_output "1"
  # #78 carries no offer at all: never chained.
  run grep -c '^CHAIN.78' "$CAPTURE"
  assert_failure
}

# ── The rollback command ────────────────────────────────────────────────────

@test "ops_rollback_run refuses to invent a command for a host that declares none" {
  run ops_rollback_run prod3.example.org "$TMP/out" ""
  assert_failure 2
  assert_output --partial 'refusing to invent one'
}

@test "ops_rollback_run passes the pre-change digests to the declared command" {
  run ops_rollback_run prod2.example.org "$TMP/out" "web	img	dig
db	pg	dig2"
  assert_success
  line="$(grep -A1 '^SSH$' "$CALLS" | grep 'BOUCLE_PREV_DIGESTS_B64=' | head -n 1)"
  b64="${line#BOUCLE_PREV_DIGESTS_B64=}"
  b64="${b64%%;*}"
  decoded="$(printf '%s' "$b64" | base64 -d)"
  run printf '%s\n' "$decoded"
  assert_output --partial "db"
  assert_output --partial "dig2"
}

# ── The stage ────────────────────────────────────────────────────────────────

@test "ops-rollback refuses an issue with no offer and never loads a key" {
  export BOUCLE_ISSUE="77"
  export OPS_NOTES='[]'
  ops_key_load() { printf 'KEYLOAD\n' >> "$OPS_CAPTURE"; return 0; }
  run boucle_ci_ops_rollback
  assert_failure
  assert_output --partial 'carries no rollback offer'
  run grep -c '^KEYLOAD' "$CAPTURE"
  assert_failure
}

@test "ops-rollback re-verifies the reaction itself: a trigger without a human thumbsup changes nothing" {
  export BOUCLE_ISSUE="77"
  export OPS_NOTES='[{"id":5,"body":"<!-- boucle:ops-rollback v=1 host=prod2.example.org ref=v1.2.3 -->"}]'
  export OPS_REACTIONS='[]'
  ops_key_load() { return 0; }
  run boucle_ci_ops_rollback
  assert_failure
  assert_output --partial 'no human 👍'
}

@test "ops-rollback never runs the same offer twice" {
  export BOUCLE_ISSUE="77"
  pending_fixture
  export OPS_NOTES='[{"id":5,"body":"<!-- boucle:ops-rollback v=1 host=prod2.example.org -->"},{"id":8,"body":"<!-- boucle:ops-rollback-done v=1 host=prod2.example.org -->"}]'
  ops_key_load() { return 0; }
  run boucle_ci_ops_rollback
  assert_failure
  assert_output --partial 'refusing to run it twice'
  run grep -c '^SSH$' "$CALLS"
  assert_output "0"
}

@test "ops-rollback: approved offer, command runs, smoke re-runs, result carries the done marker" {
  export BOUCLE_ISSUE="77"
  pending_fixture
  export OPS_NOTES='[{"id":5,"body":"<!-- boucle:ops-rollback v=1 host=prod2.example.org ref=v1.2.3 -->\n```boucle-digests\nweb\timg\tdig\n```"}]'
  ops_key_load() { return 0; }
  run boucle_ci_ops_rollback
  assert_success
  run grep -c 'BOUCLE_PREV_DIGESTS_B64=.*; /usr/local/sbin/rollback-app' "$CALLS"
  assert_output "1"
  run grep -c 'boucle:ops-rollback-done v=1 host=prod2.example.org' "$CAPTURE"
  assert_output "1"
  run grep -q 'smoke checks PASS' "$CAPTURE"
  assert_success
}

@test "ops-rollback: a failing command posts FAILED and still marks the offer spent" {
  export BOUCLE_ISSUE="77"
  pending_fixture
  cat > "$TMP/bin/ssh" << 'SH'
#!/usr/bin/env bash
printf 'SSH\n%s\n' "${!#}" >> "$OPS_CALLS"
exit 7
SH
  chmod +x "$TMP/bin/ssh"
  ops_key_load() { return 0; }
  run boucle_ci_ops_rollback
  assert_failure
  run grep -q 'Rollback FAILED' "$CAPTURE"
  assert_success
}

# ── Through ops-apply: the safety net in a real rollout ─────────────────────

release_env() {
  export BOUCLE_OPS_TARGET="production"
  export CI_COMMIT_TAG="v1.2.3"
  export CI_COMMIT_SHA="abc123"
}

@test "a critical host the release does not approve is SKIPPED, the others apply, the job is not green" {
  release_env
  run boucle_ci_ops_apply
  assert_failure 3
  assert_output --partial "skipped: prod1.example.org (tier=critical, no 'ops-approve: prod1.example.org'"
  assert_output --partial 'PARTIAL'
  run awk '/^CALL$/{n++} END{print n+0}' "$CALLS"
  assert_output "2"
  run grep -c -- '--limit prod1.example.org$' "$CALLS"
  assert_output "0"
  run cat "$BOUCLE_OPS_REPORT_PATH"
  assert_output --partial "SKIPPED: no 'ops-approve: prod1.example.org' line in the release description"
}

@test "an approved critical host whose snapshot FAILS is not changed and the rollout escalates" {
  set_host_var prod1.example.org "ops_snapshot_cmd: snapshot-fail"
  export OPS_RELEASE_BODY="ops-approve: prod1.example.org"
  release_env
  run boucle_ci_ops_apply
  assert_failure
  run awk '/^CALL$/{n++} END{print n+0}' "$CALLS"
  assert_output "0"
  run grep -c 'no snapshot on critical host prod1.example.org' "$CAPTURE"
  assert_output "1"
  run grep '^LABEL.' "$CAPTURE"
  assert_output --partial 'boucle:human'
  # The issue body says it in so many words (the note says it too, separately).
  run grep -c '\*\*prod1.example.org was NOT changed.\*\*' "$CAPTURE"
  assert_output "1"
}

@test "an approved critical host with NO snapshot command is refused the same way" {
  export OPS_RELEASE_BODY="ops-approve: prod1.example.org"
  release_env
  run boucle_ci_ops_apply
  assert_failure
  run awk '/^CALL$/{n++} END{print n+0}' "$CALLS"
  assert_output "0"
  run grep -c 'declares no `ops_snapshot_cmd`' "$CAPTURE"
  assert_output "1"
}

@test "an approved critical host with a working snapshot applies, the report names the snapshot" {
  set_host_var prod1.example.org "ops_snapshot_cmd: snapshot-ok"
  export OPS_RELEASE_BODY="ops-approve: prod1.example.org"
  release_env
  run boucle_ci_ops_apply
  assert_success
  run awk '/^CALL$/{n++} END{print n+0}' "$CALLS"
  assert_output "3"
  run cat "$BOUCLE_OPS_REPORT_PATH"
  assert_output --partial '| `prod1.example.org` | 1 | critical | snap-42 | applied; smoke checks PASS |'
}

@test "a standard host with no snapshot command applies and the report records it" {
  release_env
  run boucle_ci_ops_apply
  assert_failure 3
  run cat "$BOUCLE_OPS_REPORT_PATH"
  assert_output --partial '| `prod2.example.org` | 1 | standard | no snapshot | applied; smoke checks PASS |'
  assert_output --partial '| `prod3.example.org` | 1 | standard | no snapshot | applied; smoke checks PASS |'
}

@test "a smoke failure offers the rollback with the digests recorded before the change" {
  # prod1: approved critical host, snapshot taken, applied. prod2: applied,
  # then its smoke checks fail — and prod2 declares ops_rollback_cmd, so the
  # offer carries the TRIGGER marker. prod3: never contacted.
  export OPS_RELEASE_BODY="ops-approve: prod1.example.org"
  set_host_var prod1.example.org "ops_snapshot_cmd: snapshot-ok"
  set_host_var prod2.example.org "ops_smoke: [systemctl is-active app]"
  export OPS_SMOKE_FAIL_HOST="prod2.example.org"
  release_env
  run boucle_ci_ops_apply
  assert_failure
  run awk '/^CALL$/{n++} END{print n+0}' "$CALLS"
  assert_output "2"
  run grep -c -- '--limit prod3.example.org$' "$CALLS"
  assert_output "0"
  run grep -c 'boucle:ops-rollback v=1 host=prod2.example.org' "$CAPTURE"
  assert_output "1"
  # The offer carries the digests recorded BEFORE the change.
  run grep -q 'registry/app@sha256:aaa' "$CAPTURE"
  assert_success
}

# ── Static: the CI job definitions (#194) ────────────────────────────────────

@test "gitlab: ops-rollback is trigger-only, on the ops runner, never a tag job" {
  need_yaml
  run python3 - << 'PY'
import yaml

ci = yaml.safe_load(open(".gitlab-ci.yml"))
job = ci["ops-rollback"]

assert job["stage"] == "deploy", job["stage"]
assert job["tags"] == ["$BOUCLE_OPS_RUNS_ON"], job["tags"]
assert job["resource_group"] == "boucle-apply", job["resource_group"]
assert job["needs"] == [], job["needs"]
assert "ops-apply-production" in str(job["environment"]), job["environment"]

rules = job["rules"]
assert "CI_COMMIT_TAG" in str(rules[0].get("if", "")) and rules[0].get("when") == "never", rules[0]
assert rules[-1] == {"when": "never"}, rules[-1]
trigger = [r for r in rules if "ops-rollback" in str(r.get("if", ""))]
assert len(trigger) == 1 and 'BOUCLE_ISSUE != ""' in trigger[0]["if"], trigger

text = yaml.safe_dump(job)
assert "boucle-ci ops-rollback" in text, text
assert "bin/jc" not in text and "jcode" not in text, text
assert "ops-apply" in text, text  # shares the apply resource group name
print("ok")
PY
  assert_success
  assert_output "ok"
}

@test "github: ops-rollback is workflow_dispatch-only, agent-free and bound to the ops runner" {
  need_yaml
  run python3 - << 'PY'
import yaml

doc = yaml.safe_load(open(".github/workflows/boucle.yml"))
job = doc["jobs"]["ops-rollback"]

cond = str(job["if"])
assert "github.event.inputs.BOUCLE_ROLE == 'ops-rollback'" in cond, cond
assert "github.event_name == 'workflow_dispatch'" in cond, cond
assert "github.ref_type != 'tag'" in cond, cond
assert "vars.BOUCLE_PROFILE == 'ops'" in cond, cond
assert job["runs-on"] == "${{ vars.BOUCLE_OPS_RUNS_ON }}", job["runs-on"]
assert job["concurrency"]["group"] == "boucle-apply", job["concurrency"]
assert job["concurrency"]["cancel-in-progress"] is False, job["concurrency"]
assert "needs" not in job, job.get("needs")
assert "ops-apply-production" in str(job["environment"]), job["environment"]
assert job["env"]["BOUCLE_ISSUE"] == "${{ github.event.inputs.BOUCLE_ISSUE }}", job["env"]

text = yaml.safe_dump(job)
assert "bin/jc" not in text and "jcode" not in text, text
print("ok")
PY
  assert_success
  assert_output "ok"
}

@test "docs: the safety net, its limit and its drill are documented" {
  run grep -q 'ops_snapshot_cmd' "$REPO/LOOP.md"
  assert_success
  run grep -q 'ops_rollback_cmd' "$REPO/LOOP.md"
  assert_success
  run grep -q 'ops-rollback' "$REPO/ARCHITECTURE.md"
  assert_success
  run grep -qi 'automatic rollback' "$REPO/CONTEXT.md"
  assert_success
  run grep -q 'snapshot drill' "$REPO/docs/schedules-example.md"
  assert_success
}
