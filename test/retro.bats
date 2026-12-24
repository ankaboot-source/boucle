#!/usr/bin/env bats
# shellcheck disable=SC2154 # BATS_TEST_DIRNAME is set by bats at runtime
# Retro — dogfood self-improvement (#139): toggles, deterministic
# anonymisation, trigger state, upstream helpers and the dispatch guard.
#
# The point of these tests is the CONTRACT, not the happy path:
#   * an anonymiser that leaks one identifier leaks them all — assert NONE survive;
#   * the trigger must fail CLOSED when a forge API is flaky (no spam) and
#     still fire on the days backstop (no stall);
#   * a retro report must never be dispatched, including via the
#     unlabeled-open route.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  REPO="$BATS_TEST_DIRNAME/.."
  TMP=$(mktemp -d)
  # Hermetic repository identity. This suite also runs in CI, where the forge
  # exports the REAL identity of the checkout (on the engine's own workflow:
  # GITHUB_REPOSITORY=ankaboot-source/boucle). `_retro_is_upstream_repo` reads
  # that before `origin`, so a consumer fixture would silently resolve to the
  # upstream and invert the assertion — green on a dev machine, red in CI.
  # Tests that need an identity export it explicitly.
  unset GITHUB_REPOSITORY GITHUB_SERVER_URL GITHUB_API_URL \
    CI_PROJECT_ID CI_PROJECT_NAME CI_PROJECT_PATH CI_REPOSITORY_URL \
    BOUCLE_PROJECT_ID BOUCLE_PROJECT_PATH || true
}

teardown() {
  cd "$BATS_TEST_DIRNAME" 2> /dev/null || cd / || true
  rm -rf "$TMP"
}

lib() {
  # shellcheck source=/dev/null
  . "$REPO/lib/boucle.sh" 2> /dev/null || true
}

# run_in_scratch <dir> <function> [args...]
#
# Source the lib inside a scratch checkout and call the function. The tests
# that read the origin remote MUST NOT see the boucle repo's own origin, or a
# consumer scenario silently passes as the upstream.
run_in_scratch() {
  local dir="$1"
  shift
  bash -c 'cd "$1" && . "$2/lib/boucle.sh" 2> /dev/null && shift 2 && "$@"' \
    _ "$dir" "$REPO" "$@"
}

# ── retro_scrub ────────────────────────────────────────────────────────

@test "scrub: every consumer identifier is replaced, the upstream reference survives" {
  lib
  export CI_PROJECT_ID=424242
  export CI_PROJECT_NAME=site-urgence
  export CI_PROJECT_PATH=asso/site-urgence
  export BOUCLE_PROJECT_ID=424242
  export BOUCLE_BOT_USERNAME=loop-bot
  export GITLAB_USER_LOGIN=alice
  export BOUCLE_FORGE_HOST=gitlab.example.com
  SCRATCH="$TMP/consumer"
  mkdir -p "$SCRATCH"
  git init -q "$SCRATCH"
  git -C "$SCRATCH" remote add origin https://gitlab.example.com/asso/site-urgence.git
  cat > "$TMP/input.txt" << 'EOF'
project asso/site-urgence (id 424242, name site-urgence) on gitlab.example.com
user alice asked loop-bot to fix branch boucle/139-fix-thing
mail: alice@example.org
upstream: https://github.com/ankaboot-source/boucle/issues/139
EOF

  run run_in_scratch "$SCRATCH" retro_scrub < "$TMP/input.txt"
  assert_success
  refute_output --partial "framagit"
  refute_output --partial "site-urgence"
  refute_output --partial "424242"
  refute_output --partial "loop-bot"
  refute_output --partial "alice"
  refute_output --partial "example.org"
  refute_output --partial "boucle/139-"
  assert_output --partial "boucle/N-"
  assert_output --partial "github.com/ankaboot-source/boucle/issues/139"
}

@test "scrub: the upstream forge host is exempt (github.com is a legitimate reference)" {
  # Blanket-replacing github.com would rewrite every upstream link the retro
  # is supposed to file. The origin remote is absent here, so only the
  # host-exemption rule is under test.
  lib
  export BOUCLE_FORGE_HOST=github.com
  export CI_SERVER_URL=https://github.com
  SCRATCH="$TMP/plain"
  mkdir -p "$SCRATCH"

  run run_in_scratch "$SCRATCH" retro_scrub <<< "see https://github.com/ankaboot-source/boucle/issues/139"
  assert_success
  assert_output "see https://github.com/ankaboot-source/boucle/issues/139"
}

