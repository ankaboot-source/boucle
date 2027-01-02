#!/usr/bin/env bats
# test/ops-posture.bats — the patch-status gate, the container-version watch
# and the baseline posture advisories (#475).
#
# Pins the contract: the gate is OFF by default and byte-identical to #191's
# behaviour, an unreadable fact is a finding that READS `unknown` and never a
# silent pass, the version watch never claims a version is current without a
# hook, the report is ONE unlabelled issue updated in place, and the baseline
# posture items are ADVISORY — `ops-apply` is never gated on them.
#
# The static section reads bin/setup and lib/boucle.sh: the schedule templates
# are installed where the engine actually looks, never into the engine
# submodule, and an operator's own choices survive a re-run.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  REPO="$BATS_TEST_DIRNAME/.."
  TMP="$BATS_TEST_TMPDIR"
  mkdir -p "$TMP/bin" "$TMP/ws"

  # shellcheck disable=SC1091
  source "$REPO/lib/boucle-ci/ops-posture.sh"
  # The security battery lives in ops-verify.sh; without it the SEC-* tests
  # would run against a missing function (exit 127) and every "no finding"
  # assertion would pass for the wrong reason.
  # shellcheck disable=SC1091
  source "$REPO/lib/boucle-ci/ops-common.sh"
  # shellcheck disable=SC1091
  source "$REPO/lib/boucle-ci/ops-verify.sh"

  unset BOUCLE_OPS_MAX_SECURITY_UPDATES BOUCLE_OPS_MAX_REBOOT_PENDING_DAYS
  unset BOUCLE_OPS_MAX_VERSIONS_BEHIND BOUCLE_OPS_VERSION_CMD
  export BOUCLE_WORKSPACE="$TMP/ws"
  SNAP="$TMP/ws/ops-snapshot.json"
}

# ── Fixtures ────────────────────────────────────────────────────────────────

# write_snapshot — one OK host, 18 pending security updates, no reboot, no
# failed unit, one container, clean posture. Individual tests override the
# fields they are about with write_snapshot_custom.
write_snapshot() {
  cat > "$SNAP" << 'JSON'
[
  {
    "host": "web1.example.org", "group": "production", "status": "OK",
    "cause": "", "os": "Ubuntu 24.04.1 LTS", "kernel": "6.8.0",
    "pending_updates": "42", "security_updates": "18",
    "reboot_required": "no", "reboot_since": null,
    "posture": {"unattended_updates": "yes", "firewall": "yes",
                "permit_root_login": "no", "password_auth": "no"},
    "failed_units": [],
    "containers": [{"name": "app", "image": "registry.example.com/acme/app:1.2.3", "status": "Up"}],
    "fingerprint": "ff", "observed_at": "2027-01-02T00:00:00Z",
    "collector_version": "1"
  }
]
JSON
}

# ── Syntax ──────────────────────────────────────────────────────────────────

@test "lib/boucle-ci/ops-posture.sh parses without syntax error" {
  run bash -n "$REPO/lib/boucle-ci/ops-posture.sh"
  assert_success
}

# ── AC1: the gate is OFF by default ─────────────────────────────────────────

@test "posture gate: unset BOUCLE_OPS_MAX_SECURITY_UPDATES keeps the gate off" {
  run ops_posture_gate_enabled
  assert_failure
}

@test "posture gate: 0 keeps the gate off — the opt-out is not the strictest setting" {
  export BOUCLE_OPS_MAX_SECURITY_UPDATES=0
  run ops_posture_gate_enabled
  assert_failure
}

@test "posture gate: a non-numeric threshold keeps the gate off instead of crashing" {
  export BOUCLE_OPS_MAX_SECURITY_UPDATES="soon"
  run ops_posture_gate_enabled
  assert_failure
}

@test "posture gate: a positive threshold turns the gate on" {
  export BOUCLE_OPS_MAX_SECURITY_UPDATES=5
  run ops_posture_gate_enabled
  assert_success
}

@test "AC1: with the gate off, the gate creates no issue at all" {
  write_snapshot
  export BOUCLE_OPS_MAX_SECURITY_UPDATES=0
  run bash -c "
    source '$REPO/lib/boucle-ci/ops-posture.sh'
    forge_issue_list_all() { printf '[]'; }
    forge_issue_create() { printf 'CREATED' > '$TMP/created'; echo 91; }
    ops_posture_gate '$SNAP'
  "
  assert_success
  [ ! -f "$TMP/created" ] || fail "the gate created an issue while it was off"
}

