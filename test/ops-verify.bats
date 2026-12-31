#!/usr/bin/env bats
# test/ops-verify.bats — credential-free verification of ops MRs (#192).
#
# Pins the contract: the ops-verify job definitions hold NO ops credential
# (static read of both CI files — the job is credential-free by design, #191),
# the stage refuses to run when the secret leaked into its environment anyway,
# the data/code MR classification is deterministic from the touched paths, and
# a host group with no container image matching the fleet snapshot is
# UNCERTAIN, never PASS.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  REPO="$BATS_TEST_DIRNAME/.."
  TMP="$BATS_TEST_TMPDIR"
  mkdir -p "$TMP/bin" "$TMP/ws"
  # shellcheck disable=SC1091
  source "$REPO/lib/boucle-ci/ops-common.sh"
  # shellcheck disable=SC1091
  source "$REPO/lib/boucle-ci/ops-verify.sh"
  unset BOUCLE_OPS_INVENTORY BOUCLE_OPS_SSH_KEY BOUCLE_OPS_DATA_GLOBS
  unset BOUCLE_PROFILE BOUCLE_OPS_MR_CLASS BOUCLE_WORKSPACE
  unset ANSIBLE_LINT_RC ANSIBLE_PLAYBOOK_RC MOLECULE_CONVERGE_RC MOLECULE_IDEMPOTENCE_RC
}

# ── Fixtures ────────────────────────────────────────────────────────────────

write_inventory() {
  cat > "$TMP/inventory.yml" << 'YAML'
all:
  children:
    production:
      hosts:
        web1.example.org: {}
        web2.example.org: {}
    staging:
      hosts: {}
YAML
  export BOUCLE_OPS_INVENTORY="$TMP/inventory.yml"
}

write_snapshot() {
  cat > "$TMP/ws/ops-snapshot.json" << 'JSON'
[
  {"host": "web1.example.org", "status": "OK", "os": "Ubuntu 24.04.1 LTS"},
  {"host": "web2.example.org", "status": "OK", "os": "Ubuntu 24.04.1 LTS"}
]
JSON
}

write_tool_stubs() {
  cat > "$TMP/bin/ansible-lint" << 'SH'
#!/usr/bin/env bash
exit "${ANSIBLE_LINT_RC:-0}"
SH
  cat > "$TMP/bin/ansible-playbook" << 'SH'
#!/usr/bin/env bash
exit "${ANSIBLE_PLAYBOOK_RC:-0}"
SH
  cat > "$TMP/bin/molecule" << 'SH'
#!/usr/bin/env bash
case "${1:-}" in
  idempotence) exit "${MOLECULE_IDEMPOTENCE_RC:-0}" ;;
  *) exit "${MOLECULE_CONVERGE_RC:-0}" ;;
esac
SH
  chmod +x "$TMP/bin/ansible-lint" "$TMP/bin/ansible-playbook" "$TMP/bin/molecule"
  export PATH="$TMP/bin:$PATH"
}

# A throwaway git workspace: the stage discovers playbooks via git ls-files.
make_workspace() {
  mkdir -p "$TMP/repo"
  cd "$TMP/repo" || return 1
  git init -q
  printf -- '- hosts: all\n  tasks: []\n' > site.yml
  git add site.yml
  export BOUCLE_WORKSPACE="$TMP/ws"
}

# ── Syntax ──────────────────────────────────────────────────────────────────

@test "lib/boucle-ci/ops-verify.sh parses without syntax error" {
  run bash -n "$REPO/lib/boucle-ci/ops-verify.sh"
  assert_success
}

# ── Classification: data globs ──────────────────────────────────────────────

@test "ops_glob_match: group_vars/** matches a nested group_vars path" {
  run ops_glob_match 'group_vars/all/main.yml' 'group_vars/**'
  assert_success
}

@test "ops_glob_match: group_vars/** does not match a role path" {
  run ops_glob_match 'roles/nginx/tasks/main.yml' 'group_vars/**'
  assert_failure
}