@test "scrub: deterministic — same input, same output" {
  lib
  export CI_PROJECT_NAME=acme
  SCRATCH="$TMP/det"
  mkdir -p "$SCRATCH"
  printf 'acme and acme again\n' > "$TMP/det.txt"

  first=$(run_in_scratch "$SCRATCH" retro_scrub < "$TMP/det.txt")
  second=$(run_in_scratch "$SCRATCH" retro_scrub < "$TMP/det.txt")
  [ "$first" = "$second" ]
  [ "$first" = "[consumer] and [consumer] again" ]
}

@test "scrub: live/deploy URL hosts are anonymized (S4)" {
  lib
  export BOUCLE_LIVE_URL=https://site-urgence.pages.dev
  export CI_PAGES_URL=https://asso.gitlab.io
  SCRATCH="$TMP/live-urls"
  mkdir -p "$SCRATCH"
  printf 'live at https://site-urgence.pages.dev/accueil and https://asso.gitlab.io/site\n' > "$TMP/live.txt"

  run run_in_scratch "$SCRATCH" retro_scrub < "$TMP/live.txt"
  assert_success
  refute_output --partial "site-urgence.pages.dev"
  refute_output --partial "asso.gitlab.io"
  assert_output --partial "[consumer-host]"
}

@test "scrub: the engine's own identity survives when the repo IS the upstream (N1)" {
  # The upstream slug is legitimate content in a dogfood post; rewriting it
  # into [consumer] would mangle exactly the references the proposal needs.
  lib
  export BOUCLE_UPSTREAM_REPO=ankaboot-source/boucle
  export GITHUB_REPOSITORY=ankaboot-source/boucle
  export BOUCLE_PROJECT_ID=ankaboot-source/boucle
  export BOUCLE_PROJECT_PATH=ankaboot-source/boucle
  SCRATCH="$TMP/self-upstream"
  mkdir -p "$SCRATCH"
  git init -q "$SCRATCH"
  git -C "$SCRATCH" remote add origin git@github.com:ankaboot-source/boucle.git
  printf 'the repo ankaboot-source/boucle filed boucle/N- work\n' > "$TMP/self.txt"

  run run_in_scratch "$SCRATCH" retro_scrub < "$TMP/self.txt"
  assert_success
  assert_output "the repo ankaboot-source/boucle filed boucle/N- work"
}

@test "scrub: a NON-upstream repo keeps its own identity pair (N1 contrast)" {
  # The exemption is scoped to self==upstream, never to the slug globally.
  lib
  unset GITHUB_REPOSITORY BOUCLE_PROJECT_ID BOUCLE_PROJECT_PATH || true
  export BOUCLE_UPSTREAM_REPO=ankaboot-source/boucle
  SCRATCH="$TMP/self-consumer"
  mkdir -p "$SCRATCH"
  git init -q "$SCRATCH"
  git -C "$SCRATCH" remote add origin git@github.com:someone/consumer.git
  printf 'the repo someone/consumer filed work\n' > "$TMP/consumer.txt"

  run run_in_scratch "$SCRATCH" retro_scrub < "$TMP/consumer.txt"
  assert_success
  refute_output --partial "someone/consumer"
  assert_output --partial "[consumer]"
}

# ── toggles ─────────────────────────────────────────────────────────────

@test "retro: ON by default, and only an explicitly falsy value disables it" {
  lib
  unset BOUCLE_RETRO_ENABLED || true
  run retro_enabled
  assert_success
  for v in false FALSE 0 no off; do
    BOUCLE_RETRO_ENABLED="$v" run retro_enabled
    assert_failure
  done
  for v in true TRUE 1 yes banana; do
    BOUCLE_RETRO_ENABLED="$v" run retro_enabled
    assert_success
  done
}

@test "retro: contribution auto is OFF on a consumer; explicit false wins even upstream" {
  lib
  unset BOUCLE_RETRO_CONTRIBUTE || true
  export BOUCLE_UPSTREAM_REPO=ankaboot-source/boucle
  # A scratch consumer checkout: the boucle repo's own origin IS the upstream,
  # so running this in-place would silently test the wrong branch.
  SCRATCH="$TMP/consumer-auto"
  mkdir -p "$SCRATCH"
  git init -q "$SCRATCH"
  git -C "$SCRATCH" remote add origin https://gitlab.example.com/asso/site.git
  export GITHUB_REPOSITORY=someone/consumer
  run run_in_scratch "$SCRATCH" retro_contribute_enabled
  assert_failure

  export BOUCLE_RETRO_CONTRIBUTE=false
  export GITHUB_REPOSITORY=ankaboot-source/boucle
  run run_in_scratch "$SCRATCH" retro_contribute_enabled
  assert_failure
}

