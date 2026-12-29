#!/usr/bin/env bats
# test/ops-collector.bats — the agent-free ops collector (#204).
#
# Pins the fleet contract of `bin/boucle-ci ops-observe`: one SSH session per
# host against the DEFAULT-branch inventory, a POSIX-sh probe that only reads,
# the single allowed sudo vector for `docker ps`, a collapsed Fleet snapshot
# artifact/note, the ops e2e exit code (collector + inventory `ops_smoke`
# checks), the fail-closed host-key mismatch, and the evidence handover to
# triage/reviewer. Every host is a stub: no network, no real fleet.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  export BOUCLE_HOME="$PWD"
  # shellcheck disable=SC2154 # BATS_TEST_TMPDIR is provided by bats
  export BOUCLE_WORKSPACE="$BATS_TEST_TMPDIR/ws"
  mkdir -p "$BOUCLE_WORKSPACE"
  export CALLS="$BATS_TEST_TMPDIR/calls"
  mkdir -p "$CALLS"
  export STUB_BIN="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$STUB_BIN"
  export PATH="$STUB_BIN:$PATH"
  export BOUCLE_FORGE=gitlab
  export BOUCLE_FORGE_HOST=gitlab.example.com
  export BOUCLE_PROJECT_ID=1
  export BOUCLE_DEFAULT_BRANCH=main
  export BOUCLE_OPS_SSH_KEY="OPS-TEST-ONLY-PRIVATE-KEY-MATERIAL"
  export BOUCLE_OPS_SSH_TIMEOUT=3
  export BOUCLE_OPS_RUNNER_IP=203.0.113.10
  unset BOUCLE_OPS_INVENTORY BOUCLE_OPS_KNOWN_HOSTS BOUCLE_OPS_OBSERVE_USER
  unset BOUCLE_OPS_TARGET BOUCLE_OPS_RUNS_ON BOUCLE_PROFILE BOUCLE_ROLE BOUCLE_ISSUE
  unset BOUCLE_OPS_OBSERVE_PUBKEY BOUCLE_OPS_APPLY_PUBKEY BOUCLE_OPS_APPLY_USER
  unset FORGE_NOTES_JSON BOUCLE_E2E_COMMAND BOUCLE_OPS_E2E_EXIT
  make_stubs
  # shellcheck disable=SC1091
  source lib/boucle-ci/ops-common.sh
  # shellcheck disable=SC1091
  source lib/boucle-ci/ops-observe.sh
  # Forge layer stubs: the collector posts/updates ONE snapshot note per issue.
  forge_issue_notes() { printf '%s\n' "${FORGE_NOTES_JSON:-[]}"; }
  forge_issue_note() {
    printf 'NOTE|%s\n' "$1" >> "$CALLS/forge.calls"
    printf '%s\n' "$2" > "$CALLS/forge-note.body"
  }
  forge_issue_note_update() {
    printf 'UPDATE|%s|%s\n' "$1" "$2" >> "$CALLS/forge.calls"
    printf '%s\n' "$3" > "$CALLS/forge-note.body"
  }
}

# ── Stubs ─────────────────────────────────────────────────────────────────────

make_stubs() {
  cat > "$STUB_BIN/ssh" << 'SH'
#!/usr/bin/env bash
printf 'SSH|' >> "$CALLS/ssh.calls"
printf '%s|' "$@" >> "$CALLS/ssh.calls"
printf '\n' >> "$CALLS/ssh.calls"
args=("$@")
n=${#args[@]}
# Probe: ... <user>@<host> sh -s
if [ "$n" -ge 3 ] && [ "${args[n-1]}" = "-s" ] && [ "${args[n-2]}" = "sh" ]; then
  host="${args[n-3]#*@}"
  cat > "$CALLS/probe.$host.sh"
  if [ "${SSH_STUB_MODE:-canned}" = "exec" ]; then
    PATH="$STUB_BIN:$PATH" sh -s < "$CALLS/probe.$host.sh"
    exit $?
  fi
  case "$host" in
    down.example.org)
      echo "ssh: connect to host down.example.org port 22: Connection refused" >&2
      exit 255
      ;;
    mismatch.example.org)
      echo "@@@@ WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED! @@@@" >&2
      exit 255
      ;;
    auth.example.org)
      echo "boucle-observe@auth.example.org: Permission denied (publickey)." >&2
      exit 255
      ;;
    net.example.org)
      echo "ssh: connect to host net.example.org port 22: Connection refused" >&2
      exit 255
      ;;
    *)
      cat << 'OUT'
os=Ubuntu 24.04.1 LTS
kernel=6.8.0-test
pending_updates=12
security_updates=3
reboot_required=no
failed_unit=nginx.service
container={"Names":"app","Image":"nginx:1.27","Status":"Up 3 days"}
OUT
      ;;
  esac
  exit 0
