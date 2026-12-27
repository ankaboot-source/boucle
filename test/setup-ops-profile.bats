#!/usr/bin/env bats
# shellcheck disable=SC2154 # BATS_TEST_DIRNAME is set by bats at runtime
# test/setup-ops-profile.bats — the fail-closed fleet profile (#203).
#
# bin/setup has no BASH_SOURCE guard. The pure renderer and the key/sudoers
# formatters are extracted with awk (same technique as
# test/setup-infra-profile.bats); the CLI gates run in a scratch consumer
# directory with stub forge binaries on PATH, so no network or real project
# is touched.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  REPO="$BATS_TEST_DIRNAME/.."
  SETUP="$REPO/bin/setup"
}

# render <profile> [extra args...]
render() {
  # shellcheck source=/dev/null
  source <(awk 'BEGIN{p=0} /^render_root_shim\(\) \{/{p=1; print; next} p==1 && /^\}/{print; p=0; next} p==1{print}' "$SETUP")
  render_root_shim \
    "https://raw.githubusercontent.com/ankaboot-source/boucle/abc123/.gitlab-ci.yml" \
    "gitlab.example.com" "$@"
}

# ops_helpers — load the shared pure helpers under test.
ops_helpers() {
  # shellcheck source=/dev/null
  source "$REPO/lib/boucle-ci/ops-common.sh"
  # shellcheck source=/dev/null
  source <(awk 'BEGIN{p=0} /^(ops_authorized_key_line|ops_sudoers_line|ops_inventory_template)\(\) \{/{p=1} p==1{print} p==1 && /^\}/{p=0}' "$REPO/lib/boucle-ci/doctor.sh")
}

# ── Ops shim: infra preset plus the ops contract ────────────────────────

@test "render_root_shim ops keeps the exact infra preset" {
  run render ops "" "bash bin/boucle-ci ops-observe --e2e" true \
    ops-runner 203.0.113.10 ops/inventory.yml ops/known_hosts boucle-observe boucle-ops 'v*'
  assert_success
  assert_output --partial 'BOUCLE_PROFILE: "ops"'
  assert_output --partial 'BOUCLE_DEPLOY_MODE: "external"'
  assert_output --partial 'BOUCLE_REVIEW_MODE: "diff"'
  assert_output --partial "BOUCLE_E2E_COMMAND: 'bash bin/boucle-ci ops-observe --e2e'"
  assert_output --partial 'BOUCLE_BUILD_CMD: "true"'
  assert_output --partial 'BOUCLE_UPDATE_DISABLE: "true"'
  assert_output --partial "inherit:"
  assert_output --partial "default: false"
}

@test "render_root_shim ops emits the ops runner, inventory and release contract" {
  run render ops "" "bash bin/boucle-ci ops-observe --e2e" true \
    ops-runner 203.0.113.10 ops/inventory.yml ops/known_hosts boucle-observe boucle-ops 'v*'
  assert_success
  assert_output --partial 'BOUCLE_AUTOMERGE_ENABLED: "false"'
  assert_output --partial 'BOUCLE_OPS_RUNS_ON: "ops-runner"'
  assert_output --partial 'BOUCLE_OPS_RUNNER_IP: "203.0.113.10"'
  assert_output --partial 'BOUCLE_OPS_INVENTORY: "ops/inventory.yml"'
  assert_output --partial 'BOUCLE_OPS_KNOWN_HOSTS: "ops/known_hosts"'
  assert_output --partial 'BOUCLE_OPS_OBSERVE_USER: "boucle-observe"'
  assert_output --partial 'BOUCLE_OPS_APPLY_USER: "boucle-ops"'
  assert_output --partial 'BOUCLE_RELEASE_TAG_PATTERN: "v*"'
  assert_output --partial 'BOUCLE_DEPLOY_TRIGGER: "release"'
  refute_line --regexp '^[[:space:]]*image:'
}

@test "render_root_shim ops keeps the neutral build command (no remote ansible --check)" {
  run render ops "" "bash bin/boucle-ci ops-observe --e2e" true \
    ops-runner 203.0.113.10 ops/inventory.yml ops/known_hosts boucle-observe boucle-ops 'v*'
  assert_success
  assert_output --partial 'BOUCLE_BUILD_CMD: "true"'
  refute_output --partial "ansible-playbook --check"
}

# ── Pure key / sudoers formatting ───────────────────────────────────────

