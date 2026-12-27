#!/usr/bin/env bats
# Configuration readiness audit (#41)
#
# bin/doctor's default mode checks the forge is reachable. This checks the
# CONFIGURATION is coherent — the class of problem a consumer otherwise
# discovers mid-loop, one failed run at a time.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
}

audit() {
  env -i PATH="$PATH" HOME="$HOME" "$@" bash bin/doctor --audit 2>&1
}

@test "audit: a coherent configuration scores high and exits 0" {
  run env -i PATH="$PATH" HOME="$HOME" BOUCLE_LLM_API_KEY=k BOUCLE_DND_TZ=Europe/Paris bash bin/doctor --audit
  assert_success
  assert_output --partial "Readiness:"
  refute_output --partial "BLOCKER"
}

@test "audit: external deploy mode without a live URL is advisory, not a blocker" {
  # A consumer that publishes nothing (an Ansible playbook, a backend service)
  # legitimately has no live URL and runs e2e via BOUCLE_E2E_COMMAND. This MUST
  # NOT be a blocker: it would tank readiness for a valid, complete setup.
  run env -i PATH="$PATH" HOME="$HOME" BOUCLE_LLM_API_KEY=k BOUCLE_DEPLOY_MODE=external bash bin/doctor --audit
  assert_success
  assert_output --partial "ADVISORY"
  assert_output --partial "BOUCLE_DEPLOY_MODE=external without BOUCLE_LIVE_URL"
  assert_output --partial "BOUCLE_E2E_COMMAND"
  refute_output --partial "BLOCKER"
}

@test "audit: external mode with command-mode e2e needs no live URL (#182)" {
  # BOUCLE_E2E_COMMAND runs a verify command instead of probing a URL, so an
  # infra install (no BOUCLE_LIVE_URL) must not be blocked. Main generalized
  # the whole external-without-URL case to advisory (4325b74), superseding
  # the E2E_COMMAND exemption; this pins the infra shape: command-mode
  # configured, readiness stays advisory, never BLOCKER.
  run env -i PATH="$PATH" HOME="$HOME" BOUCLE_LLM_API_KEY=k BOUCLE_DEPLOY_MODE=external BOUCLE_E2E_COMMAND=true bash bin/doctor --audit
  assert_success
  refute_output --partial "BLOCKER"
  assert_output --partial "ADVISORY"
}

@test "audit: an unset/auto profile is advisory, never a blocker (#186)" {
  # The first-issue profile determination defers the site/infra decision, so
  # an undetermined profile is a valid state — the first triaged issue will
  # propose it. Advisory only.
  run env -i PATH="$PATH" HOME="$HOME" BOUCLE_LLM_API_KEY=k bash bin/doctor --audit
  assert_success
  assert_output --partial "ADVISORY"
  assert_output --partial "BOUCLE_PROFILE is unset/auto"
  refute_output --partial "BLOCKER"
}

@test "audit: an explicit profile is not flagged (#186)" {
  run env -i PATH="$PATH" HOME="$HOME" BOUCLE_LLM_API_KEY=k BOUCLE_PROFILE=infra bash bin/doctor --audit
  assert_success
  assert_output --partial "install profile 'infra' is explicit"
  refute_output --partial "BOUCLE_PROFILE is unset/auto"
}

@test "audit: a missing LLM key is a blocker and names where to set it" {
  run env -i PATH="$PATH" HOME="$HOME" bash bin/doctor --audit
  assert_failure
  assert_output --partial "BOUCLE_LLM_API_KEY is not set"
  assert_output --partial "MASKED"
}

@test "audit: a fallback provider without its URL and key is degraded, not fatal" {
  # It looks like a safety net and is not one.
  run env -i PATH="$PATH" HOME="$HOME" BOUCLE_LLM_API_KEY=k BOUCLE_FALLBACK_PROVIDER=backup bash bin/doctor --audit
  assert_success
  assert_output --partial "DEGRADED"
  assert_output --partial "inert"
}

@test "audit: a staleness threshold below the job timeout is degraded" {
  run env -i PATH="$PATH" HOME="$HOME" BOUCLE_LLM_API_KEY=k BOUCLE_STALENESS_THRESHOLD=600 bash bin/doctor --audit
  assert_success
  assert_output --partial "below the max job timeout"
}

@test "audit: a UTC quiet window is flagged as silently wrong when DND is enabled" {
  run env -i PATH="$PATH" HOME="$HOME" BOUCLE_LLM_API_KEY=k BOUCLE_DND_ENABLED=true bash bin/doctor --audit
  assert_success
  assert_output --partial "BOUCLE_DND_TZ is UTC"
}

@test "audit: an unknown enum value is reported with its fallback" {
  run env -i PATH="$PATH" HOME="$HOME" BOUCLE_LLM_API_KEY=k BOUCLE_SPEC_PROFILE=typo bash bin/doctor --audit
  assert_success
  assert_output --partial "BOUCLE_SPEC_PROFILE='typo' is unknown"
  assert_output --partial "Falling back to 'strict'"
}