fi
# Smoke command: ... <user>@<host> <command>
host="${args[n-2]#*@}"
cmd="${args[n-1]}"
printf 'SMOKE|%s|%s\n' "$host" "$cmd" >> "$CALLS/smoke.calls"
case "$cmd" in
  *"is-active app"*) exit 0 ;;
  *"false"*) exit 1 ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$STUB_BIN/ssh"

  cat > "$STUB_BIN/ssh-keyscan" << 'SH'
#!/usr/bin/env bash
printf 'mismatch.example.org ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITEST\n'
SH
  chmod +x "$STUB_BIN/ssh-keyscan"

  cat > "$STUB_BIN/ssh-keygen" << 'SH'
#!/usr/bin/env bash
if [ "${1:-}" = "-y" ]; then
  printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDerived\n'
  exit 0
fi
printf '256 SHA256:testfingerprint mismatch.example.org (ED25519)\n'
SH
  chmod +x "$STUB_BIN/ssh-keygen"

  cat > "$STUB_BIN/curl" << 'SH'
#!/usr/bin/env bash
printf 'CURL|' >> "$CALLS/curl.calls"
printf '%s|' "$@" >> "$CALLS/curl.calls"
printf '\n' >> "$CALLS/curl.calls"
args=("$@")
url="${args[${#args[@]}-1]}"
case "$url" in
  *bad* | *down*) exit 22 ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$STUB_BIN/curl"

  cat > "$STUB_BIN/sudo" << 'SH'
#!/usr/bin/env bash
printf 'SUDO|' >> "$CALLS/sudo.calls"
printf '%s|' "$@" >> "$CALLS/sudo.calls"
printf '\n' >> "$CALLS/sudo.calls"
if [ "${1:-}" = "-n" ]; then shift; fi
exec "$@"
SH
  chmod +x "$STUB_BIN/sudo"

  cat > "$STUB_BIN/docker" << 'SH'
#!/usr/bin/env bash
printf 'DOCKER|' >> "$CALLS/docker.calls"
printf '%s|' "$@" >> "$CALLS/docker.calls"
printf '\n' >> "$CALLS/docker.calls"
count=0
[ -f "$CALLS/docker.count" ] && count="$(cat "$CALLS/docker.count")"
count=$((count + 1))
printf '%s' "$count" > "$CALLS/docker.count"
if [ "${DOCKER_FIRST_FAIL:-1}" = "1" ] && [ "$count" -eq 1 ]; then
  echo "permission denied while trying to connect to the Docker daemon socket" >&2
  exit 1
fi
printf '{"Names":"app","Image":"nginx:1.27","Status":"Up 3 days"}\n'
SH
  chmod +x "$STUB_BIN/docker"

  cat > "$STUB_BIN/systemctl" << 'SH'
#!/usr/bin/env bash
printf 'SYSTEMCTL|' >> "$CALLS/systemctl.calls"
printf '%s|' "$@" >> "$CALLS/systemctl.calls"
printf '\n' >> "$CALLS/systemctl.calls"
case "$*" in
  *--failed*) printf 'app.service loaded failed failed App\n' ;;
esac
exit 0
SH
  chmod +x "$STUB_BIN/systemctl"

  cat > "$STUB_BIN/uname" << 'SH'
#!/usr/bin/env bash
printf '6.8.0-test\n'
SH
  chmod +x "$STUB_BIN/uname"
}

# ── Fixtures ──────────────────────────────────────────────────────────────────

write_inventory() {
  mkdir -p "$BOUCLE_WORKSPACE/ops"
  cat > "$BOUCLE_WORKSPACE/ops/inventory.yml" << 'YAML'
all:
  children:
    production:
      hosts:
        web1.example.org:
          ops_smoke:
            - https://web1.example.org/health
            - systemctl is-active app
        web2.example.org:
          ops_smoke:
            - https://web2.example.org/health
    staging:
      hosts:
        stage1.example.org: {}
YAML
  printf 'pin\n' > "$BOUCLE_WORKSPACE/ops/known_hosts"
}

write_inventory_one_down() {
  mkdir -p "$BOUCLE_WORKSPACE/ops"
  cat > "$BOUCLE_WORKSPACE/ops/inventory.yml" << 'YAML'
all:
  children:
    production:
      hosts:
        web1.example.org:
          ops_smoke: ["systemctl is-active app"]
        down.example.org:
          ops_smoke: ["systemctl is-active app"]
    staging:
      hosts: {}
YAML
  printf 'pin\n' > "$BOUCLE_WORKSPACE/ops/known_hosts"
}

write_inventory_mismatch() {
  mkdir -p "$BOUCLE_WORKSPACE/ops"
  cat > "$BOUCLE_WORKSPACE/ops/inventory.yml" << 'YAML'
all:
  children:
    production:
      hosts:
        web1.example.org: {}
        mismatch.example.org:
          ops_smoke: ["systemctl is-active app"]
    staging:
      hosts: {}
YAML
  printf 'pin\n' > "$BOUCLE_WORKSPACE/ops/known_hosts"
}