@test "retro: contribution auto is ON when the repo IS the upstream (slug or remote URL)" {
  lib
  unset BOUCLE_RETRO_CONTRIBUTE || true
  export BOUCLE_UPSTREAM_REPO=ankaboot-source/boucle
  export GITHUB_REPOSITORY=ankaboot-source/boucle
  run retro_contribute_enabled
  assert_success

  # Remote-URL detection, isolated from the boucle checkout's own origin.
  unset GITHUB_REPOSITORY BOUCLE_PROJECT_PATH BOUCLE_PROJECT_ID
  SCRATCH="$TMP/upstream"
  mkdir -p "$SCRATCH"
  git init -q "$SCRATCH"
  git -C "$SCRATCH" remote add origin git@github.com:ankaboot-source/boucle.git
  run run_in_scratch "$SCRATCH" retro_contribute_enabled
  assert_success
}

@test "retro: explicit true wins on a consumer, auto never matches a consumer origin" {
  lib
  unset BOUCLE_RETRO_CONTRIBUTE || true
  export BOUCLE_UPSTREAM_REPO=ankaboot-source/boucle
  SCRATCH="$TMP/consumer2"
  mkdir -p "$SCRATCH"
  git init -q "$SCRATCH"
  git -C "$SCRATCH" remote add origin https://gitlab.example.com/asso/site.git
  run run_in_scratch "$SCRATCH" retro_contribute_enabled
  assert_failure

  export BOUCLE_RETRO_CONTRIBUTE=true
  run run_in_scratch "$SCRATCH" retro_contribute_enabled
  assert_success
}

@test "retro: upstream readiness needs an enabled retro AND a resolvable token" {
  lib
  unset BOUCLE_RETRO_ENABLED BOUCLE_UPSTREAM_TOKEN BOUCLE_TOKEN BOUCLE_FORGE \
    BOUCLE_PROJECT_ID BOUCLE_PROJECT_PATH GITHUB_REPOSITORY || true
  # A scratch checkout (no upstream origin) so the self-targeting fallback
  # cannot accidentally apply from the engine repo's own origin.
  SCRATCH="$TMP/no-token"
  mkdir -p "$SCRATCH"
  git init -q "$SCRATCH"
  run run_in_scratch "$SCRATCH" retro_upstream_ready
  assert_failure

  export BOUCLE_UPSTREAM_TOKEN=ghp_fake
  run retro_upstream_ready
  assert_success

  export BOUCLE_RETRO_ENABLED=false
  run retro_upstream_ready
  assert_failure
}

@test "retro token: the explicit BOUCLE_UPSTREAM_TOKEN wins everywhere" {
  lib
  unset BOUCLE_FORGE BOUCLE_TOKEN || true
  export BOUCLE_UPSTREAM_TOKEN=ghp_explicit BOUCLE_UPSTREAM_REPO=ankaboot-source/boucle
  run retro_upstream_token
  assert_success
  assert_output "ghp_explicit"
}

@test "retro token: self-targeting fallback — BOUCLE_TOKEN when the repo IS the upstream, on GitHub" {
  lib
  unset BOUCLE_UPSTREAM_TOKEN || true
  export BOUCLE_FORGE=github BOUCLE_TOKEN=ghp_self
  export BOUCLE_UPSTREAM_REPO=ankaboot-source/boucle GITHUB_REPOSITORY=ankaboot-source/boucle
  run retro_upstream_token
  assert_success
  assert_output "ghp_self"
}

@test "retro token: no fallback for a consumer, whatever GitHub token it carries" {
  lib
  unset BOUCLE_UPSTREAM_TOKEN GITHUB_REPOSITORY BOUCLE_PROJECT_PATH BOUCLE_PROJECT_ID || true
  export BOUCLE_FORGE=github BOUCLE_TOKEN=ghp_consumer BOUCLE_UPSTREAM_REPO=ankaboot-source/boucle
  SCRATCH="$TMP/consumer-token"
  mkdir -p "$SCRATCH"
  git init -q "$SCRATCH"
  git -C "$SCRATCH" remote add origin https://gitlab.example.com/asso/site.git
  run run_in_scratch "$SCRATCH" retro_upstream_token
  assert_failure
}