# ── AC2: a host over the threshold is a finding naming host and count ───────

@test "AC2: a host at 18 security updates is a finding naming the host and the count" {
  write_snapshot
  export BOUCLE_OPS_MAX_SECURITY_UPDATES=5
  run ops_posture_patch_findings "$SNAP"
  assert_success
  assert_output --partial "web1.example.org"
  assert_output --partial "security_updates"
  assert_output --partial "18 pending security updates (threshold 5)"
}

@test "a host below the threshold produces no security-update finding" {
  write_snapshot
  export BOUCLE_OPS_MAX_SECURITY_UPDATES=50
  run ops_posture_patch_findings "$SNAP"
  assert_success
  refute_output --partial "pending security updates"
}

# ── AC4: an unreadable count reads `unknown` and is still a finding ─────────

@test "AC4: security_updates '-' is a finding that reads unknown, never a silent pass" {
  sed 's/"security_updates": "18"/"security_updates": "-"/' > "$SNAP" << 'JSON'
[
  {
    "host": "web1.example.org", "group": "production", "status": "OK",
    "cause": "", "os": "Ubuntu", "kernel": "6.8.0",
    "pending_updates": "42", "security_updates": "18",
    "reboot_required": "no", "reboot_since": null,
    "posture": {}, "failed_units": [], "containers": [],
    "fingerprint": "ff", "observed_at": "2027-01-02T00:00:00Z",
    "collector_version": "1"
  }
]
JSON
  export BOUCLE_OPS_MAX_SECURITY_UPDATES=5
  run ops_posture_patch_findings "$SNAP"
  assert_success
  assert_output --partial "unknown"
  assert_output --partial "web1.example.org"
}

@test "a host that is not OK carries no posture finding — the readiness note owns it" {
  cat > "$SNAP" << 'JSON'
[
  {
    "host": "down.example.org", "group": "production", "status": "UNREACHABLE",
    "cause": "timeout", "os": null, "kernel": null,
    "pending_updates": null, "security_updates": null,
    "reboot_required": null, "reboot_since": null,
    "posture": {}, "failed_units": [], "containers": [],
    "fingerprint": "", "observed_at": "2027-01-02T00:00:00Z",
    "collector_version": "1"
  }
]
JSON
  export BOUCLE_OPS_MAX_SECURITY_UPDATES=5
  run ops_posture_patch_findings "$SNAP"
  assert_success
  assert_output ""
}

# ── Reboot pending ──────────────────────────────────────────────────────────

@test "a reboot pending longer than the max is a finding naming the age" {
  local old
  old=$(($(date -u +%s) - 30 * 86400))
  cat > "$SNAP" << JSON
[
  {
    "host": "web1.example.org", "group": "production", "status": "OK",
    "cause": "", "os": "Ubuntu", "kernel": "6.8.0",
    "pending_updates": "0", "security_updates": "0",
    "reboot_required": "yes", "reboot_since": ${old},
    "posture": {}, "failed_units": [], "containers": [],
    "fingerprint": "ff", "observed_at": "2027-01-02T00:00:00Z",
    "collector_version": "1"
  }
]
JSON
  export BOUCLE_OPS_MAX_SECURITY_UPDATES=5
  export BOUCLE_OPS_MAX_REBOOT_PENDING_DAYS=7
  run ops_posture_patch_findings "$SNAP"
  assert_success
  assert_output --partial "reboot_pending"
  assert_output --partial "max 7"
}

@test "a reboot pending with no timestamp says the age is unknown, never invents one" {
  cat > "$SNAP" << 'JSON'
[
  {
    "host": "web1.example.org", "group": "production", "status": "OK",
    "cause": "", "os": "Ubuntu", "kernel": "6.8.0",
    "pending_updates": "0", "security_updates": "0",
    "reboot_required": "yes", "reboot_since": null,
    "posture": {}, "failed_units": [], "containers": [],
    "fingerprint": "ff", "observed_at": "2027-01-02T00:00:00Z",
    "collector_version": "1"
  }
]
JSON
  export BOUCLE_OPS_MAX_SECURITY_UPDATES=5
  run ops_posture_patch_findings "$SNAP"
  assert_success
  assert_output --partial "pending age unknown"
}