write_inventory_auth() {
  mkdir -p "$BOUCLE_WORKSPACE/ops"
  cat > "$BOUCLE_WORKSPACE/ops/inventory.yml" << 'YAML'
all:
  children:
    production:
      hosts:
        web1.example.org: {}
        auth.example.org:
          ops_smoke: ["systemctl is-active app"]
    staging:
      hosts: {}
YAML
  printf 'pin\n' > "$BOUCLE_WORKSPACE/ops/known_hosts"
}

write_inventory_network() {
  mkdir -p "$BOUCLE_WORKSPACE/ops"
  cat > "$BOUCLE_WORKSPACE/ops/inventory.yml" << 'YAML'
all:
  children:
    production:
      hosts:
        web1.example.org: {}
        net.example.org:
          ops_smoke: ["systemctl is-active app"]
    staging:
      hosts: {}
YAML
  printf 'pin\n' > "$BOUCLE_WORKSPACE/ops/known_hosts"
}

commit_default_branch() {
  git -C "$BOUCLE_WORKSPACE" init -q
  git -C "$BOUCLE_WORKSPACE" config user.email test@example.org
  git -C "$BOUCLE_WORKSPACE" config user.name Test
  git -C "$BOUCLE_WORKSPACE" add -A
  git -C "$BOUCLE_WORKSPACE" commit -q -m "default branch inventory"
  git -C "$BOUCLE_WORKSPACE" update-ref refs/remotes/origin/main HEAD
}

# ── Syntax ────────────────────────────────────────────────────────────────────

@test "lib/boucle-ci/ops-observe.sh parses without syntax error" {
  run bash -n lib/boucle-ci/ops-observe.sh
  assert_success
}

@test "the probe is POSIX sh, bounded, and uses the ONE allowed sudo vector" {
  run bash -c '
    source lib/boucle-ci/ops-common.sh
    source lib/boucle-ci/ops-observe.sh
    ops_observe_probe
  '
  assert_success
  printf '%s\n' "$output" > "$BATS_TEST_TMPDIR/probe.sh"
  run sh -n "$BATS_TEST_TMPDIR/probe.sh"
  assert_success
  grep -q "docker ps --format '{{json .}}'" "$BATS_TEST_TMPDIR/probe.sh"
  grep -q "sudo -n docker ps --format '{{json .}}'" "$BATS_TEST_TMPDIR/probe.sh"
  # The only sudo in the probe is that exact command.
  run grep -c 'sudo' "$BATS_TEST_TMPDIR/probe.sh"
  assert_output "1"
  # Bounded output: units and containers are capped.
  grep -q 'head -n 20' "$BATS_TEST_TMPDIR/probe.sh"
  grep -q 'head -n 100' "$BATS_TEST_TMPDIR/probe.sh"
}

@test "the probe reads the real Ubuntu 24.04 update-notifier wording and never turns an unknown count into 0" {
  # Wording captured on a real Ubuntu 24.04 host: no "packages can be
  # updated" line, no security count at all, and an ESM line that is NOT a
  # pending security update of the installed system.
  run bash -c '
    source lib/boucle-ci/ops-common.sh
    source lib/boucle-ci/ops-observe.sh
    ops_observe_probe
  '
  assert_success
  printf '%s\n' "$output" > "$BATS_TEST_TMPDIR/probe.sh"
  cat > "$BATS_TEST_TMPDIR/updates-available" << 'UA'

Expanded Security Maintenance for Applications is not enabled.

100 updates can be applied immediately.
To see these additional updates run: apt list --upgradable

27 additional security updates can be applied with ESM Apps.
Learn more about enabling ESM Apps service at <esm-url>

UA
  # apt-check absent from this host: only the world-readable file is read.
  run env -i PATH="$PATH" sh -c '
    ua=/var/lib/update-notifier/updates-available
    ac=/usr/lib/update-notifier/apt-check
    sed -e "s#^ua=.*#ua=$1#" -e "s#^apt_check=.*#apt_check=$2#" "$3" | sh
  ' _ "$BATS_TEST_TMPDIR/updates-available" "$BATS_TEST_TMPDIR/no-apt-check" "$BATS_TEST_TMPDIR/probe.sh"
  assert_success
  # Everything the probe needs from the host it cannot find in env -i is
  # absent here; only the two update lines matter.
  assert_line "pending_updates=100"
  assert_line "security_updates=-"
}

# ── Snapshot mode ─────────────────────────────────────────────────────────────