@test "ops_glob_match: **/compose*.y*ml matches at the repository root" {
  run ops_glob_match 'compose.yml' '**/compose*.y*ml'
  assert_success
}

@test "ops_glob_match: **/compose*.y*ml matches a nested compose override" {
  run ops_glob_match 'app/compose.override.yaml' '**/compose*.y*ml'
  assert_success
}

@test "ops_mr_classify: a group_vars/host_vars-only MR is data" {
  run ops_mr_classify <<< $'group_vars/all.yml\nhost_vars/web1.yml'
  assert_success
  assert_output 'data'
}

@test "ops_mr_classify: an MR touching roles/** is code" {
  run ops_mr_classify <<< $'group_vars/all.yml\nroles/nginx/tasks/main.yml'
  assert_success
  assert_output 'code'
}

@test "ops_mr_classify: an empty path list classifies code (fail closed)" {
  run ops_mr_classify <<< ''
  assert_success
  assert_output 'code'
}

@test "ops_path_is_data honors BOUCLE_OPS_DATA_GLOBS overrides" {
  export BOUCLE_OPS_DATA_GLOBS='vars/**'
  run ops_path_is_data 'vars/app.yml'
  assert_success
  run ops_path_is_data 'group_vars/all.yml'
  assert_failure
}

# ── Classification: label write ─────────────────────────────────────────────

@test "boucle_ops_classify_mr labels a data MR ops:data and exports the class" {
  forge_mr_changed_paths() { printf 'group_vars/all.yml\nhost_vars/web1.yml\n'; }
  forge_mr_labels_get() { printf 'size:s'; }
  forge_mr_labels_set() { printf '%s %s\n' "$1" "$2" >> "$TMP/labels"; }
  boucle_ops_classify_mr 7 > /dev/null
  [ "$BOUCLE_OPS_MR_CLASS" = "data" ]
  run cat "$TMP/labels"
  assert_output '7 size:s,ops:data'
}

@test "boucle_ops_classify_mr labels a code MR ops:code (replacing ops:data)" {
  forge_mr_changed_paths() { printf 'roles/nginx/tasks/main.yml\n'; }
  forge_mr_labels_get() { printf 'ops:data,size:s'; }
  forge_mr_labels_set() { printf '%s %s\n' "$1" "$2" >> "$TMP/labels"; }
  boucle_ops_classify_mr 7 > /dev/null
  [ "$BOUCLE_OPS_MR_CLASS" = "code" ]
  run cat "$TMP/labels"
  assert_output '7 size:s,ops:code'
}

@test "boucle_ops_classify_mr skips the label write when the set is unchanged" {
  forge_mr_changed_paths() { printf 'group_vars/all.yml\n'; }
  forge_mr_labels_get() { printf 'ops:data,size:s'; }
  forge_mr_labels_set() { echo set >> "$TMP/labels"; }
  boucle_ops_classify_mr 7 > /dev/null
  [ ! -f "$TMP/labels" ]
}

# ── Fleet snapshot → Molecule image ─────────────────────────────────────────

@test "ops_verify_image_for_os maps Ubuntu and Debian releases" {
  run ops_verify_image_for_os 'Ubuntu 24.04.1 LTS'
  assert_success
  assert_output 'ubuntu:24.04'
  run ops_verify_image_for_os 'Debian GNU/Linux 12 (bookworm)'
  assert_success
  assert_output 'debian:12'
}

@test "ops_verify_image_for_os prints nothing for an unmapped OS" {
  run ops_verify_image_for_os 'Arch Linux'
  assert_success
  assert_output ''
}

@test "ops_verify_group_image answers the one image a uniform group justifies" {
  write_inventory
  write_snapshot
  run ops_verify_group_image production "$TMP/ws/ops-snapshot.json"
  assert_success
  assert_output 'ubuntu:24.04'
}

@test "ops_verify_group_image prints nothing when the snapshot is missing" {
  write_inventory
  run ops_verify_group_image production "$TMP/ws/no-such-snapshot.json"
  assert_success
  assert_output ''
}