@test "retro token: NEVER the GitLab token — a GitLab credential is not a GitHub one" {
  lib
  unset BOUCLE_UPSTREAM_TOKEN || true
  export BOUCLE_FORGE=gitlab BOUCLE_TOKEN=glpat_gitlab
  export BOUCLE_UPSTREAM_REPO=ankaboot-source/boucle GITHUB_REPOSITORY=ankaboot-source/boucle
  run retro_upstream_token
  assert_failure
}

# ── LLM-config readiness (#157) ────────────────────────────────────────
# Without a resolvable jcode LLM config the retro agent cannot start. The
# doctor used to chain it anyway: the job died on `no jcode config`, nothing
# recorded a run, so the next sweep chained it again — a red job every 10
# minutes. These tests pin the mirror of bin/jc's ensure_jcode_config.

# clear_llm_env — hermetic: no ambient key may satisfy the mirror.
clear_llm_env() {
  unset BOUCLE_LLM_BASE_URL BOUCLE_LLM_API_KEY BOUCLE_FALLBACK_API_KEY \
    BOUCLE_NVIDIA_API_KEY BOUCLE_GROQ_API_KEY BOUCLE_CEREBRAS_API_KEY \
    BOUCLE_ZHIPU_API_KEY BOUCLE_CLOUDFLARE_API_KEY BOUCLE_HUGGINGFACE_API_KEY \
    BOUCLE_MISTRAL_API_KEY BOUCLE_FIXTURE_API_KEY 2> /dev/null || true
}

@test "retro_llm_ready: the env pair makes it ready (#157)" {
  lib
  clear_llm_env
  export BOUCLE_HOME="$REPO" JCODE_HOME="$TMP/no-jcode"
  export BOUCLE_LLM_BASE_URL=https://api.example.com/v1 BOUCLE_LLM_API_KEY=k
  run retro_llm_ready
  assert_success
}

@test "retro_llm_ready: a freeride catalog key makes it ready (real catalog) (#157)" {
  # The key NAME is read from the real bin/jc catalog at runtime — no
  # hand-copied list. BOUCLE_MISTRAL_API_KEY is one of its columns.
  lib
  clear_llm_env
  export BOUCLE_HOME="$REPO" JCODE_HOME="$TMP/no-jcode"
  export BOUCLE_MISTRAL_API_KEY=free-key
  run retro_llm_ready
  assert_success
}

@test "retro_llm_ready: the catalog is read from BOUCLE_HOME/bin/jc (fixture) (#157)" {
  lib
  clear_llm_env
  mkdir -p "$TMP/fakehome/bin"
  printf '%s\n' '"fixture|https://x|BOUCLE_FIXTURE_API_KEY|m|m|none"' > "$TMP/fakehome/bin/jc"
  export BOUCLE_HOME="$TMP/fakehome" JCODE_HOME="$TMP/no-jcode"
  export BOUCLE_FIXTURE_API_KEY=fixture-key
  run retro_llm_ready
  assert_success
}

@test "retro_llm_ready: a pre-installed config.toml makes it ready (#157)" {
  lib
  clear_llm_env
  mkdir -p "$TMP/jcode-home"
  printf '[provider]\n' > "$TMP/jcode-home/config.toml"
  export BOUCLE_HOME="$REPO" JCODE_HOME="$TMP/jcode-home"
  run retro_llm_ready
  assert_success
}

@test "retro_llm_ready: nothing resolvable is NOT ready (#157)" {
  lib
  clear_llm_env
  export BOUCLE_HOME="$REPO" JCODE_HOME="$TMP/no-jcode"
  run retro_llm_ready
  assert_failure
}

@test "retro_llm_ready: a fallback-only key is not a usable config (#157)" {
  # ensure_jcode_config writes the fallback profile only alongside the
  # primary env pair; counting BOUCLE_FALLBACK_API_KEY here would re-create
  # the red-job-per-sweep bug.
  lib
  clear_llm_env
  export BOUCLE_HOME="$REPO" JCODE_HOME="$TMP/no-jcode"
  export BOUCLE_FALLBACK_API_KEY=fallback-only
  run retro_llm_ready
  assert_failure
}