@test "snapshot: three hosts, every field populated, one SSH session per host" {
  write_inventory
  commit_default_branch
  run boucle_ci_ops_observe
  assert_success
  [ -f "$BOUCLE_WORKSPACE/ops-snapshot.json" ]
  [ -f "$BOUCLE_WORKSPACE/ops-snapshot.md" ]
  assert_equal "$(jq -r 'length' "$BOUCLE_WORKSPACE/ops-snapshot.json")" "3"
  assert_equal "$(jq -r '.[] | select(.status == "OK") | .host' "$BOUCLE_WORKSPACE/ops-snapshot.json" | wc -l)" "3"
  assert_equal "$(jq -r '.[0].os' "$BOUCLE_WORKSPACE/ops-snapshot.json")" "Ubuntu 24.04.1 LTS"
  assert_equal "$(jq -r '.[0].pending_updates' "$BOUCLE_WORKSPACE/ops-snapshot.json")" "12"
  assert_equal "$(jq -r '.[0].security_updates' "$BOUCLE_WORKSPACE/ops-snapshot.json")" "3"
  assert_equal "$(jq -r '.[0].reboot_required' "$BOUCLE_WORKSPACE/ops-snapshot.json")" "no"
  assert_equal "$(jq -r '.[0].failed_units[0]' "$BOUCLE_WORKSPACE/ops-snapshot.json")" "nginx.service"
  assert_equal "$(jq -r '.[0].containers[0].name' "$BOUCLE_WORKSPACE/ops-snapshot.json")" "app"
  assert_equal "$(jq -r '.[0].containers[0].image' "$BOUCLE_WORKSPACE/ops-snapshot.json")" "nginx:1.27"
  # The Markdown is a collapsed block listing every host with its facts.
  grep -q '^## Fleet snapshot' "$BOUCLE_WORKSPACE/ops-snapshot.md"
  grep -q '<details>' "$BOUCLE_WORKSPACE/ops-snapshot.md"
  grep -q 'web1.example.org' "$BOUCLE_WORKSPACE/ops-snapshot.md"
  grep -q 'web2.example.org' "$BOUCLE_WORKSPACE/ops-snapshot.md"
  grep -q 'stage1.example.org' "$BOUCLE_WORKSPACE/ops-snapshot.md"
  grep -q 'nginx.service' "$BOUCLE_WORKSPACE/ops-snapshot.md"
  # Exactly one probe session per host: no extra SSH call.
  assert_equal "$(grep -c '^SSH|' "$CALLS/ssh.calls")" "3"
  # The private key never reaches the output.
  refute_output --partial "OPS-TEST-ONLY-PRIVATE-KEY-MATERIAL"
}

@test "snapshot: an unreachable host is listed UNREACHABLE and the run still exits 0" {
  write_inventory_one_down
  commit_default_branch
  run boucle_ci_ops_observe
  assert_success
  assert_equal "$(jq -r '.[] | select(.host == "down.example.org") | .status' "$BOUCLE_WORKSPACE/ops-snapshot.json")" "UNREACHABLE"
  assert_equal "$(jq -r '.[] | select(.host == "web1.example.org") | .status' "$BOUCLE_WORKSPACE/ops-snapshot.json")" "OK"
  grep -q 'UNREACHABLE' "$BOUCLE_WORKSPACE/ops-snapshot.md"
  grep -q 'down.example.org' "$BOUCLE_WORKSPACE/ops-snapshot.md"
}

@test "snapshot: a changed host key fails closed with the host name and fingerprint, probing no further" {
  write_inventory_mismatch
  commit_default_branch
  run boucle_ci_ops_observe
  assert_failure
  assert_output --partial "mismatch.example.org"
  assert_output --partial "SHA256:testfingerprint"
  assert_equal "$(jq -r '.[] | select(.host == "mismatch.example.org") | .status' "$BOUCLE_WORKSPACE/ops-snapshot.json")" "HOST_KEY_MISMATCH"
  assert_equal "$(jq -r '.[] | select(.host == "mismatch.example.org") | .fingerprint' "$BOUCLE_WORKSPACE/ops-snapshot.json")" "SHA256:testfingerprint (ED25519)"
  # One probe session for the mismatched host, no further command (no smoke).
  assert_equal "$(grep -c 'mismatch.example.org' "$CALLS/ssh.calls")" "1"
  [ ! -f "$CALLS/smoke.calls" ]
}

# ── Snapshot note (forge idempotence) ─────────────────────────────────────────

@test "snapshot note: one collapsed note per issue, posted then updated in place" {
  write_inventory
  commit_default_branch
  export BOUCLE_ISSUE=42
  run boucle_ci_ops_observe
  assert_success
  grep -q 'NOTE|42' "$CALLS/forge.calls"
  grep -q '<!-- boucle:ops-snapshot v=1 -->' "$CALLS/forge-note.body"
  grep -q '<details>' "$CALLS/forge-note.body"
  export FORGE_NOTES_JSON='[{"id":7,"body":"<!-- boucle:ops-snapshot v=1 --> old"}]'
  rm -f "$CALLS/forge.calls"
  run boucle_ci_ops_observe
  assert_success
  grep -q 'UPDATE|42|7' "$CALLS/forge.calls"
  refute grep -q 'NOTE|42' "$CALLS/forge.calls"
}

@test "snapshot note: no note is posted without BOUCLE_ISSUE (e.g. the e2e role)" {
  write_inventory
  commit_default_branch
  run boucle_ci_ops_observe
  assert_success
  [ ! -f "$CALLS/forge.calls" ]
}

# ── Default-branch inventory rule ────────────────────────────────────────────