@test "ops_verify_group_image prints nothing on mixed OS releases" {
  write_inventory
  cat > "$TMP/ws/ops-snapshot.json" << 'JSON'
[
  {"host": "web1.example.org", "status": "OK", "os": "Ubuntu 24.04.1 LTS"},
  {"host": "web2.example.org", "status": "OK", "os": "Debian GNU/Linux 12 (bookworm)"}
]
JSON
  run ops_verify_group_image production "$TMP/ws/ops-snapshot.json"
  assert_success
  assert_output ''
}

# ── Stage: credential boundary ──────────────────────────────────────────────

@test "boucle_ci_ops_verify refuses when the ops secret leaked into its environment" {
  export BOUCLE_PROFILE=ops BOUCLE_OPS_SSH_KEY="leaked"
  run boucle_ci_ops_verify
  assert_failure
  assert_output --partial 'OPS-VERIFY: credential FAIL'
}

@test "boucle_ci_ops_verify is a no-op outside the ops profile" {
  export BOUCLE_PROFILE=site
  run boucle_ci_ops_verify
  assert_success
  assert_output --partial "BOUCLE_PROFILE is not 'ops'"
}

# ── Stage: verification verdicts ────────────────────────────────────────────

@test "ops-verify passes on a lint-clean, idempotent role" {
  write_inventory
  write_snapshot
  write_tool_stubs
  make_workspace
  mkdir -p roles/myrole/molecule/default
  export BOUCLE_PROFILE=ops
  run boucle_ci_ops_verify
  assert_success
  assert_output --partial 'OPS-VERIFY: ansible-lint PASS'
  assert_output --partial 'OPS-VERIFY: syntax-check PASS site.yml'
  assert_output --partial 'OPS-VERIFY: molecule PASS role=roles/myrole image=ubuntu:24.04'
}

@test "a non-idempotent role fails ops-verify with the molecule check named" {
  write_inventory
  write_snapshot
  write_tool_stubs
  make_workspace
  mkdir -p roles/myrole/molecule/default
  export BOUCLE_PROFILE=ops MOLECULE_IDEMPOTENCE_RC=1
  run boucle_ci_ops_verify
  assert_failure
  assert_output --partial 'OPS-VERIFY: molecule FAIL role=roles/myrole'
}

@test "an ansible-lint failure fails the stage" {
  write_inventory
  write_snapshot
  write_tool_stubs
  make_workspace
  export BOUCLE_PROFILE=ops ANSIBLE_LINT_RC=1
  run boucle_ci_ops_verify
  assert_failure
  assert_output --partial 'OPS-VERIFY: ansible-lint FAIL'
}

@test "a group with no matching image is UNCERTAIN, never PASS" {
  write_inventory
  write_tool_stubs
  make_workspace
  mkdir -p roles/myrole/molecule/default
  export BOUCLE_PROFILE=ops
  run boucle_ci_ops_verify
  assert_success
  assert_output --partial 'OPS-VERIFY: molecule@production UNCERTAIN'
  refute_output --partial 'molecule PASS role='
}

# ── Static: the CI job definitions hold no ops credential (#192) ────────────

@test "GitLab ops-verify job declares no environment and no ops secret" {
  run sed -n '/^ops-verify:/,/^[#a-zA-Z]/p' "$REPO/.gitlab-ci.yml"
  assert_success
  assert_output --partial 'ops-verify:'
  refute_output --partial 'environment:'
  refute_output --partial 'BOUCLE_OPS_SSH_KEY'
}

@test "GitHub ops-verify job declares no environment and no ops secret" {
  run awk '/^  ops-verify:/{f=1;print;next} f&&/^  [a-z][a-zA-Z-]*:/{exit} f{print}' \
    "$REPO/.github/workflows/boucle.yml"
  assert_success
  assert_output --partial 'ops-verify:'
  refute_output --partial 'environment:'
  refute_output --partial 'BOUCLE_OPS_SSH_KEY'
}
