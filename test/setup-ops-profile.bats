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
  assert_output --partial "--ops-release-actor"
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

# ── Release actor (#423) ─────────────────────────────────────────────────

# github_preflight [env...] — call ops_preflight_reasons with a stub gh that
# answers the two GitHub plan probes and GET /users/<login>.
github_preflight() {
  tmp="$(mktemp -d)"
  mkdir -p "$tmp/stubs"
  cat > "$tmp/stubs/gh" << 'SH'
#!/usr/bin/env bash
case "$*" in
  "api /repos/owner/repo/environments") printf '{"environments":[]}\n' ;;
  "api /repos/owner/repo/rulesets") printf '[]\n' ;;
  "api /users/no-such-user") exit 1 ;;
  "api /users/releaser") printf '{"id":6049027,"login":"releaser"}\n' ;;
  *) exit 1 ;;
esac
exit 0
SH
  chmod +x "$tmp/stubs/gh"
  run env -i PATH="$tmp/stubs:$PATH" HOME="$HOME" \
    BOUCLE_PROFILE=ops BOUCLE_FORGE=github BOUCLE_PROJECT_ID=owner/repo \
    BOUCLE_TOKEN=fake BOUCLE_OPS_RUNS_ON=ops BOUCLE_OPS_RUNNER_IP=203.0.113.10 \
    BOUCLE_RELEASE_TAG_PATTERN='v*' "$@" bash -c '
      source lib/boucle-ci/ops-common.sh
      source lib/boucle-ci/doctor.sh
      ops_preflight_reasons'
  rm -rf "$tmp"
}

@test "ops preflight on GitHub refuses a missing release actor (#423)" {
  github_preflight
  assert_success
  assert_output --partial "BOUCLE_OPS_RELEASE_ACTOR is unset"
  assert_output --partial "--ops-release-actor"
}

@test "ops preflight plans a dry run without the release actor (#423)" {
  github_preflight DRY_RUN=true
  assert_success
  assert_output ""
}

@test "ops preflight refuses a release actor that is not a GitHub login (#423)" {
  github_preflight BOUCLE_OPS_RELEASE_ACTOR='bad--login'
  assert_success
  assert_output --partial "is not a GitHub login"
}

@test "ops preflight refuses a release actor that does not resolve (#423)" {
  github_preflight BOUCLE_OPS_RELEASE_ACTOR='no-such-user'
  assert_success
  assert_output --partial "does not resolve to a GitHub user"
}

@test "ops preflight accepts a resolvable release actor (#423)" {
  github_preflight BOUCLE_OPS_RELEASE_ACTOR='releaser'
  assert_success
  assert_output ""
}

@test "ops preflight on GitLab does not require a release actor (#423)" {
  run env -i PATH="$PATH" HOME="$HOME" \
    BOUCLE_PROFILE=ops BOUCLE_FORGE=gitlab BOUCLE_PROJECT_ID=1 \
    BOUCLE_OPS_RUNS_ON=ops BOUCLE_OPS_RUNNER_IP=203.0.113.10 \
    BOUCLE_RELEASE_TAG_PATTERN='v*' bash -c '
      source lib/boucle-ci/ops-common.sh
      source lib/boucle-ci/doctor.sh
      ops_preflight_reasons'
  assert_success
  assert_output ""
  refute_output --partial "BOUCLE_OPS_RELEASE_ACTOR"
}

@test "ops profile on GitHub refuses a missing release actor before any write (#423)" {
  tmp="$(mktemp -d)"
  mkdir -p "$tmp/consumer" "$tmp/stubs"
  cat > "$tmp/stubs/gh" << 'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
exit 1
SH
  chmod +x "$tmp/stubs/gh"
  export GH_LOG="$tmp/gh.log"
  : > "$GH_LOG"
  cd "$tmp/consumer"
  run env -i PATH="$tmp/stubs:$PATH" HOME="$HOME" GH_LOG="$GH_LOG" \
    BOUCLE_FORGE=github BOUCLE_PROJECT=owner/repo BOUCLE_HOST=github.com \
    BOUCLE_OPS_RUNS_ON=ops BOUCLE_OPS_RUNNER_IP=203.0.113.10 \
    bash "$SETUP" --profile ops
  assert_failure
  assert_output --partial "BOUCLE_OPS_RELEASE_ACTOR is unset"
  assert_output --partial "Nothing was changed"
  [ ! -e .github ]
  [ ! -f .gitlab-ci.yml ]
  run grep -c 'variable set' "$GH_LOG"
  assert_output "0"
  rm -rf "$tmp"
}