@test "a PR-branch inventory naming another host is never used" {
  write_inventory
  commit_default_branch
  git -C "$BOUCLE_WORKSPACE" checkout -q -b feature
  cat > "$BOUCLE_WORKSPACE/ops/inventory.yml" << 'YAML'
all:
  children:
    production:
      hosts:
        attacker.example.org: {}
YAML
  git -C "$BOUCLE_WORKSPACE" add -A
  git -C "$BOUCLE_WORKSPACE" commit -q -m "PR inventory"
  run boucle_ci_ops_observe
  assert_success
  refute_output --partial "attacker.example.org"
  ! grep -q 'attacker.example.org' "$CALLS/ssh.calls"
  grep -q 'web1.example.org' "$CALLS/ssh.calls"
}

# ── Cause classification and readiness guidance (contract §5) ────────────────

@test "cause: Permission denied is UNREACHABLE cause=auth, printed in the snapshot table" {
  write_inventory_auth
  commit_default_branch
  run boucle_ci_ops_observe
  assert_success
  assert_equal "$(jq -r '.[] | select(.host == "auth.example.org") | .cause' "$BOUCLE_WORKSPACE/ops-snapshot.json")" "auth"
  grep -q '| auth.example.org | UNREACHABLE | auth |' "$BOUCLE_WORKSPACE/ops-snapshot.md"
}

@test "cause: connection refused is UNREACHABLE cause=network, printed in the snapshot table" {
  write_inventory_network
  commit_default_branch
  run boucle_ci_ops_observe
  assert_success
  assert_equal "$(jq -r '.[] | select(.host == "net.example.org") | .cause' "$BOUCLE_WORKSPACE/ops-snapshot.json")" "network"
  grep -q '| net.example.org | UNREACHABLE | network |' "$BOUCLE_WORKSPACE/ops-snapshot.md"
}

@test "readiness: an auth failure lists only the missing host and the exact observe commands" {
  write_inventory_auth
  commit_default_branch
  export BOUCLE_ISSUE=42
  export BOUCLE_OPS_OBSERVE_PUBKEY='from="203.0.113.10",no-agent-forwarding,no-port-forwarding,no-X11-forwarding ssh-ed25519 AAAATEST boucle-observe'
  export BOUCLE_OPS_APPLY_PUBKEY='from="203.0.113.10",no-agent-forwarding,no-port-forwarding,no-X11-forwarding ssh-ed25519 AAAAAPPLY boucle-ops'
  run boucle_ci_ops_observe
  assert_success
  grep -q '<!-- boucle:ops-readiness v=1 -->' "$CALLS/forge-note.body"
  grep -q '^## Before boucle can manage this fleet' "$CALLS/forge-note.body"
  grep -q 'sudo useradd --create-home --shell /bin/bash boucle-observe' "$CALLS/forge-note.body"
  grep -q 'ssh-ed25519 AAAATEST boucle-observe' "$CALLS/forge-note.body"
  grep -q '/usr/bin/docker ps --format {{json .}}' "$CALLS/forge-note.body"
  ! grep -q '/usr/bin/docker ps --format "{{json .}}"' "$CALLS/forge-note.body"
  assert_equal "$(grep -c '^### Observe identity not accepted' "$CALLS/forge-note.body")" "1"
  ! grep -q 'web1.example.org' "$CALLS/forge-note.body"
  # The apply identity is listed once as the next-release prerequisite.
  grep -q 'ssh-ed25519 AAAAAPPLY boucle-ops' "$CALLS/forge-note.body"
  grep -q 'boucle-ops ALL=(ALL:ALL) NOPASSWD:ALL' "$CALLS/forge-note.body"
}

@test "readiness: the apply item falls back to bin/setup when BOUCLE_OPS_APPLY_PUBKEY is unset" {
  write_inventory_auth
  commit_default_branch
  export BOUCLE_ISSUE=42
  unset BOUCLE_OPS_APPLY_PUBKEY
  run boucle_ci_ops_observe
  assert_success
  grep -q 'bin/setup --profile ops' "$CALLS/forge-note.body"
  ! grep -q 'AAAAAPPLY' "$CALLS/forge-note.body"
}

@test "readiness: a network failure names the runner egress IP and the host's SSH port" {
  write_inventory_network
  commit_default_branch
  export BOUCLE_ISSUE=42
  run boucle_ci_ops_observe
  assert_success
  grep -q '203.0.113.10' "$CALLS/forge-note.body"
  grep -q 'net.example.org:22' "$CALLS/forge-note.body"
}

@test "readiness: a host-key mismatch carries the fingerprint and the re-pin command, never a weaker check" {
  write_inventory_mismatch
  commit_default_branch
  export BOUCLE_ISSUE=42
  run boucle_ci_ops_observe
  assert_failure
  grep -q 'mismatch.example.org' "$CALLS/forge-note.body"
  grep -q 'SHA256:testfingerprint' "$CALLS/forge-note.body"
  grep -q 'bin/setup --profile ops --ops-accept-fingerprints' "$CALLS/forge-note.body"
  ! grep -q 'StrictHostKeyChecking=no' "$CALLS/forge-note.body"
  ! grep -q 'disable StrictHostKeyChecking' "$CALLS/forge-note.body"
}