@test "ops_authorized_key_line prints the exact from= restriction" {
  ops_helpers
  run ops_authorized_key_line 203.0.113.10 ssh-ed25519 AAAAC3Nza boucle-observe
  assert_success
  assert_output 'from="203.0.113.10",no-agent-forwarding,no-port-forwarding,no-X11-forwarding ssh-ed25519 AAAAC3Nza boucle-observe'
}

@test "ops_sudoers_line is the one exact docker ps rule" {
  ops_helpers
  run ops_sudoers_line boucle-observe
  assert_success
  assert_output 'boucle-observe ALL=(root) NOPASSWD: /usr/bin/docker ps --format {{json .}}'
}

@test "ops_inventory_template is plain Ansible YAML with production and staging" {
  ops_helpers
  run ops_inventory_template
  assert_success
  assert_output --partial "production:"
  assert_output --partial "staging:"
  assert_output --partial "ansible_user: boucle-ops"
}

@test "ops_ci_public_var_set writes and refreshes the complete authorized_keys line" {
  tmp="$(mktemp -d)"
  cat > "$tmp/glab" << 'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GLAB_LOG"
if [[ "$*" == *"/variables/BOUCLE_OPS_OBSERVE_PUBKEY"* && "$*" != *"-X PUT"* && "$*" != *"-X POST"* ]]; then
  [ -f "$GLAB_STATE" ] && printf '%s\n' '{"key":"BOUCLE_OPS_OBSERVE_PUBKEY","value":"old"}'
fi
if [[ "$*" == *"-X POST"* || "$*" == *"-X PUT"* ]]; then
  : > "$GLAB_STATE"
fi
SH
  chmod +x "$tmp/glab"
  export GLAB_LOG="$tmp/glab.log"
  : > "$GLAB_LOG"
  line='from="203.0.113.10",no-agent-forwarding,no-port-forwarding,no-X11-forwarding ssh-ed25519 AAAAC3Nza boucle-observe'
  export GLAB_STATE="$tmp/glab.state"
  run env -i PATH="$tmp:$PATH" HOME="$HOME" GLAB_LOG="$GLAB_LOG" GLAB_STATE="$GLAB_STATE" \
    bash -c '
      source <(sed -n "/^ops_ci_public_var_set()/,/^}/p" bin/setup)
      log_pass() { printf "PASS %s\n" "$1"; }
      log_skip() { printf "SKIP %s\n" "$1"; }
      FORGE=gitlab HOST=gitlab.example.com PROJECT_ID=1 BOT_TOKEN=x DRY_RUN=false
      ops_ci_public_var_set BOUCLE_OPS_OBSERVE_PUBKEY "$1"
      ops_ci_public_var_set BOUCLE_OPS_OBSERVE_PUBKEY "$1"
    ' _ "$line"
  assert_success
  assert_output --partial "PASS BOUCLE_OPS_OBSERVE_PUBKEY set (public key line)"
  assert_output --partial "SKIP BOUCLE_OPS_OBSERVE_PUBKEY refreshed"
  # First call creates (POST), second refreshes in place (PUT); both carry the
  # exact contract line, options included.
  [ "$(grep -c -- '--field value=' "$GLAB_LOG")" -eq 2 ]
  grep -q 'from="203.0.113.10",no-agent-forwarding,no-port-forwarding,no-X11-forwarding ssh-ed25519 AAAAC3Nza boucle-observe' "$GLAB_LOG"
  grep -q -- '-X PUT' "$GLAB_LOG"
  rm -rf "$tmp"
}

@test "ops provision publishes both public-key variables" {
  run grep -n 'BOUCLE_OPS_OBSERVE_PUBKEY' bin/setup
  assert_success
  run grep -n 'BOUCLE_OPS_APPLY_PUBKEY' bin/setup
  assert_success
}

# ── CLI surface ─────────────────────────────────────────────────────────

@test "bin/setup --help documents the ops profile and its flags" {
  run env -i PATH="$PATH" HOME="$HOME" bash bin/setup --help
  assert_success
  assert_output --partial "--profile"
  assert_output --partial "--ops-runner-tag"
  assert_output --partial "--ops-runner-ip"
  assert_output --partial "--ops-inventory"
  assert_output --partial "--ops-hosts"
  assert_output --partial "--ops-accept-fingerprints"
  assert_output --partial "--verify"
}