@test "a failed unit is a finding naming the unit" {
  cat > "$SNAP" << 'JSON'
[
  {
    "host": "web1.example.org", "group": "production", "status": "OK",
    "cause": "", "os": "Ubuntu", "kernel": "6.8.0",
    "pending_updates": "0", "security_updates": "0",
    "reboot_required": "no", "reboot_since": null,
    "posture": {}, "failed_units": ["nginx.service"], "containers": [],
    "fingerprint": "ff", "observed_at": "2027-01-02T00:00:00Z",
    "collector_version": "1"
  }
]
JSON
  export BOUCLE_OPS_MAX_SECURITY_UPDATES=5
  run ops_posture_patch_findings "$SNAP"
  assert_success
  assert_output --partial "failed_units"
  assert_output --partial "nginx.service"
}

# ── AC5: no version hook ⇒ `unwatched`, never a fabricated "up to date" ─────

@test "AC5: with no BOUCLE_OPS_VERSION_CMD every container row reads unwatched" {
  write_snapshot
  run ops_posture_version_rows "$SNAP"
  assert_success
  assert_output --partial "registry.example.com/acme/app:1.2.3"
  assert_output --partial "unwatched"
}

@test "an unwatched row is never a version finding — the gate claims nothing" {
  write_snapshot
  local rows
  rows="$(ops_posture_version_rows "$SNAP")"
  run ops_posture_version_findings "$rows"
  assert_success
  assert_output ""
}

@test "a hook answering a bare integer sets the releases-behind count" {
  write_snapshot
  export BOUCLE_OPS_VERSION_CMD='printf "3\n"'
  run ops_posture_version_rows "$SNAP"
  assert_success
  assert_output --partial "3"
}

@test "a hook that does not answer a bare integer reads unknown, never a number" {
  write_snapshot
  export BOUCLE_OPS_VERSION_CMD='printf "probably fine\n"'
  run ops_posture_version_rows "$SNAP"
  assert_success
  assert_output --partial "unknown"
}

@test "a hook receives the running image reference as its first argument" {
  write_snapshot
  export BOUCLE_OPS_VERSION_CMD="printf '%s\n' \"\$1\" > '$TMP/hook-arg'; printf '0\n'"
  run ops_posture_version_rows "$SNAP"
  assert_success
  run cat "$TMP/hook-arg"
  assert_output "registry.example.com/acme/app:1.2.3"
}

@test "a container more releases behind than the max is a finding" {
  write_snapshot
  export BOUCLE_OPS_VERSION_CMD='printf "4\n"'
  export BOUCLE_OPS_MAX_VERSIONS_BEHIND=1
  local rows
  rows="$(ops_posture_version_rows "$SNAP")"
  run ops_posture_version_findings "$rows"
  assert_success
  assert_output --partial "version_behind"
  assert_output --partial "4 releases behind"
}

@test "a container within the max is not a version finding" {
  write_snapshot
  export BOUCLE_OPS_VERSION_CMD='printf "1\n"'
  export BOUCLE_OPS_MAX_VERSIONS_BEHIND=3
  local rows
  rows="$(ops_posture_version_rows "$SNAP")"
  run ops_posture_version_findings "$rows"
  assert_success
  assert_output ""
}

# ── AC2/AC3: ONE unlabelled report issue, updated in place ──────────────────

@test "AC2: findings publish ONE issue carrying the marker and no boucle label" {
  write_snapshot
  export BOUCLE_OPS_MAX_SECURITY_UPDATES=5
  run bash -c "
    source '$REPO/lib/boucle-ci/ops-posture.sh'
    forge_issue_list_all() { printf '[]'; }
    forge_issue_get() { printf '{}'; }
    forge_issue_update() { printf 'UPDATED' > '$TMP/updated'; }
    forge_issue_create() {
      printf '%s' \"\$#\" > '$TMP/create_argc'
      printf '%s' \"\$2\" > '$TMP/create_body'
      echo 91
    }
    ops_posture_gate '$SNAP'
  "
  assert_success
  run cat "$TMP/create_argc"
  assert_output "2"
  run cat "$TMP/create_body"
  assert_output --partial "<!-- boucle:ops-posture v=1 -->"
  assert_output --partial "web1.example.org"
  assert_output --partial "18 pending security updates"
  refute_output --partial "boucle:triage"
}