# github_dry_run [setup args...] — a consumer directory plus a permissive gh
# stub, for a GitHub ops dry run that must reach the ops block. The caller can
# set ACTOR_FROM_ENV to seed BOUCLE_OPS_RELEASE_ACTOR in the environment.
github_dry_run() {
  tmp="$(mktemp -d)"
  mkdir -p "$tmp/consumer" "$tmp/stubs"
  cat > "$tmp/stubs/gh" << 'SH'
#!/usr/bin/env bash
case "$*" in
  "variable list"*) printf '[]\n' ;;
  "api /repos/owner/repo/environments") printf '{"environments":[{"name":"ops-observe"},{"name":"ops-apply-staging"},{"name":"ops-apply-production"}]}\n' ;;
  "api /repos/owner/repo/rulesets") printf '[]\n' ;;
  "api /repos/owner/repo") printf '{"default_branch":"main"}\n' ;;
  "api /repos/owner/repo/labels"*) printf '[]\n' ;;
  "api /repos/owner/repo/branches/"*) printf '{"required_pull_request_reviews":{}}\n' ;;
  "api user") printf '{"login":"the-bot"}\n' ;;
  "api /users/"*) printf '{"id":6049027,"login":"releaser"}\n' ;;
  "secret list"*) ;;
  *) printf '{}\n' ;;
esac
exit 0
SH
  chmod +x "$tmp/stubs/gh"
  cd "$tmp/consumer"
  run env -i PATH="$tmp/stubs:$PATH" HOME="$HOME" \
    BOUCLE_FORGE=github BOUCLE_PROJECT=owner/repo BOUCLE_HOST=github.com \
    BOUCLE_OPS_RUNS_ON=ops BOUCLE_OPS_RUNNER_IP=203.0.113.10 \
    BOUCLE_UPDATE_DISABLE=true BOUCLE_AUTOMERGE_ENABLED=false \
    BOUCLE_RELEASE_TAG_PATTERN='v*' \
    BOUCLE_OPS_RELEASE_ACTOR="${ACTOR_FROM_ENV:-}" \
    bash "$SETUP" --profile ops --dry-run --bot-token fake "$@"
}

@test "ops profile on GitHub plans the missing release actor in a dry run (#423)" {
  github_dry_run
  assert_success
  assert_output --partial "[dry-run] BOUCLE_OPS_RELEASE_ACTOR unset"
  assert_output --partial "--ops-release-actor"
  rm -rf "$tmp"
}

@test "ops profile on GitHub refuses an unknown release actor before any write (#423)" {
  tmp="$(mktemp -d)"
  mkdir -p "$tmp/consumer" "$tmp/stubs"
  cat > "$tmp/stubs/gh" << 'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
case "$*" in
  "api /users/no-such-user") exit 1 ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$tmp/stubs/gh"
  export GH_LOG="$tmp/gh.log"
  : > "$GH_LOG"
  cd "$tmp/consumer"
  run env -i PATH="$tmp/stubs:$PATH" HOME="$HOME" GH_LOG="$GH_LOG" \
    BOUCLE_FORGE=github BOUCLE_PROJECT=owner/repo BOUCLE_HOST=github.com \
    BOUCLE_OPS_RUNS_ON=ops BOUCLE_OPS_RUNNER_IP=203.0.113.10 \
    bash "$SETUP" --profile ops --ops-release-actor no-such-user
  assert_failure
  assert_output --partial "does not resolve to a GitHub user"
  assert_output --partial "Nothing was changed"
  [ ! -e .github ]
  rm -rf "$tmp"
}

@test "ops profile on GitHub writes the release actor as an ops preset variable (#423)" {
  github_dry_run --ops-release-actor releaser
  assert_success
  assert_output --partial "[dry-run] set BOUCLE_OPS_RELEASE_ACTOR=releaser"
  rm -rf "$tmp"
}