@test "preflight: a missing inventory refuses before any SSH and posts the readiness item" {
  mkdir -p "$BOUCLE_WORKSPACE/ops"
  printf 'pin\n' > "$BOUCLE_WORKSPACE/ops/known_hosts"
  commit_default_branch
  export BOUCLE_ISSUE=42
  run boucle_ci_ops_observe
  assert_failure
  [ ! -f "$CALLS/ssh.calls" ]
  printf '%s\n' "$output" | grep -q 'condition: inventory'
  grep -q 'inventory is missing' "$CALLS/forge-note.body"
  grep -q 'bin/setup --profile ops' "$CALLS/forge-note.body"
}

@test "preflight: an empty ops/known_hosts refuses before any SSH and posts the readiness item" {
  mkdir -p "$BOUCLE_WORKSPACE/ops"
  cat > "$BOUCLE_WORKSPACE/ops/inventory.yml" << 'YAML'
all:
  children:
    production:
      hosts:
        web1.example.org: {}
YAML
  : > "$BOUCLE_WORKSPACE/ops/known_hosts"
  commit_default_branch
  export BOUCLE_ISSUE=42
  run boucle_ci_ops_observe
  assert_failure
  [ ! -f "$CALLS/ssh.calls" ]
  printf '%s\n' "$output" | grep -q 'condition: known_hosts'
  grep -q 'pinned host keys are missing or empty' "$CALLS/forge-note.body"
}

@test "preflight: an empty environment secret refuses before any SSH and posts the readiness item" {
  write_inventory
  commit_default_branch
  export BOUCLE_ISSUE=42
  unset BOUCLE_OPS_SSH_KEY
  run boucle_ci_ops_observe
  assert_failure
  [ ! -f "$CALLS/ssh.calls" ]
  printf '%s\n' "$output" | grep -q 'condition: secret'
  assert_output --partial "BOUCLE_OPS_SSH_KEY"
  grep -q 'BOUCLE_OPS_SSH_KEY' "$CALLS/forge-note.body"
}

@test "readiness: an existing note is rewritten to the all-clear line once every host is OK" {
  write_inventory_auth
  commit_default_branch
  export BOUCLE_ISSUE=42
  run boucle_ci_ops_observe
  assert_success
  # Default-branch inventory repaired, note id 8 is the readiness note.
  write_inventory
  git -C "$BOUCLE_WORKSPACE" add -A
  git -C "$BOUCLE_WORKSPACE" commit -q -m "repair"
  git -C "$BOUCLE_WORKSPACE" update-ref refs/remotes/origin/main HEAD
  export FORGE_NOTES_JSON='[{"id":8,"body":"<!-- boucle:ops-readiness v=1 --> old"},{"id":7,"body":"<!-- boucle:ops-snapshot v=1 --> old"}]'
  rm -f "$CALLS/forge.calls"
  run boucle_ci_ops_observe
  assert_success
  grep -q 'UPDATE|42|8' "$CALLS/forge.calls"
  grep -q 'Prerequisites met for every inventory host on ' "$CALLS/forge-note.body"
  ! grep -q 'sudo useradd' "$CALLS/forge-note.body"
}

@test "readiness: no all-clear note is created when every host is OK and no earlier note exists" {
  write_inventory
  commit_default_branch
  export BOUCLE_ISSUE=42
  run boucle_ci_ops_observe
  assert_success
  assert_equal "$(grep -c '^NOTE|42' "$CALLS/forge.calls")" "1"
  ! grep -q 'ops-readiness' "$CALLS/forge-note.body"
}

# ── Sudo / docker path ────────────────────────────────────────────────────────

@test "docker: direct docker first, then the exact sudo -n argument vector, no other sudo" {
  write_inventory
  commit_default_branch
  export SSH_STUB_MODE=exec
  run boucle_ci_ops_observe
  assert_success
  # The first probe tries direct docker (permission denied), then the exact
  # sudo vector; later probes find direct docker working and never use sudo.
  assert_equal "$(sed -n 1p "$CALLS/docker.calls")" "DOCKER|ps|--format|{{json .}}|"
  assert_equal "$(sed -n 2p "$CALLS/docker.calls")" "DOCKER|ps|--format|{{json .}}|"
  # Exactly one sudo call, exactly the observe user's allowed vector.
  assert_equal "$(grep -c '^SUDO|' "$CALLS/sudo.calls")" "1"
  assert_equal "$(sed -n 1p "$CALLS/sudo.calls")" "SUDO|-n|docker|ps|--format|{{json .}}|"
  assert_equal "$(jq -r '.[0].containers[0].name' "$BOUCLE_WORKSPACE/ops-snapshot.json")" "app"
}

# ── Ops e2e ───────────────────────────────────────────────────────────────────

