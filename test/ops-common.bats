#!/usr/bin/env bats
# test/ops-common.bats — shared helpers of the agent-free ops lane
# (lib/boucle-ci/ops-common.sh, #191).
#
# Pins the contract every ops job builds on: the release-tag pattern never
# covers a worker tag, the inventory reader answers from a plain Ansible
# YAML inventory, SSH options pin the host keys strictly, and the key loader
# refuses a job that ran without its environment secret.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  export BOUCLE_HOME="$PWD"
  # shellcheck disable=SC2154 # BATS_TEST_TMPDIR is provided by bats
  export OPS_FIXTURE_DIR="$BATS_TEST_TMPDIR"
  # shellcheck disable=SC1091
  source lib/boucle-ci/ops-common.sh
  unset BOUCLE_OPS_INVENTORY BOUCLE_OPS_KNOWN_HOSTS BOUCLE_OPS_SSH_KEY
  unset BOUCLE_OPS_SSH_TIMEOUT BOUCLE_RELEASE_TAG_PATTERN
}

write_inventory() {
  cat > "${OPS_FIXTURE_DIR}/inventory.yml" << 'YAML'
all:
  children:
    production:
      hosts:
        web2.example.org:
          ansible_user: ops-user
          ops_smoke:
            - https://web2.example.org/health
            - systemctl is-active nginx
        web1.example.org:
          ops_smoke: ["systemctl is-active nginx"]
    staging:
      hosts: {}
YAML
  export BOUCLE_OPS_INVENTORY="${OPS_FIXTURE_DIR}/inventory.yml"
}

# ── Syntax ────────────────────────────────────────────────────────────────────

@test "lib/boucle-ci/ops-common.sh parses without syntax error" {
  run bash -n lib/boucle-ci/ops-common.sh
  assert_success
}

# ── Configuration defaults ────────────────────────────────────────────────────

@test "defaults: inventory ops/inventory.yml, known_hosts ops/known_hosts, pattern v*" {
  assert_equal "$(ops_inventory_path)" "ops/inventory.yml"
  assert_equal "$(ops_known_hosts_path)" "ops/known_hosts"
  assert_equal "$(ops_release_tag_pattern)" "v*"
}

@test "BOUCLE_OPS_INVENTORY and BOUCLE_OPS_KNOWN_HOSTS override the defaults" {
  export BOUCLE_OPS_INVENTORY="fleet/hosts.yml" BOUCLE_OPS_KNOWN_HOSTS="fleet/kh"
  assert_equal "$(ops_inventory_path)" "fleet/hosts.yml"
  assert_equal "$(ops_known_hosts_path)" "fleet/kh"
}

# ── Release-tag pattern ──────────────────────────────────────────────────────

@test "ops_is_release_tag: v* matches v1.2.3 and v2, not 1.2.3 or a worker tag" {
  run ops_is_release_tag v1.2.3
  assert_success
  run ops_is_release_tag v2
  assert_success
  run ops_is_release_tag 1.2.3
  assert_failure
  run ops_is_release_tag boucle/12/discarded-abc123
  assert_failure
}

@test "ops_is_release_tag: an overriding pattern that also matches worker tags still never deploys one" {
  export BOUCLE_RELEASE_TAG_PATTERN='*'
  run ops_is_release_tag release-2026
  assert_success
  run ops_is_release_tag boucle/12/discarded-abc123
  assert_failure
}

@test "ops_is_discarded_tag: boucle/<iid>/discarded-<sha> only" {
  run ops_is_discarded_tag boucle/12/discarded-abc123
  assert_success
  run ops_is_discarded_tag v1.0.0
  assert_failure
  run ops_is_discarded_tag boucle/12
  assert_failure
}

@test "ops_release_pattern_is_safe: v* and release-* are safe" {
  run ops_release_pattern_is_safe 'v*'
  assert_success
  run ops_release_pattern_is_safe 'release-*'
  assert_success
}

@test "ops_release_pattern_is_safe: a pattern covering worker tags or empty is refused" {
  run ops_release_pattern_is_safe '*'
  assert_failure
  run ops_release_pattern_is_safe 'boucle/*'
  assert_failure
  run ops_release_pattern_is_safe 'boucle/*/discarded-*'
  assert_failure
  run ops_release_pattern_is_safe ''
  assert_failure
}

# ── Inventory reader ──────────────────────────────────────────────────────────

@test "ops_inventory_hosts: sorted hosts of a group; an empty group prints nothing" {
  write_inventory
  assert_equal "$(ops_inventory_hosts production)" "$(printf 'web1.example.org\nweb2.example.org')"
  run ops_inventory_hosts staging
  assert_success
  assert_output ""
}