@test "a command-line release actor wins over the environment (#423)" {
  ACTOR_FROM_ENV=from-env github_dry_run --ops-release-actor from-flag
  assert_success
  assert_output --partial "[dry-run] set BOUCLE_OPS_RELEASE_ACTOR=from-flag"
  refute_output --partial "BOUCLE_OPS_RELEASE_ACTOR=from-env"
  rm -rf "$tmp"
}

# ensure_github_tag <rulesets-json> <ruleset-one-json> [env...] — run
# ops_ensure_github_tag with a stub gh; records the write body in GH_BODY.
ensure_github_tag() {
  local rulesets="$1" one="$2"
  shift 2
  tmp="$(mktemp -d)"
  mkdir -p "$tmp/stubs"
  cat > "$tmp/stubs/gh" << 'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
case "$*" in
  "api /users/releaser") printf '{"id":6049027,"login":"releaser"}\n' ;;
  "api /users/"*) exit 1 ;;
  "api /repos/owner/repo/rulesets") printf '%s\n' "$GH_RULESETS" ;;
  "api /repos/owner/repo/rulesets/7") printf '%s\n' "$GH_RULESET_ONE" ;;
  "api -X PUT"* | "api -X POST"*) cat > "$GH_BODY" ;;
  *) exit 1 ;;
esac
exit 0
SH
  chmod +x "$tmp/stubs/gh"
  export GH_LOG="$tmp/gh.log" GH_BODY="$tmp/body.json"
  : > "$GH_LOG"
  run env -i PATH="$tmp/stubs:$PATH" HOME="$HOME" \
    GH_LOG="$GH_LOG" GH_BODY="$GH_BODY" \
    GH_RULESETS="$rulesets" GH_RULESET_ONE="$one" \
    BOT_TOKEN=fake PROJECT_ID=owner/repo \
    BOUCLE_OPS_RELEASE_ACTOR="${ACTOR:-releaser}" \
    DRY_RUN="${DRY_RUN:-false}" "$@" bash -c '
      source <(sed -n "/^_ops_github_user_id()/,/^}/p" lib/boucle-ci/doctor.sh)
      source <(sed -n "/^ops_ensure_github_tag()/,/^}/p" bin/setup)
      log_pass() { echo "PASS: $*"; }
      log_skip() { echo "SKIP: $*"; }
      log_fail() { echo "FAIL: $*"; }
      ops_ensure_github_tag "v*"'
}

@test "the GitHub tag ruleset bypasses exactly the release actor (#423)" {
  DRY_RUN=false ensure_github_tag '[]' ''
  assert_success
  assert_output --partial "tag ruleset created for refs/tags/v* (creation, User bypass actor 'releaser')"
  run jq -e '.bypass_actors == [{"actor_id":6049027,"actor_type":"User","bypass_mode":"always"}]' "$GH_BODY"
  assert_success
}

@test "an existing ruleset with no bypass actor is updated to the release actor (#423)" {
  DRY_RUN=false ensure_github_tag \
    '[{"id":7,"name":"boucle-release-tags","target":"tag"}]' \
    '{"id":7,"name":"boucle-release-tags","target":"tag","enforcement":"active","conditions":{"ref_name":{"include":["refs/tags/v*"],"exclude":[]}},"rules":[{"type":"creation"}],"bypass_actors":[]}'
  assert_success
  assert_output --partial "tag ruleset updated for refs/tags/v* (creation, User bypass actor 'releaser')"
  run jq -e '.bypass_actors[0].actor_id == 6049027' "$GH_BODY"
  assert_success
}

@test "an existing ruleset bypassing another identity is updated (#423)" {
  DRY_RUN=false ensure_github_tag \
    '[{"id":7,"name":"boucle-release-tags","target":"tag"}]' \
    '{"id":7,"name":"boucle-release-tags","target":"tag","enforcement":"active","conditions":{"ref_name":{"include":["refs/tags/v*"],"exclude":[]}},"rules":[{"type":"creation"}],"bypass_actors":[{"actor_id":111,"actor_type":"User","bypass_mode":"always"}]}'
  assert_success
  assert_output --partial "tag ruleset updated"
  run jq -e '.bypass_actors[0].actor_id == 6049027' "$GH_BODY"
  assert_success
}