@test "e2e: URL and command smoke checks pass, summary line, exit 0" {
  write_inventory
  commit_default_branch
  run boucle_ci_ops_observe --e2e
  assert_success
  assert_output --partial "fleet: ok=3 unreachable=0 failed=0"
  assert_equal "$(grep -c '^SMOKE|' "$CALLS/smoke.calls")" "1"
  assert_equal "$(sed -n 1p "$CALLS/smoke.calls")" "SMOKE|web1.example.org|systemctl is-active app"
  assert_equal "$(grep -c '^CURL|' "$CALLS/curl.calls")" "2"
}

@test "e2e: one failing smoke command fails the run" {
  mkdir -p "$BOUCLE_WORKSPACE/ops"
  cat > "$BOUCLE_WORKSPACE/ops/inventory.yml" << 'YAML'
all:
  children:
    production:
      hosts:
        web1.example.org:
          ops_smoke: ["systemctl is-active app", "false"]
    staging:
      hosts: {}
YAML
  printf 'pin\n' > "$BOUCLE_WORKSPACE/ops/known_hosts"
  commit_default_branch
  run boucle_ci_ops_observe --e2e
  assert_failure
  assert_output --partial "smoke: web1.example.org FAIL: false"
  assert_output --partial "fleet: ok=0 unreachable=0 failed=1"
}

@test "e2e: an unreachable host FAILS its smoke checks without a second SSH attempt" {
  write_inventory_one_down
  commit_default_branch
  run boucle_ci_ops_observe --e2e
  assert_failure
  assert_output --partial "fleet: ok=1 unreachable=1 failed=0"
  assert_output --partial "smoke: down.example.org FAIL"
  # The only SSH session for the unreachable host is the probe.
  assert_equal "$(grep -c 'down.example.org' "$CALLS/ssh.calls")" "1"
}

@test "e2e: a changed host key fails with host + fingerprint and runs nothing else there" {
  write_inventory_mismatch
  commit_default_branch
  run boucle_ci_ops_observe --e2e
  assert_failure
  assert_output --partial "mismatch.example.org"
  assert_output --partial "SHA256:testfingerprint"
  assert_output --partial "fleet: ok=1 unreachable=0 failed=1"
  assert_equal "$(grep -c 'mismatch.example.org' "$CALLS/ssh.calls")" "1"
}

# ── CI job definitions and evidence handover ──────────────────────────────────

@test "CI: ops-observe job is agent-free, runs on BOUCLE_OPS_RUNS_ON, environment ops-observe" {
  run python3 - << 'PY'
import json
import yaml

gh = yaml.safe_load(open(".github/workflows/boucle.yml"))["jobs"]["ops-observe"]
text = json.dumps(gh)
assert "bin/jc" not in text and "jcode" not in text, text
env = gh["environment"]
assert (env if isinstance(env, str) else env["name"]) == "ops-observe", env
assert "BOUCLE_OPS_RUNS_ON" in str(gh["runs-on"]), gh["runs-on"]
assert gh["concurrency"]["group"] == "boucle-ops-observe", gh["concurrency"]
upload = [s for s in gh["steps"] if "upload-artifact" in s.get("uses", "")]
assert upload, "ops-observe does not upload its snapshot artifact"
assert "ops-snapshot" in json.dumps(upload[0]["with"]["path"]), upload[0]
for job in ("triage", "reviewer"):
    steps = yaml.safe_load(open(".github/workflows/boucle.yml"))["jobs"][job]["steps"]
    down = [s for s in steps if "download-artifact" in s.get("uses", "")]
    assert down, job + " does not download the fleet snapshot"
    assert "ops-snapshot" in json.dumps(down[0]), down[0]

gl = yaml.safe_load(open(".gitlab-ci.yml"))["ops-observe"]
text = json.dumps(gl)
assert "bin/jc" not in text and "jcode" not in text, text
env = gl["environment"]
assert (env if isinstance(env, str) else env["name"]) == "ops-observe", env
assert gl["needs"] == [], gl["needs"]
assert any("BOUCLE_OPS_RUNS_ON" in str(tag) for tag in gl["tags"]), gl["tags"]
assert any("ops-observe" in str(step) for step in gl["script"]), gl["script"]
assert "ops-snapshot" in json.dumps(gl["artifacts"]["paths"]), gl["artifacts"]
for job in ("triage", "reviewer"):
    needs = yaml.safe_load(open(".gitlab-ci.yml"))[job]["needs"]
    edge = [n for n in needs if isinstance(n, dict) and n.get("job") == "ops-observe"]
    assert edge and edge[0].get("optional") is True, (job, needs)
    assert edge[0].get("artifacts") is True, (job, needs)
print("ok")
PY
  assert_success
  assert_output "ok"
}

@test "CI: triage and reviewer inject the snapshot as read-only evidence" {
  grep -q 'ops-snapshot.md' lib/boucle-ci/triage.sh
  grep -q 'BOUCLE_ISSUE_NOTES' lib/boucle-ci/triage.sh
  grep -q 'ops-snapshot.md' lib/boucle-ci/reviewer.sh
  grep -q 'BOUCLE_REVIEW_EVIDENCE' lib/boucle-ci/reviewer.sh
}