@test "audit: malformed pricing JSON is degraded" {
  run env -i PATH="$PATH" HOME="$HOME" BOUCLE_LLM_API_KEY=k BOUCLE_PRICING_JSON='{not json' bash bin/doctor --audit
  assert_success
  assert_output --partial "not valid JSON"
}

@test "audit: blockers dominate the score" {
  # A blocker costs 40, an advisory 3 — a blocker must always score strictly
  # below an advisory-only config, which scores below a clean one. (external
  # without a live URL is an advisory, see the test above.)
  score() { env -i PATH="$PATH" HOME="$HOME" "$@" bash bin/doctor --audit 2>&1 | grep -oE 'Readiness: [0-9]+' | grep -oE '[0-9]+'; }
  clean=$(score BOUCLE_LLM_API_KEY=k BOUCLE_DND_TZ=Europe/Paris)
  advisory=$(score BOUCLE_LLM_API_KEY=k BOUCLE_DEPLOY_MODE=external)
  blocker=$(score BOUCLE_DND_TZ=Europe/Paris) # no BOUCLE_LLM_API_KEY
  [ "$blocker" -lt "$advisory" ]
  [ "$advisory" -lt "$clean" ]
  [ $((advisory - blocker)) -ge 30 ]
}

@test "audit: runs without BOUCLE_PROJECT_ID (usable before the forge is wired)" {
  run env -i PATH="$PATH" HOME="$HOME" BOUCLE_LLM_API_KEY=k bash bin/doctor --audit
  assert_success
}

@test "audit: performs no writes" {
  # Read-only by construction: no label, comment or issue APIs.
  run bash -c "awk '/^run_config_audit\(\) \{/,/^}/' bin/doctor | grep -cE 'forge_issue_note|set_boucle_label|forge_issue_create|forge_issue_labels_set'"
  assert_output "0"
}

# ── Onboarding state that never persists (#410) ────────────────────────
#
# A GitLab Developer bot cannot write a project CI variable, so its
# BOUCLE_ONBOARDED write fails silently. The advisory fires only on evidence
# (a welcome issue already exists) and stays an advisory, never a blocker.

# fake_glab <json-or-exit> — install a glab stub first in PATH and echo the
# directory. The onboarding lookup shells out to `glab api`.
fake_glab() {
  local dir
  dir=$(mktemp -d)
  printf '#!/usr/bin/env bash\n%s\n' "$1" > "$dir/glab"
  chmod +x "$dir/glab"
  printf '%s' "$dir"
}

@test "audit: onboarding enabled without a persisted state is advisory when a welcome issue exists" {
  local fake
  fake=$(fake_glab 'printf "%s\n" "[{\"iid\":5,\"description\":\"<!-- boucle:onboard v=1 user=bob -->\",\"state\":\"opened\"}]"')
  run env -i PATH="$fake:$PATH" HOME="$HOME" BOUCLE_LLM_API_KEY=k \
    BOUCLE_PROJECT_ID=123 BOUCLE_FORGE_HOST=gitlab.example.com \
    BOUCLE_ONBOARD_ENABLED=true bash bin/doctor --audit
  rm -rf "$fake"
  assert_success
  assert_output --partial "ADVISORY onboarding is enabled but BOUCLE_ONBOARDED is absent while welcome issues already exist"
  assert_output --partial "Maintainer"
  refute_output --partial "BLOCKER"
}

@test "audit: a persisted onboarding state raises no advisory" {
  local fake
  fake=$(fake_glab 'printf "%s\n" "[{\"iid\":5,\"description\":\"<!-- boucle:onboard v=1 user=bob -->\"}]"')
  run env -i PATH="$fake:$PATH" HOME="$HOME" BOUCLE_LLM_API_KEY=k \
    BOUCLE_PROJECT_ID=123 BOUCLE_FORGE_HOST=gitlab.example.com \
    BOUCLE_ONBOARD_ENABLED=true BOUCLE_ONBOARDED=v1:bob bash bin/doctor --audit
  rm -rf "$fake"
  assert_success
  refute_output --partial "BOUCLE_ONBOARDED is absent"
  assert_output --partial "onboarding state persists"
}

@test "audit: onboarding that never ran raises no advisory" {
  local fake
  fake=$(fake_glab 'printf "%s\n" "[]"')
  run env -i PATH="$fake:$PATH" HOME="$HOME" BOUCLE_LLM_API_KEY=k \
    BOUCLE_PROJECT_ID=123 BOUCLE_FORGE_HOST=gitlab.example.com \
    BOUCLE_ONBOARD_ENABLED=true bash bin/doctor --audit
  rm -rf "$fake"
  assert_success
  refute_output --partial "BOUCLE_ONBOARDED is absent"
}