@test "AC3: a second sweep updates the same issue in place — no duplicate issue" {
  write_snapshot
  export BOUCLE_OPS_MAX_SECURITY_UPDATES=5
  run bash -c "
    source '$REPO/lib/boucle-ci/ops-posture.sh'
    forge_issue_list_all() {
      printf '%s' '[{\"number\": 91, \"body\": \"<!-- boucle:ops-posture v=1 --> stale\"}]'
    }
    forge_issue_get() { printf '%s' '{\"body\": \"<!-- boucle:ops-posture v=1 --> stale\"}'; }
    forge_issue_update() { printf '%s' \"\$1\" > '$TMP/updated_iid'; }
    forge_issue_create() { printf 'CREATED' > '$TMP/created'; echo 92; }
    ops_posture_gate '$SNAP'
  "
  assert_success
  [ ! -f "$TMP/created" ] || fail "a second sweep created a duplicate report issue"
  run cat "$TMP/updated_iid"
  assert_output "91"
}

@test "no findings and no earlier report: the gate stays silent" {
  cat > "$SNAP" << 'JSON'
[
  {
    "host": "web1.example.org", "group": "production", "status": "OK",
    "cause": "", "os": "Ubuntu", "kernel": "6.8.0",
    "pending_updates": "0", "security_updates": "0",
    "reboot_required": "no", "reboot_since": null,
    "posture": {}, "failed_units": [], "containers": [],
    "fingerprint": "ff", "observed_at": "2027-01-02T00:00:00Z",
    "collector_version": "1"
  }
]
JSON
  export BOUCLE_OPS_MAX_SECURITY_UPDATES=5
  run bash -c "
    source '$REPO/lib/boucle-ci/ops-posture.sh'
    forge_issue_list_all() { printf '[]'; }
    forge_issue_create() { printf 'CREATED' > '$TMP/created'; echo 91; }
    ops_posture_gate '$SNAP'
  "
  assert_success
  [ ! -f "$TMP/created" ] || fail "the gate created an issue with nothing to report"
}

# ── AC9: baseline posture is ADVISORY, never a blocker ──────────────────────

@test "AC9: PermitRootLogin yes is a readiness advisory carrying the remediation" {
  cat > "$SNAP" << 'JSON'
[
  {
    "host": "web1.example.org", "group": "production", "status": "OK",
    "cause": "", "os": "Ubuntu", "kernel": "6.8.0",
    "pending_updates": "0", "security_updates": "0",
    "reboot_required": "no", "reboot_since": null,
    "posture": {"unattended_updates": "yes", "firewall": "yes",
                "permit_root_login": "yes", "password_auth": "no"},
    "failed_units": [], "containers": [],
    "fingerprint": "ff", "observed_at": "2027-01-02T00:00:00Z",
    "collector_version": "1"
  }
]
JSON
  run ops_posture_readiness_section "$SNAP"
  assert_success
  assert_output --partial "Baseline posture advisories"
  assert_output --partial "Advisory only"
  assert_output --partial "permit_root_login"
  assert_output --partial "PermitRootLogin no"
  assert_output --partial "web1.example.org"
}

@test "an unreadable posture fact stays silent — unknown is not an all-clear finding" {
  cat > "$SNAP" << 'JSON'
[
  {
    "host": "web1.example.org", "group": "production", "status": "OK",
    "cause": "", "os": "Ubuntu", "kernel": "6.8.0",
    "pending_updates": "0", "security_updates": "0",
    "reboot_required": "no", "reboot_since": null,
    "posture": {"unattended_updates": "unknown", "firewall": "unknown",
                "permit_root_login": "unknown", "password_auth": "unknown"},
    "failed_units": [], "containers": [],
    "fingerprint": "ff", "observed_at": "2027-01-02T00:00:00Z",
    "collector_version": "1"
  }
]
JSON
  run ops_posture_readiness_section "$SNAP"
  assert_success
  assert_output ""
}

@test "AC9: ops-apply is not gated on any posture fact" {
  run grep -c 'ops_posture' "$REPO/lib/boucle-ci/ops-apply.sh"
  assert_output "0"
}

@test "the posture gate never changes the observe exit code" {
  run grep -c 'ops_posture_gate "${snapshot_json}" || true' "$REPO/lib/boucle-ci/ops-observe.sh"
  assert_output "1"
}

# ── AC6 (static): the schedules land where the engine looks ─────────────────

@test "AC6: bin/setup installs the ops schedule presets where the engine reads" {
  run grep -c 'BOUCLE_WORKSPACE:-\.}/\.boucle-schedules' "$REPO/bin/setup"
  assert_output "1"
}

@test "AC6: bin/setup NEVER installs a schedule into the engine submodule" {
  run bash -c "grep -n 'boucle/schedules' '$REPO/bin/setup' | grep -v '^[0-9]*:#' | wc -l"
  assert_output "0"
}

@test "AC6: BOUCLE_SCHEDULES_ENABLED is written only when absent (an explicit false survives)" {
  run grep -c 'setup_var_exists BOUCLE_SCHEDULES_ENABLED' "$REPO/bin/setup"
  assert_output "1"
}

@test "AC6: an existing schedule template is never clobbered" {
  run bash -c "sed -n '/^ops_install_schedule_presets()/,/^}/p' '$REPO/bin/setup' | grep -c 'not clobbered'"
  assert_output "1"
}

@test "the schedule engine reads the tracked directory with the legacy fallback" {
  # Code lines only: the comment above the assignment names both paths too.
  run bash -c "sed -n '/^boucle_schedules_run()/,/A cron must never/p' '$REPO/lib/boucle.sh' | grep -v '^[[:space:]]*#' | grep -c 'boucle-schedules'"
  assert_output "1"
  run bash -c "sed -n '/^boucle_schedules_run()/,/A cron must never/p' '$REPO/lib/boucle.sh' | grep -v '^[[:space:]]*#' | grep -c 'boucle-state/schedules'"
  assert_output "1"
}

# ── AC7/AC8: the ops-verify security battery ────────────────────────────────

@test "AC7: an image pinned to :latest is a SEC-1 finding" {
  printf -- '- name: app\n  image: registry.example.com/acme/app:latest\n' > "$TMP/ws/compose.yml"
  run ops_security_scan_file "$TMP/ws/compose.yml"
  assert_success
  assert_output --partial "SEC-1"
  assert_output --partial ":latest"
}

@test "an untagged image reference is a SEC-1 finding" {
  printf -- '- name: app\n  image: registry.example.com/acme/app\n' > "$TMP/ws/compose.yml"
  run ops_security_scan_file "$TMP/ws/compose.yml"
  assert_success
  assert_output --partial "SEC-1"
  assert_output --partial "untagged"
}

@test "an explicitly tagged image is not a finding" {
  printf -- '- name: app\n  image: registry.example.com/acme/app:1.2.3\n' > "$TMP/ws/compose.yml"
  run ops_security_scan_file "$TMP/ws/compose.yml"
  assert_success
  assert_output ""
}

@test "a Jinja-templated image reference is never guessed at" {
  printf -- '- name: app\n  image: "{{ app_image }}"\n' > "$TMP/ws/compose.yml"
  run ops_security_scan_file "$TMP/ws/compose.yml"
  assert_success
  assert_output ""
}

@test "validate_certs: false is a SEC-2 finding carrying its justification token" {
  printf -- '- name: fetch\n  get_url:\n    validate_certs: false\n' > "$TMP/ws/task.yml"
  run ops_security_scan_file "$TMP/ws/task.yml"
  assert_success
  assert_output --partial "SEC-2"
  assert_output --partial "validate_certs"
}

@test "a world-writable numeric mode is a SEC-5 finding" {
  printf -- '- name: drop\n  copy:\n    mode: "0666"\n' > "$TMP/ws/task.yml"
  run ops_security_scan_file "$TMP/ws/task.yml"
  assert_success
  assert_output --partial "SEC-5"
}

@test "a non-world-writable mode is not a finding" {
  printf -- '- name: drop\n  copy:\n    mode: "0644"\n' > "$TMP/ws/task.yml"
  run ops_security_scan_file "$TMP/ws/task.yml"
  assert_success
  assert_output ""
}

@test "AC7: the battery FAILS the stage on a :latest pin" {
  printf -- '- name: app\n  image: registry.example.com/acme/app:latest\n' > "$TMP/ws/compose.yml"
  run bash -c "
    cd '$TMP/ws'
    source '$REPO/lib/boucle-ci/ops-verify.sh'
    export CI_MERGE_REQUEST_IID=7
    forge_mr_get() { printf '%s' '{\"description\": \"a normal bump\"}'; }
    forge_mr_changed_paths() { printf 'compose.yml\n'; }
    ops_verify_security_battery
  "
  assert_failure
  assert_output --partial "OPS-VERIFY: security FAIL"
}

@test "AC8: a validate_certs exception named in the MR description is UNCERTAIN, not FAIL" {
  printf -- '- name: fetch\n  get_url:\n    validate_certs: false\n' > "$TMP/ws/task.yml"
  run bash -c "
    cd '$TMP/ws'
    source '$REPO/lib/boucle-ci/ops-verify.sh'
    export CI_MERGE_REQUEST_IID=7
    forge_mr_get() { printf '%s' '{\"description\": \"The appliance ships a self-signed cert, so validate_certs stays off here.\"}'; }
    forge_mr_changed_paths() { printf 'task.yml\n'; }
    ops_verify_security_battery
  "
  assert_success
  assert_output --partial "OPS-VERIFY: security UNCERTAIN"
  refute_output --partial "OPS-VERIFY: security FAIL"
}

@test "the same exception with no justification in the description FAILS" {
  printf -- '- name: fetch\n  get_url:\n    validate_certs: false\n' > "$TMP/ws/task.yml"
  run bash -c "
    cd '$TMP/ws'
    source '$REPO/lib/boucle-ci/ops-verify.sh'
    export CI_MERGE_REQUEST_IID=7
    forge_mr_get() { printf '%s' '{\"description\": \"bump the role\"}'; }
    forge_mr_changed_paths() { printf 'task.yml\n'; }
    ops_verify_security_battery
  "
  assert_failure
  assert_output --partial "OPS-VERIFY: security FAIL"
}

@test "a clean MR passes the battery and says what it scanned" {
  printf -- '- name: app\n  image: registry.example.com/acme/app:1.2.3\n' > "$TMP/ws/compose.yml"
  run bash -c "
    cd '$TMP/ws'
    source '$REPO/lib/boucle-ci/ops-verify.sh'
    export CI_MERGE_REQUEST_IID=7
    forge_mr_get() { printf '%s' '{\"description\": \"bump\"}'; }
    forge_mr_changed_paths() { printf 'compose.yml\n'; }
    ops_verify_security_battery
  "
  assert_success
  assert_output --partial "OPS-VERIFY: security PASS"
}

@test "no MR context is UNCERTAIN, never a PASS the reviewer could lean on" {
  run bash -c "
    cd '$TMP/ws'
    source '$REPO/lib/boucle-ci/ops-verify.sh'
    unset CI_MERGE_REQUEST_IID GITHUB_REF
    ops_verify_security_battery
  "
  assert_success
  assert_output --partial "OPS-VERIFY: security UNCERTAIN"
  refute_output --partial "security PASS"
}

@test "a path the MR deleted is skipped, never a finding about a missing file" {
  run bash -c "
    cd '$TMP/ws'
    source '$REPO/lib/boucle-ci/ops-verify.sh'
    export CI_MERGE_REQUEST_IID=7
    forge_mr_get() { printf '%s' '{\"description\": \"drop the old role\"}'; }
    forge_mr_changed_paths() { printf 'roles/gone/tasks/main.yml\n'; }
    ops_verify_security_battery
  "
  assert_success
  assert_output --partial "OPS-VERIFY: security PASS"
}

# ── Operator surfaces ───────────────────────────────────────────────────────

@test "doctor --audit: no snapshot yet is an advisory naming how to get one" {
  rm -f "$SNAP"
  run ops_posture_audit_findings
  assert_success
  assert_output --partial "ADVISORY"
  assert_output --partial "ops-observe"
}

@test "doctor --audit: every posture finding is ADVISORY, never a blocker" {
  cat > "$SNAP" << 'JSON'
[
  {
    "host": "web1.example.org", "group": "production", "status": "OK",
    "cause": "", "os": "Ubuntu", "kernel": "6.8.0",
    "pending_updates": "0", "security_updates": "0",
    "reboot_required": "no", "reboot_since": null,
    "posture": {"unattended_updates": "no", "firewall": "no",
                "permit_root_login": "yes", "password_auth": "yes"},
    "failed_units": [], "containers": [],
    "fingerprint": "ff", "observed_at": "2027-01-02T00:00:00Z",
    "collector_version": "1"
  }
]
JSON
  run ops_posture_audit_findings
  assert_success
  assert_output --partial "ADVISORY"
  refute_output --partial "BLOCKER"
}