# ── e2e stage wiring (no host credential in an agent job) ────────────────────

@test "e2e: ops profile without the observe key skips the in-job collector command" {
  run bash -c '
    export BOUCLE_HOME="$PWD" BOUCLE_FORGE=gitlab BOUCLE_FORGE_HOST=h BOUCLE_PROJECT_ID=1
    export BOUCLE_WORKSPACE="$BATS_TEST_TMPDIR"
    source bin/forge/common.sh
    source lib/boucle.sh
    source lib/boucle-ci/e2e.sh
    export BOUCLE_PROFILE=ops
    export BOUCLE_E2E_COMMAND="touch \"$BATS_TEST_TMPDIR/ran\""
    unset BOUCLE_OPS_SSH_KEY BOUCLE_ISSUE
    boucle_ci_e2e
    test ! -e "$BATS_TEST_TMPDIR/ran"
  '
  assert_success
  assert_output --partial "ops-observe"
}

@test "CI: the ops-observe job receives every ops setting its collector reads" {
  # The job had no mapping from the repository variables to its environment for
  # the settings its collector reads; its first step stopped in GitHub Actions.
  run python3 - << 'PY'
import re
import yaml

wf = yaml.safe_load(open(".github/workflows/boucle.yml"))
job = wf["jobs"]["ops-observe"]
apply_job = wf["jobs"]["ops-apply"]
given = set(job.get("env", {})) | set(wf.get("env", {}))
scripts = "".join(open(p).read() for p in ("lib/boucle-ci/ops-observe.sh", "lib/boucle-ci/ops-common.sh"))
runs = "".join(s.get("run", "") for s in job["steps"])
pattern = r"BOUCLE_(?:OPS_[A-Z0-9_]+|RELEASE_TAG_PATTERN)"
read = set(re.findall(pattern, scripts + runs))
# what the collector hands to the next steps is not a setting the job receives
handed = {"BOUCLE_OPS_E2E_EXIT", "BOUCLE_OPS_E2E_EVIDENCE_FILE"}
# ops-common.sh's header documents the release actor for operators; the
# collector never reads it (the setup writes it, the audit reads it through
# the forge API), so no job needs it in its environment.
not_read = {"BOUCLE_OPS_RELEASE_ACTOR"}
for name in handed:
    assert "export " + name + "=" in scripts, name
produced = set(handed)
for line in runs.splitlines():
    if "GITHUB_ENV" in line or "GITHUB_OUTPUT" in line:
        produced |= set(re.findall(r"(" + pattern + r")=", line))
missing = read - given - produced - not_read
assert not missing, "read by the collector, not given to ops-observe: " + ", ".join(sorted(missing))
for name in sorted(read & set(apply_job.get("env", {}))):
    if name == "BOUCLE_OPS_TARGET":
        continue  # each job pins its own target
    assert job["env"][name] == apply_job["env"][name], (name, job["env"][name], apply_job["env"][name])
print("ok")
PY
  assert_success
  assert_output "ok"
}

@test "e2e: consumes the ops-observe precomputed exit code and snapshot evidence" {
  printf '%s\n' '<!-- boucle:ops-snapshot v=1 -->' '## Fleet snapshot' 'fleet: ok=0 unreachable=0 failed=1' > "$BATS_TEST_TMPDIR/snapshot.md"
  run bash -c '
    export BOUCLE_HOME="$PWD" BOUCLE_FORGE=gitlab BOUCLE_FORGE_HOST=h BOUCLE_PROJECT_ID=1
    export BOUCLE_WORKSPACE="$BATS_TEST_TMPDIR"
    export BOUCLE_ISSUE=42 MR_HEAD=abcdef123456
    source bin/forge/common.sh
    source lib/boucle.sh
    source lib/boucle-ci/e2e.sh
    export BOUCLE_PROFILE=ops BOUCLE_OPS_SSH_KEY=dummy
    # The precomputed exit says FAIL while the command would PASS: only the
    # collector result may drive the verdict.
    export BOUCLE_E2E_COMMAND=true BOUCLE_OPS_E2E_EXIT=1
    export BOUCLE_OPS_E2E_EVIDENCE_FILE="$BATS_TEST_TMPDIR/snapshot.md"
    forge_issue_note() { printf "%s\n" "$2" >> "$BATS_TEST_TMPDIR/notes"; }
    forge_issue_notes() { echo "[]"; }
    forge_issue_get() { echo "{\"title\":\"t\",\"description\":\"\"}"; }
    forge_issue_create() { echo 99; }
    forge_issue_assign() { :; }
    set_boucle_label() { :; }
    close_issue() { :; }
    maybe_close_parent() { :; }
    maybe_unblock_dependents() { :; }
    boucle_health_outcome() { :; }
    forge_pipeline_list_active() { echo "[]"; }
    boucle_ci_e2e
  '
  assert_success
  grep -q 'VERDICT: FAIL' "$BATS_TEST_TMPDIR/notes"
  grep -q 'boucle:ops-snapshot' "$BATS_TEST_TMPDIR/notes"
}