@test "ops_inventory_hosts: a missing inventory fails with exit 2" {
  export BOUCLE_OPS_INVENTORY="${OPS_FIXTURE_DIR}/nope.yml"
  run ops_inventory_hosts production
  assert_failure
  [ "$status" -eq 2 ]
}

@test "ops_inventory_hosts: an unparsable inventory fails with exit 3" {
  printf 'all: [unclosed\n' > "${OPS_FIXTURE_DIR}/bad.yml"
  export BOUCLE_OPS_INVENTORY="${OPS_FIXTURE_DIR}/bad.yml"
  run ops_inventory_hosts production
  assert_failure
  [ "$status" -eq 3 ]
}

@test "ops_inventory_hosts: top-level groups without the all: wrapper are read too" {
  printf 'production:\n  hosts:\n    solo.example.org:\n' > "${OPS_FIXTURE_DIR}/flat.yml"
  export BOUCLE_OPS_INVENTORY="${OPS_FIXTURE_DIR}/flat.yml"
  assert_equal "$(ops_inventory_hosts production)" "solo.example.org"
}

@test "ops_inventory_hostvar: a list var prints one item per line; an unset var prints the default" {
  write_inventory
  assert_equal "$(ops_inventory_hostvar web2.example.org ops_smoke)" \
    "$(printf 'https://web2.example.org/health\nsystemctl is-active nginx')"
  assert_equal "$(ops_inventory_hostvar web1.example.org ops_tier standard)" "standard"
  assert_equal "$(ops_inventory_hostvar web1.example.org ops_smoke)" "systemctl is-active nginx"
}

@test "ops_ssh_user: the inventory ansible_user wins, else the identity default" {
  write_inventory
  assert_equal "$(ops_ssh_user web2.example.org boucle-observe)" "ops-user"
  assert_equal "$(ops_ssh_user web1.example.org boucle-observe)" "boucle-observe"
  assert_equal "$(ops_ssh_user web1.example.org boucle-ops)" "boucle-ops"
  assert_equal "$(ops_ssh_user web2.example.org boucle-ops)" "ops-user"
}

@test "ops_docker_ps_cmd: the exact argument vector of the sudoers rule" {
  assert_equal "$(ops_docker_ps_cmd)" "docker ps --format {{json .}}"
}

# ── SSH options and key material ──────────────────────────────────────────────

@test "ops_ssh_opts: strict host-key pinning against the configured known_hosts" {
  export BOUCLE_OPS_KNOWN_HOSTS="fleet/kh" BOUCLE_OPS_SSH_TIMEOUT=4
  local opts
  opts="$(ops_ssh_opts -p 2222)"
  assert_equal "$opts" "-o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o UpdateHostKeys=no -o UserKnownHostsFile=fleet/kh -o GlobalKnownHostsFile=/dev/null -o ConnectTimeout=4 -p 2222"
}

@test "ops_key_load: refuses a job that ran without its environment secret" {
  run bash -c 'source lib/boucle-ci/ops-common.sh; ops_key_load'
  assert_failure
  assert_output --partial "did not receive its environment secret"
}

@test "ops_key_load: writes a 0600 key under a 0700 directory and wipes it on exit" {
  local out
  out="$(BOUCLE_OPS_SSH_KEY='not-a-real-key' bash -c '
    source lib/boucle-ci/ops-common.sh
    ops_key_load || exit 1
    stat -c "%a %n" "$OPS_KEY_DIR" "$OPS_KEY_FILE"
    test "$(cat "$OPS_KEY_FILE")" = "not-a-real-key" || exit 2
    echo "dir=$OPS_KEY_DIR"
  ')"
  local key_dir
  key_dir="$(printf '%s\n' "${out}" | sed -n 's/^dir=//p')"
  assert_equal "$(printf '%s\n' "${out}" | sed -n 1p)" "700 ${key_dir}"
  assert_equal "$(printf '%s\n' "${out}" | sed -n 2p)" "600 ${key_dir}/key"
  [ ! -e "${key_dir}" ]
}

@test "ops_ssh_is_host_key_failure: a changed or unknown host key is a host-key failure, a timeout is not" {
  run ops_ssh_is_host_key_failure '@@@@ WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED! @@@@'
  assert_success
  run ops_ssh_is_host_key_failure 'Host key verification failed.'
  assert_success
  run ops_ssh_is_host_key_failure 'ssh: connect to host x port 22: Connection timed out'
  assert_failure
}