@test "--ops-detect-egress prints the endpoint answer and exits before install" {
  tmp="$(mktemp -d)"
  cat > "$tmp/curl" << 'SH'
#!/usr/bin/env bash
printf '%s\n' "${!#}" >> "$CURL_LOG"
printf '%s\n' 203.0.113.10
SH
  chmod +x "$tmp/curl"
  export CURL_LOG="$tmp/curl.log"
  run env -i PATH="$tmp:$PATH" HOME="$HOME" CURL_LOG="$CURL_LOG" \
    BOUCLE_OPS_EGRESS_URL=https://ip-echo.example.com bash bin/setup --ops-detect-egress
  assert_success
  assert_output "203.0.113.10"
  assert_equal "$(cat "$CURL_LOG")" "https://ip-echo.example.com"
  rm -rf "$tmp"
}

@test "--ops-detect-egress refuses without an endpoint: the engine names no third party" {
  tmp="$(mktemp -d)"
  cat > "$tmp/curl" << 'SH'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$CURL_LOG"
SH
  chmod +x "$tmp/curl"
  export CURL_LOG="$tmp/curl.log"
  run env -i PATH="$tmp:$PATH" HOME="$HOME" CURL_LOG="$CURL_LOG" bash bin/setup --ops-detect-egress
  assert_failure
  assert_output --partial "BOUCLE_OPS_EGRESS_URL"
  [ ! -e "$CURL_LOG" ]
  run env -i PATH="$tmp:$PATH" HOME="$HOME" CURL_LOG="$CURL_LOG" \
    BOUCLE_OPS_EGRESS_URL=http://ip-echo.example.com bash bin/setup --ops-detect-egress
  assert_failure
  [ ! -e "$CURL_LOG" ]
  rm -rf "$tmp"
}

@test "--ops-detect-egress refuses an answer that is not an IPv4 address" {
  tmp="$(mktemp -d)"
  cat > "$tmp/curl" << 'SH'
#!/usr/bin/env bash
printf '%s\n' "not an address"
SH
  chmod +x "$tmp/curl"
  run env -i PATH="$tmp:$PATH" HOME="$HOME" \
    BOUCLE_OPS_EGRESS_URL=https://ip-echo.example.com bash bin/setup --ops-detect-egress
  assert_failure
  assert_output --partial "did not return an IPv4 address"
  rm -rf "$tmp"
}

# ── Fail-closed gates ───────────────────────────────────────────────────

# scratch_consumer — a consumer directory plus a stub glab that answers the
# project lookup. The installer must refuse before writing anything there.
scratch_consumer() {
  tmp="$(mktemp -d)"
  mkdir -p "$tmp/stubs" "$tmp/consumer"
  cat > "$tmp/stubs/glab" << 'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GLAB_LOG"
if [[ "$*" == *"/projects/1"* ]]; then
  printf '%s\n' '{"id":1,"web_url":"https://gitlab.example.com/group/project","default_branch":"main"}'
else
  printf '%s\n' '[]'
fi
SH
  chmod +x "$tmp/stubs/glab"
  export GLAB_LOG="$tmp/glab.log"
  : > "$GLAB_LOG"
}

@test "ops profile refuses when BOUCLE_OPS_RUNS_ON is unset, before any write" {
  scratch_consumer
  cd "$tmp/consumer"
  run env -i PATH="$tmp/stubs:$PATH" HOME="$HOME" \
    BOUCLE_FORGE=gitlab BOUCLE_PROJECT=1 BOUCLE_HOST=gitlab.example.com \
    BOUCLE_OPS_RUNNER_IP=203.0.113.10 \
    bash "$SETUP" --profile ops
  assert_failure
  assert_output --partial "BOUCLE_OPS_RUNS_ON is unset"
  assert_output --partial "Nothing was changed"
  [ ! -f .gitlab-ci.yml ]
  rm -rf "$tmp"
}

@test "ops profile reports both a missing runner and requested automerge" {
  scratch_consumer
  cd "$tmp/consumer"
  run env -i PATH="$tmp/stubs:$PATH" HOME="$HOME" \
    BOUCLE_FORGE=gitlab BOUCLE_PROJECT=1 BOUCLE_HOST=gitlab.example.com \
    BOUCLE_OPS_RUNNER_IP=203.0.113.10 BOUCLE_AUTOMERGE_ENABLED=true \
    bash "$SETUP" --profile ops
  assert_failure
  assert_output --partial "BOUCLE_OPS_RUNS_ON is unset"
  assert_output --partial "BOUCLE_AUTOMERGE_ENABLED=true"
  rm -rf "$tmp"
}