@test "audit: bin/setup prints it without failing the install" {
  run grep -q 'doctor" --audit || true' bin/setup
  assert_success
}

@test "audit: ops profile reports a missing runner and runner IP as blockers (#203)" {
  run env -i PATH="$PATH" HOME="$HOME" BOUCLE_LLM_API_KEY=k \
    BOUCLE_PROFILE=ops BOUCLE_UPDATE_DISABLE=true BOUCLE_AUTOMERGE_ENABLED=false \
    bash bin/doctor --audit
  assert_failure
  assert_output --partial "BOUCLE_OPS_RUNS_ON is unset"
  assert_output --partial "BOUCLE_OPS_RUNNER_IP is unset"
}

@test "audit: ops profile blocks automerge and a live self-update (#203)" {
  run env -i PATH="$PATH" HOME="$HOME" BOUCLE_LLM_API_KEY=k \
    BOUCLE_PROFILE=ops BOUCLE_OPS_RUNS_ON=ops BOUCLE_OPS_RUNNER_IP=203.0.113.10 \
    BOUCLE_AUTOMERGE_ENABLED=true BOUCLE_UPDATE_DISABLE=false \
    bash bin/doctor --audit
  assert_failure
  assert_output --partial "BLOCKER  BOUCLE_AUTOMERGE_ENABLED=true"
  assert_output --partial "BOUCLE_UPDATE_DISABLE is not 'true'"
}

@test "audit: a complete ops environment has no ops blocker (#203)" {
  run env -i PATH="$PATH" HOME="$HOME" BOUCLE_LLM_API_KEY=k \
    BOUCLE_PROFILE=ops BOUCLE_OPS_RUNS_ON=ops BOUCLE_OPS_RUNNER_IP=203.0.113.10 \
    BOUCLE_UPDATE_DISABLE=true BOUCLE_AUTOMERGE_ENABLED=false \
    BOUCLE_RELEASE_TAG_PATTERN='v*' \
    bash bin/doctor --audit
  assert_success
  refute_output --partial "BLOCKER"
}

@test "audit: ops profile blocks a release pattern that also matches worker tags (#203)" {
  run env -i PATH="$PATH" HOME="$HOME" BOUCLE_LLM_API_KEY=k \
    BOUCLE_PROFILE=ops BOUCLE_OPS_RUNS_ON=ops BOUCLE_OPS_RUNNER_IP=203.0.113.10 \
    BOUCLE_UPDATE_DISABLE=true BOUCLE_AUTOMERGE_ENABLED=false \
    BOUCLE_RELEASE_TAG_PATTERN='boucle/*' \
    bash bin/doctor --audit
  assert_failure
  assert_output --partial "would also match boucle/*/discarded-*"
}

@test "audit: non-ops automerge stays an advisory, never an ops blocker (#203)" {
  run env -i PATH="$PATH" HOME="$HOME" BOUCLE_LLM_API_KEY=k \
    BOUCLE_AUTOMERGE_ENABLED=true BOUCLE_DND_TZ=Europe/Paris \
    bash bin/doctor --audit
  assert_success
  assert_output --partial "ADVISORY BOUCLE_AUTOMERGE_ENABLED=true"
  refute_output --partial "BLOCKER"
}

@test "audit: a root engine-owned doc with local edits is reported as drift (#283)" {
  # Drift-with-local-edits is the signal a consumer needs when it customises
  # an engine-owned doc: bin/update backs the copy up and re-propagates, so
  # the customisation is not healed without a trace.
  local tmp
  tmp=$(mktemp -d)
  mkdir -p "$tmp/site/.boucle/bin/lib"
  # shellcheck disable=SC2154 # BATS_TEST_DIRNAME is set by bats at runtime
  cp "$BATS_TEST_DIRNAME/../bin/lib/root-doc-propagation.sh" "$tmp/site/.boucle/bin/lib/"
  printf '# engine SKILL\nprotocol body\n' > "$tmp/site/.boucle/SKILL.md"
  # Simulate a previous propagation, then a reviewed local edit on top.
  bash -c 'source "$1/bin/lib/root-doc-propagation.sh"; propagation_write "$1/SKILL.md" "$2/SKILL.md" v1' \
    _ "$tmp/site/.boucle" "$tmp/site"
  printf 'reviewed consumer correction\n' >> "$tmp/site/SKILL.md"

  run env -i PATH="$PATH" HOME="$HOME" BOUCLE_LLM_API_KEY=k BOUCLE_HOME="$tmp/site/.boucle" \
    bash "$BATS_TEST_DIRNAME/../bin/doctor" --audit
  assert_success
  assert_output --partial "DEGRADED"
  assert_output --partial "root SKILL.md"
  assert_output --partial "upstream in ankaboot-source/boucle"
  rm -rf "$tmp"
}