@test "a ruleset that already bypasses exactly the release actor is left alone (#423)" {
  DRY_RUN=false ensure_github_tag \
    '[{"id":7,"name":"boucle-release-tags","target":"tag"}]' \
    '{"id":7,"name":"boucle-release-tags","target":"tag","enforcement":"active","conditions":{"ref_name":{"include":["refs/tags/v*"],"exclude":[]}},"rules":[{"type":"creation"}],"bypass_actors":[{"actor_id":6049027,"actor_type":"User","bypass_mode":"always"}]}'
  assert_success
  assert_output --partial "already protects refs/tags/v* for release actor 'releaser'"
  run grep -cE 'api -X (PUT|POST)' "$GH_LOG"
  assert_output "0"
}

@test "the tag ruleset update is planned, not performed, in a dry run (#423)" {
  DRY_RUN=true ensure_github_tag \
    '[{"id":7,"name":"boucle-release-tags","target":"tag"}]' \
    '{"id":7,"name":"boucle-release-tags","target":"tag","enforcement":"active","conditions":{"ref_name":{"include":["refs/tags/v*"],"exclude":[]}},"rules":[{"type":"creation"}],"bypass_actors":[]}'
  assert_success
  assert_output --partial "[dry-run] update tag ruleset 7 for refs/tags/v* (creation, User bypass actor 'releaser')"
  run grep -cE 'api -X (PUT|POST)' "$GH_LOG"
  assert_output "0"
}

@test "the tag ruleset update fails closed on an unresolvable release actor (#423)" {
  ACTOR=ghost DRY_RUN=false ensure_github_tag '[]' ''
  assert_failure
  assert_output --partial "does not resolve to a GitHub user"
  run grep -cE 'api -X (PUT|POST)' "$GH_LOG"
  assert_output "0"
}

# verify_tag_github <authenticated-login> <release-actor> — run the probe with
# stub git and gh; GIT_LOG records every git invocation.
verify_tag_github() {
  tmp="$(mktemp -d)"
  cat > "$tmp/git" << 'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GIT_LOG"
case "$1" in
  tag) exit 0 ;;
  push)
    case "$*" in
      *":refs/tags/"*) exit 0 ;;
      *) printf 'remote: protected tag\n' >&2; exit 1 ;;
    esac
    ;;
esac
exit 0
SH
  chmod +x "$tmp/git"
  cat > "$tmp/gh" << 'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
case "$*" in
  "api user --jq .login") printf '%s\n' "$GH_AUTH_LOGIN" ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$tmp/gh"
  export GIT_LOG="$tmp/git.log" GH_LOG="$tmp/gh.log"
  : > "$GIT_LOG"
  : > "$GH_LOG"
  run env -i PATH="$tmp:$PATH" HOME="$HOME" GIT_LOG="$GIT_LOG" GH_LOG="$GH_LOG" \
    GH_AUTH_LOGIN="$1" BOUCLE_OPS_RELEASE_ACTOR="$2" \
    BOUCLE_RELEASE_TAG_PATTERN='v*' BOT_TOKEN=fake FORGE=github \
    PROJECT=owner/repo GIT_ASKPASS=/bin/false \
    bash -c '
      source <(sed -n "/^ops_verify_tag_protection()/,/^}/p" bin/setup)
      ops_release_tag_pattern() { printf "v*\n"; }
      ops_is_release_tag() { case "$1" in v*) return 0 ;; esac; return 1; }
      ops_verify_tag_protection
    '
}

@test "--verify on GitHub pushes nothing when the bot is the release actor (#423)" {
  verify_tag_github releaser releaser
  assert_success
  assert_output --partial "the refusal probe cannot prove anything and pushed nothing"
  run cat "$GIT_LOG"
  assert_output ""
}

@test "--verify on GitHub compares the release actor case-insensitively (#423)" {
  verify_tag_github RELEASER releaser
  assert_success
  assert_output --partial "pushed nothing"
  run cat "$GIT_LOG"
  assert_output ""
}

@test "--verify on GitHub still probes when the bot is not the release actor (#423)" {
  verify_tag_github the-bot releaser
  assert_success
  assert_output --partial "rejected the bot's tag"
  run grep -c '^push' "$GIT_LOG"
  assert_output "1"
}

@test "--verify on GitHub refuses when the release actor is unset (#423)" {
  verify_tag_github the-bot ''
  assert_failure
  assert_output --partial "needs the release actor"
  run cat "$GIT_LOG"
  assert_output ""
}