@test "ops profile refuses a release pattern that would match worker discarded tags" {
  scratch_consumer
  cd "$tmp/consumer"
  run env -i PATH="$tmp/stubs:$PATH" HOME="$HOME" \
    BOUCLE_FORGE=gitlab BOUCLE_PROJECT=1 BOUCLE_HOST=gitlab.example.com \
    BOUCLE_OPS_RUNS_ON=ops BOUCLE_OPS_RUNNER_IP=203.0.113.10 \
    BOUCLE_RELEASE_TAG_PATTERN='boucle/*' \
    bash "$SETUP" --profile ops
  assert_failure
  assert_output --partial "boucle/*/discarded-*"
  rm -rf "$tmp"
}

@test "ops profile defaults the release pattern to v* and the ops e2e command" {
  run grep -E 'E2E_CMD="\$\{E2E_CMD:-bash bin/boucle-ci ops-observe --e2e\}"' bin/setup
  assert_success
  run grep -E 'BOUCLE_RELEASE_TAG_PATTERN:-v\*' bin/setup
  assert_success
}

# ── Verify mode is explicit and fail-closed ─────────────────────────────

@test "--verify refuses to run without the ops profile" {
  run env -i PATH="$PATH" HOME="$HOME" bash bin/setup --verify
  assert_failure
  assert_output --partial "ops integration check"
}

# verify_tag <push-output> <push-exit> — run ops_verify_tag_protection with a
# stub git whose tag push is scripted. Records the invocation in GIT_LOG.
verify_tag() {
  tmp="$(mktemp -d)"
  cat > "$tmp/git" << SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "\$GIT_LOG"
case "\$1" in
  tag)
    [ "\$2" = "-d" ] && exit 0
    exit 0
    ;;
  push)
    case "\$*" in
      *":refs/tags/"*) exit 0 ;;
      *)
        printf '%s\n' "$1" >&2
        exit "$2"
        ;;
    esac
    ;;
esac
exit 0
SH
  chmod +x "$tmp/git"
  export GIT_LOG="$tmp/git.log"
  : > "$GIT_LOG"
  run env -i PATH="$tmp:$PATH" HOME="$HOME" GIT_LOG="$GIT_LOG" \
    BOUCLE_RELEASE_TAG_PATTERN='v*' BOT_TOKEN=fake FORGE=gitlab \
    HOST=gitlab.example.com PROJECT=group/project \
    bash -c '
      source <(sed -n "/^ops_verify_tag_protection()/,/^}/p" bin/setup)
      ops_release_tag_pattern() { printf "v*\n"; }
      ops_is_release_tag() { case "$1" in v*) return 0 ;; esac; return 1; }
      ops_verify_tag_protection
    '
}

@test "--verify passes when the forge rejects the bot tag as protected" {
  verify_tag "remote: GitLab: You are not allowed to create protected tags" 1
  assert_success
  assert_output --partial "rejected the bot's tag"
}

@test "--verify fails when a non-protection error rejects the push" {
  verify_tag "fatal: unable to access 'https://gitlab.example.com/': Could not resolve host" 128
  assert_failure
  assert_output --partial "for another reason (not protection)"
}

@test "--verify fails and deletes the tag when the push slips through" {
  verify_tag "" 0
  assert_failure
  assert_output --partial "release tags are NOT protected"
  run grep -c ':refs/tags/' "$GIT_LOG"
  assert_output "1"
}

@test "--verify refuses --dry-run" {
  scratch_consumer
  cd "$tmp/consumer"
  run env -i PATH="$tmp/stubs:$PATH" HOME="$HOME" \
    BOUCLE_FORGE=gitlab BOUCLE_PROJECT=1 BOUCLE_HOST=gitlab.example.com \
    BOUCLE_PROFILE=ops BOUCLE_OPS_RUNS_ON=ops BOUCLE_OPS_RUNNER_IP=203.0.113.10 \
    BOUCLE_UPDATE_DISABLE=true BOUCLE_AUTOMERGE_ENABLED=false \
    BOUCLE_RELEASE_TAG_PATTERN='v*' \
    bash "$SETUP" --verify --dry-run
  assert_failure
  assert_output --partial "cannot run with --dry-run"
  rm -rf "$tmp"
}