@test "retro_llm_ready: a missing/unreadable bin/jc fails closed (#157)" {
  # Guessing provider keys is how the original bug class happened: no
  # catalog to read means NOT ready, even with a config.toml on disk.
  lib
  clear_llm_env
  mkdir -p "$TMP/jcode-home"
  printf '[provider]\n' > "$TMP/jcode-home/config.toml"
  export BOUCLE_HOME="$TMP/no-such-home" JCODE_HOME="$TMP/jcode-home"
  run retro_llm_ready
  assert_failure
}

@test "doctor chain: no LLM config → not chained, threshold not consulted (#157)" {
  run bash -c "
    set -euo pipefail
    source '$REPO/lib/boucle-ci/retro.sh' 2> /dev/null || true
    BOUCLE_ENABLED=true
    retro_enabled() { return 0; }
    retro_upstream_ready() { return 0; }
    retro_llm_ready() { return 1; }
    retro_threshold_reached() { echo THRESHOLD-CALLED; return 0; }
    chain_to_role() { echo \"CHAIN:\$1:\$2\"; }
    boucle_retro_doctor_chain
  "
  assert_success
  assert_output --partial "retro LLM config missing — not chaining"
  refute_output --partial "THRESHOLD-CALLED"
  refute_output --partial "CHAIN:"
}

@test "stage: no LLM config exits 0 with a skip line, before window/threshold (#157)" {
  run bash -c "
    set -euo pipefail
    source '$REPO/lib/boucle-ci/retro.sh' 2> /dev/null || true
    BOUCLE_ENABLED=true
    retro_enabled() { return 0; }
    retro_upstream_ready() { return 0; }
    retro_llm_ready() { return 1; }
    retro_threshold_reached() { echo THRESHOLD-CALLED; return 0; }
    boucle_ci_retro
  "
  assert_success
  assert_output --partial "no jcode LLM config — retro skipped"
  # The guard fires BEFORE the threshold/window work: no agent is invoked
  # (BOUCLE_HOME is unset, so any jc call would be a 127, not exit 0).
  refute_output --partial "THRESHOLD-CALLED"
}

@test "doctor --audit: no jcode LLM config is one advisory, resolved by the env pair (#157)" {
  cd "$REPO" || return 1
  run env -i PATH="$PATH" HOME="$HOME" BOUCLE_LLM_API_KEY=k \
    BOUCLE_UPSTREAM_TOKEN=t JCODE_HOME="$TMP/no-jcode" \
    bash bin/doctor --audit
  assert_success
  assert_output --partial "BOUCLE_RETRO_ENABLED=true with no jcode LLM config"

  # The env pair resolves it: no advisory.
  run env -i PATH="$PATH" HOME="$HOME" BOUCLE_LLM_API_KEY=k \
    BOUCLE_LLM_BASE_URL=https://api.example.com/v1 \
    BOUCLE_UPSTREAM_TOKEN=t JCODE_HOME="$TMP/no-jcode" \
    bash bin/doctor --audit
  assert_success
  refute_output --partial "no jcode LLM config"
}

@test "retro: dry-run is OFF by default and only explicit true spellings enable it" {
  lib
  unset BOUCLE_RETRO_DRY_RUN || true
  run retro_dry_run
  assert_failure
  for v in true TRUE 1 yes on; do
    BOUCLE_RETRO_DRY_RUN="$v" run retro_dry_run
    assert_success
  done
  for v in false 0 no off banana; do
    BOUCLE_RETRO_DRY_RUN="$v" run retro_dry_run
    assert_failure
  done
}

@test "retro: FORCE is OFF by default and only explicit true spellings enable it (S5)" {
  lib
  unset BOUCLE_RETRO_FORCE || true
  run retro_force
  assert_failure
  for v in true TRUE 1 yes on; do
    BOUCLE_RETRO_FORCE="$v" run retro_force
    assert_success
  done
  for v in false 0 no off banana; do
    BOUCLE_RETRO_FORCE="$v" run retro_force
    assert_failure
  done
}

# ── trigger ────────────────────────────────────────────────────────────

@test "retro threshold: a repo that never ran a retro is due" {
  lib
  unset BOUCLE_RETRO_ENABLED || true
  retro_last_run_read() { :; }
  run retro_threshold_reached
  assert_success
}

@test "retro threshold: under the merge count and inside the days window is NOT due" {
  lib
  unset BOUCLE_RETRO_ENABLED || true
  export BOUCLE_RETRO_EVERY_MERGES=10 BOUCLE_RETRO_EVERY_DAYS=3650
  retro_last_run_read() { date -u +%Y-%m-%dT%H:%M:%SZ; }
  forge_mr_count_merged_since() { echo 3; }
  run retro_threshold_reached
  assert_failure
}

@test "retro threshold: enough merged PRs since the last run is due" {
  lib
  unset BOUCLE_RETRO_ENABLED || true
  export BOUCLE_RETRO_EVERY_MERGES=2 BOUCLE_RETRO_EVERY_DAYS=3650
  retro_last_run_read() { date -u +%Y-%m-%dT%H:%M:%SZ; }
  forge_mr_count_merged_since() { echo 5; }
  run retro_threshold_reached
  assert_success
}

@test "retro threshold: the days backstop fires WITHOUT calling a flaky forge API" {
  lib
  unset BOUCLE_RETRO_ENABLED || true
  export BOUCLE_RETRO_EVERY_MERGES=1000 BOUCLE_RETRO_EVERY_DAYS=2
  retro_last_run_read() { echo "2000-01-01T00:00:00Z"; }
  forge_mr_count_merged_since() { : > "$TMP/api-called"; }
  run retro_threshold_reached
  assert_success
  [ ! -e "$TMP/api-called" ]
}

@test "retro threshold: a flaky forge API fails CLOSED (a flaky API must not spam retros)" {
  lib
  unset BOUCLE_RETRO_ENABLED || true
  export BOUCLE_RETRO_EVERY_MERGES=2 BOUCLE_RETRO_EVERY_DAYS=3650
  retro_last_run_read() { date -u +%Y-%m-%dT%H:%M:%SZ; }
  forge_mr_count_merged_since() { return 1; }
  run retro_threshold_reached
  assert_failure
}

@test "retro: a disabled retro never reports its threshold reached" {
  lib
  export BOUCLE_RETRO_ENABLED=false
  retro_last_run_read() { :; }
  run retro_threshold_reached
  assert_failure
}

@test "retro: record_run appends through the metrics git helper and refuses non-JSON" {
  lib
  boucle_metrics_git_append() { printf '%s|%s\n' "$1" "$(cat "$2")"; }
  run retro_record_run '{"timestamp":"2026-10-17T00:00:00Z","window":"x"}'
  assert_success
  assert_output --partial "retros.jsonl|"
  assert_output --partial '"timestamp":"2026-10-17T00:00:00Z"'

  run retro_record_run 'not json'
  assert_failure
}

# ── dispatch guard ─────────────────────────────────────────────────────

@test "dispatch: boucle:retro and boucle:report are recognised as retro artefacts (#139)" {
  # shellcheck source=/dev/null
  . "$REPO/lib/boucle-ci/dispatch.sh"
  run dispatch_retro_artifact "boucle:todo,boucle:retro"
  assert_success
  run dispatch_retro_artifact "boucle:report"
  assert_success
  run dispatch_retro_artifact "boucle:triage"
  assert_failure
  run dispatch_retro_artifact ""
  assert_failure
}

@test "dispatch: the retro guard sits before the unlabeled-open route (#139)" {
  guard_line=$(grep -n 'Retro artefact guard' "$REPO/lib/boucle-ci/dispatch.sh" | head -1 | cut -d: -f1)
  triage_line=$(grep -n 'grep -q "boucle:triage"' "$REPO/lib/boucle-ci/dispatch.sh" | tail -1 | cut -d: -f1)
  [ -n "$guard_line" ] && [ -n "$triage_line" ]
  [ "$guard_line" -lt "$triage_line" ]
}

@test "dispatch: the retro guard runs before the bot-assignment triage route (N4)" {
  # A boucle:retro report must be a noop even when the bot was just
  # assigned: the assignment branch is an entry route that precedes label
  # routing, so a guard below it would let the loop adopt its own report.
  guard_line=$(grep -n 'Retro artefact guard' "$REPO/lib/boucle-ci/dispatch.sh" | head -1 | cut -d: -f1)
  bot_line=$(grep -n 'BOT_JUST_ASSIGNED" = "true"' "$REPO/lib/boucle-ci/dispatch.sh" | head -1 | cut -d: -f1)
  [ -n "$guard_line" ] && [ -n "$bot_line" ]
  [ "$guard_line" -lt "$bot_line" ]
  # The guard itself exits through dispatch_noop for the label.
  block=$(awk '/Retro artefact guard/,/^  fi$/' "$REPO/lib/boucle-ci/dispatch.sh")
  echo "$block" | grep -q 'dispatch_retro_artifact'
  echo "$block" | grep -q 'dispatch_noop'
}

# ── upstream forge helpers ─────────────────────────────────────────────

@test "github: forge_issue_list_in prints number-tab-title-tab-created lines and excludes PRs" {
  run bash -c '
    gh() {
      [ "$1" = "api" ] || return 0
      printf "[{\"number\":7,\"title\":\"First\",\"created_at\":\"2026-09-01T00:00:00Z\",\"pull_request\":null},{\"number\":8,\"title\":\"A PR\",\"created_at\":\"2026-09-02T00:00:00Z\",\"pull_request\":{}}]\n"
    }
    source "$1/bin/forge/github.sh"
    forge_issue_list_in "owner/repo" "tok" "boucle:report"
  ' _ "$REPO"
  assert_success
  # created_at rides the SAME response: the retro digest reports the proposal
  # lane's age from it without a second fetch.
  assert_output $'7\tFirst\t2026-09-01T00:00:00Z'
}

@test "github: the upstream helpers return non-zero on API error (never a silent success)" {
  run bash -c '
    gh() { return 22; }
    source "$1/bin/forge/github.sh"
    forge_issue_create_in "owner/repo" "tok" "t" "b" "boucle:report" && echo UNEXPECTED-OK
  ' _ "$REPO"
  assert_failure
  refute_output --partial "UNEXPECTED-OK"

  run bash -c '
    gh() { return 22; }
    source "$1/bin/forge/github.sh"
    forge_pr_create_in "owner/repo" "tok" "t" "retro/slug" "main" "b" && echo UNEXPECTED-OK
  ' _ "$REPO"
  assert_failure
  refute_output --partial "UNEXPECTED-OK"
}

# ── wiring ─────────────────────────────────────────────────────────────

@test "wiring: both retro roles are registered in jc with fallbacks, timeouts and the post guard" {
  run grep -Fq 'retro-impl) FALLBACK_MODEL="${BOUCLE_FALLBACK_MODEL_RETRO_IMPL:-deepseek-v4.1-flash}"' "$REPO/bin/jc"
  assert_success
  run grep -Fq 'retro) FALLBACK_MODEL="${BOUCLE_FALLBACK_MODEL_RETRO:-glm-5.3-flash}"' "$REPO/bin/jc"
  assert_success
  run grep -Fq 'retro-impl) AGENT_TIMEOUT="12m"' "$REPO/bin/jc"
  assert_success
  run grep -Fq 'triage | reviewer | e2e | retro)' "$REPO/bin/jc"
  assert_success
  # A dash in a role would break ${!VAR} indirect expansion: the override
  # name must sanitise it to BOUCLE_MODEL_RETRO_IMPL.
  run grep -Fq "tr '[:lower:]-' '[:upper:]_'" "$REPO/bin/jc"
  assert_success
  # The retro-impl invocation prompt must point at the scrubbing helper, not
  # the raw forge function (dry-run and scrub are enforced only in the helper).
  run grep -Fq 'bin/retro-post\" pr' "$REPO/bin/jc"
  assert_success
  run grep -Fq 'open the PR with forge_pr_create_in' "$REPO/bin/jc"
  assert_failure
}

@test "wiring: doctor checks both agent files and advises on a token-less retro" {
  run grep -Fq 'for role in triage worker reviewer e2e retro retro-impl' "$REPO/bin/doctor"
  assert_success

  run env -i PATH="$PATH" HOME="$HOME" BOUCLE_LLM_API_KEY=k bash bin/doctor --audit
  assert_success
  assert_output --partial "BOUCLE_RETRO_ENABLED=true without BOUCLE_UPSTREAM_TOKEN"

  run env -i PATH="$PATH" HOME="$HOME" BOUCLE_LLM_API_KEY=k BOUCLE_UPSTREAM_TOKEN=t bash bin/doctor --audit
  assert_success
  refute_output --partial "without BOUCLE_UPSTREAM_TOKEN"

  run env -i PATH="$PATH" HOME="$HOME" BOUCLE_LLM_API_KEY=k BOUCLE_RETRO_ENABLED=false bash bin/doctor --audit
  assert_success
  refute_output --partial "without BOUCLE_UPSTREAM_TOKEN"
}
