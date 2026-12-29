#!/usr/bin/env bats
# shellcheck disable=SC2154 # BATS_TEST_DIRNAME is set by bats at runtime
# Retro stage + doctor hook + posting helpers (#139).
#
# The stage is the orchestration layer: it must be idempotent (threshold
# re-check), write-free in dry-run, fail-open on every unexpected error, and
# never lose the trigger state. The post helpers are the only place dry-run
# and anonymisation can be enforced IN CODE — a prompt cannot enforce either.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  REPO="$BATS_TEST_DIRNAME/.."
  TMP=$(mktemp -d)
  # Hermetic repository identity — see test/retro.bats: in CI the forge exports
  # the real checkout identity, which `_retro_is_upstream_repo` reads before
  # `origin`; a consumer fixture would resolve to the upstream and invert the
  # T2 gating assertions. Tests that need an identity export it explicitly.
  unset GITHUB_REPOSITORY GITHUB_SERVER_URL GITHUB_API_URL \
    CI_PROJECT_ID CI_PROJECT_NAME CI_PROJECT_PATH CI_REPOSITORY_URL \
    BOUCLE_PROJECT_ID BOUCLE_PROJECT_PATH || true
  mkdir -p "$TMP/home/bin" "$TMP/ws"

  # The fake bin/jc: records how it was invoked, writes the agent log the
  # stage parses, and can emit a pinned summary tail / fail on demand.
  cat > "$TMP/home/bin/jc" << 'EOF'
#!/usr/bin/env bash
echo "JC:$*" >> "$CAPTURE"
echo "JC-ROLE:${BOUCLE_ROLE:-unset}" >> "$CAPTURE"
echo "JC-DIGEST:${BOUCLE_RETRO_DIGEST:-unset}" >> "$CAPTURE"
if [ -n "${BOUCLE_MOCK_JC_SUMMARY:-}" ]; then
  mkdir -p "$BOUCLE_WORKSPACE/.boucle-state" 2> /dev/null || true
  printf '%s\n' "$BOUCLE_MOCK_JC_SUMMARY" > "$BOUCLE_WORKSPACE/.boucle-state/agent-output.log"
  printf '%s\n' "$BOUCLE_MOCK_JC_SUMMARY"
fi
exit "${BOUCLE_MOCK_JC_RC:-0}"
EOF
  chmod +x "$TMP/home/bin/jc"
}

teardown() {
  cd "$BATS_TEST_DIRNAME" 2> /dev/null || cd / || true
  rm -rf "$TMP"
}

# stage [setup-snippet]
#
# Run boucle_ci_retro in a controlled shell: the real toggles/scrub from
# lib/boucle.sh, a stubbed threshold/window/digest/bookkeeping, and the fake
# BOUCLE_HOME/bin/jc. The setup snippet overrides any of them.
stage() {
  local setup="${1:-:}"
  bash -c "
    set -euo pipefail
    export BOUCLE_HOME='$TMP/home'
    export BOUCLE_WORKSPACE='$TMP/ws'
    export BOUCLE_FORGE=github
    export BOUCLE_ENABLED=true
    export BOUCLE_RETRO_ENABLED=true
    export BOUCLE_UPSTREAM_TOKEN=tok
    export BOUCLE_UPSTREAM_REPO=ankaboot-source/boucle
    export BOUCLE_PROJECT_PATH=someone/consumer
    export GITHUB_REPOSITORY=someone/consumer
    export CAPTURE='$TMP/capture'
    export TMP='$TMP'
    source '$REPO/lib/boucle.sh' 2> /dev/null || true
    source '$REPO/lib/boucle-ci/retro.sh' 2> /dev/null || true
    retro_threshold_reached() { return 0; }
    # LLM readiness is not what these tests exercise (#157 has its own
    # tests in retro.bats); stub it ready so the harness stays hermetic —
    # the real helper would consult the runner's HOME.
    retro_llm_ready() { return 0; }
    retro_last_run_read() { echo '2026-10-01T00:00:00Z'; }
    _retro_build_digest() { printf '# digest\n' > \"\$1\"; }
    retro_record_run() { echo \"RECORD:\$1\" >> \"\$CAPTURE\"; }
    forge_issue_list_by_label() { echo '[]'; }
    forge_issue_close() { echo \"CLOSE:\$1\" >> \"\$CAPTURE\"; }
    _retro_t2_chain() { echo \"T2:\$1\" >> \"\$CAPTURE\"; }
    retro_contribute_enabled() { return 1; }
    $setup
    boucle_ci_retro
  "
}

# ── Guards ──────────────────────────────────────────────────────────────

@test "stage: BOUCLE_ENABLED other than true skips without invoking the agent" {
  run stage "export BOUCLE_ENABLED=false"
  assert_success
  assert_output --partial "retro stage disabled"
  [ ! -e "$TMP/capture" ]
}

@test "stage: an absent or empty BOUCLE_ENABLED (GitHub env reality) does not disable — the agent runs" {
  # GitHub's workflow env block does not export BOUCLE_ENABLED: the repo
  # Variable only reaches the job `if:` gate, so by the time a shell runs the
  # variable is absent. The stage relies on that gate.
  run stage "unset BOUCLE_ENABLED"
  assert_success
  run cat "$TMP/capture"
  assert_output --partial "JC-ROLE:retro"

  rm -f "$TMP/capture"
  run stage "export BOUCLE_ENABLED="
  assert_success
  run cat "$TMP/capture"
  assert_output --partial "JC-ROLE:retro"
}

@test "stage: retro disabled by toggle skips without invoking the agent" {
  run stage "export BOUCLE_RETRO_ENABLED=false"
  assert_success
  assert_output --partial "retro disabled"
  [ ! -e "$TMP/capture" ]
}

@test "stage: enabled without an upstream token skips cleanly (audit carries the advisory)" {
  run stage "export BOUCLE_UPSTREAM_TOKEN="
  assert_success
  assert_output --partial "no upstream token"
  [ ! -e "$TMP/capture" ]
}

@test "stage: threshold false is a no-op — the doctor's pre-check cannot double-fire" {
  run stage "retro_threshold_reached() { return 1; }"
  assert_success
  assert_output --partial "threshold not reached"
  [ ! -e "$TMP/capture" ]
}

# ── Happy path ──────────────────────────────────────────────────────────

@test "stage: runs the agent, records the run, closes the previous report" {
  cat > "$TMP/reports.json" << 'EOF'
[{"iid":"99","state":"opened","created_at":"2026-09-01T00:00:00Z"},
 {"iid":"100","state":"opened","created_at":"2026-10-01T00:00:00Z"}]
EOF
  run stage "export BOUCLE_MOCK_JC_SUMMARY='[boucle:retro] summary: created=101 created=102 enriched=42 report=100 implementable=101'; forge_issue_list_by_label() { cat \$TMP/reports.json; }"
  assert_success

  run cat "$TMP/capture"
  assert_output --partial "JC:retro"
  assert_output --partial "JC-ROLE:retro"
  assert_output --partial "JC-DIGEST:$TMP/ws/.boucle-state/retro/digest.md"
  # The record carries the counts and the window, and dry_run=false.
  assert_output --partial "RECORD:{"
  assert_output --partial '"created":2'
  assert_output --partial '"enriched":1'
  assert_output --partial '"report":"100"'
  assert_output --partial '"implementable":"101"'
  assert_output --partial '"dry_run":false'
  assert_output --partial '"window":"2026-10-01T00:00:00Z"'
  # The report just created is kept; the previous ones are closed.
  assert_output --partial "CLOSE:99"
  refute_output --partial "CLOSE:100"
  # T2 is off on a consumer (contribute=false by default in the stub).
  refute_output --partial "T2:"
}

@test "stage: the summary parser tolerates no created/enriched and none-values" {
  run stage "export BOUCLE_MOCK_JC_SUMMARY='[boucle:retro] summary: created=none enriched=none report=7 implementable=none'"
  assert_success
  assert_output --partial "[retro] result: created=none enriched=none report=7 implementable=none"
  run cat "$TMP/capture"
  assert_output --partial '"created":0'
  assert_output --partial '"enriched":0'
}

# ── Dry-run ─────────────────────────────────────────────────────────────

@test "stage: dry-run posts nothing but advances the cadence with a dry_run record (S5)" {
  run stage "export BOUCLE_RETRO_DRY_RUN=true BOUCLE_MOCK_JC_SUMMARY='[boucle:retro] summary: created=none enriched=none report=none implementable=none'"
  assert_success
  assert_output --partial "dry-run: analysis only"
  assert_output --partial "dry-run: recorded the run"
  assert_output --partial "dry-run: skip closing the previous report"
  assert_output --partial "dry-run: skip T2 contribution"

  run cat "$TMP/capture"
  assert_output --partial "JC:retro"
  # The record advances the cadence; without it every sweep looks like a
  # first run and the doctor re-chains a 30-step retro each time.
  assert_output --partial "RECORD:"
  assert_output --partial '"dry_run":true'
  refute_output --partial "CLOSE:"
  refute_output --partial "T2:"
}

@test "stage: BOUCLE_RETRO_FORCE skips the threshold re-check (S5)" {
  run stage "export BOUCLE_RETRO_FORCE=true BOUCLE_MOCK_JC_SUMMARY='[boucle:retro] summary: created=none enriched=none report=7 implementable=none'; retro_threshold_reached() { return 1; }"
  assert_success
  assert_output --partial "BOUCLE_RETRO_FORCE=true"
  assert_output --partial "threshold re-check skipped"
  run cat "$TMP/capture"
  assert_output --partial "JC:retro"
}

# ── Fail-open / exit semantics ───────────────────────────────────────────

@test "stage: an agent exit 3/4 propagates (bin/jc's silent-failure contract)" {
  run stage "export BOUCLE_MOCK_JC_RC=3"
  assert_failure 3
  assert_output --partial "silent-failure/provider contract"
  run cat "$TMP/capture"
  refute_output --partial "RECORD:"
}

@test "stage: a digest build failure is fail-open — exit 0, no agent" {
  run stage "_retro_build_digest() { return 1; }"
  assert_success
  assert_output --partial "could not build the window digest"
  [ ! -e "$TMP/capture" ]
}

# ── T2 gating ───────────────────────────────────────────────────────────

@test "stage: T2 runs only when contribution is enabled AND implementable is parsed" {
  run stage "retro_contribute_enabled() { return 0; }; export BOUCLE_MOCK_JC_SUMMARY='[boucle:retro] summary: created=none enriched=none report=7 implementable=101'"
  assert_success
  run cat "$TMP/capture"
  assert_output --partial "T2:101"
}

@test "stage: T2 is not run for implementable=none, even when contribution is enabled" {
  run stage "retro_contribute_enabled() { return 0; }; export BOUCLE_MOCK_JC_SUMMARY='[boucle:retro] summary: created=none enriched=none report=7 implementable=none'"
  assert_success
  assert_output --partial "no implementable proposal"
  run cat "$TMP/capture"
  refute_output --partial "T2:"
}

@test "stage: T2 disabled leaves the upstream issue+plan as the only output" {
  run stage "export BOUCLE_MOCK_JC_SUMMARY='[boucle:retro] summary: created=none enriched=none report=7 implementable=101'"
  assert_success
  assert_output --partial "T2 disabled for this repo"
  run cat "$TMP/capture"
  refute_output --partial "T2:"
}

# ── T2 workspace lifecycle (B2) + transcript preservation (N3) ─────────

@test "T2: the tokenized workspace is cleaned on exit and the retro transcript is preserved" {
  mkdir -p "$TMP/ws/.boucle-state"
  printf 'RETRO-TRANSCRIPT\n' > "$TMP/ws/.boucle-state/agent-output.log"
  mkdir -p "$TMP/home/bin"
  cat > "$TMP/home/bin/jc" << 'EOF'
#!/usr/bin/env bash
printf 'IMPL-TRANSCRIPT\n' > "$BOUCLE_WORKSPACE/.boucle-state/agent-output.log"
echo "JC:$*"
EOF
  chmod +x "$TMP/home/bin/jc"

  run bash -c "
    set -euo pipefail
    export BOUCLE_HOME='$TMP/home' BOUCLE_WORKSPACE='$TMP/ws'
    export BOUCLE_UPSTREAM_REPO=owner/upstream BOUCLE_UPSTREAM_TOKEN=tok
    source '$REPO/lib/boucle.sh' 2> /dev/null || true
    source '$REPO/lib/boucle-ci/retro.sh' 2> /dev/null || true
    retro_contribute_enabled() { return 0; }
    _retro_upstream() { echo '{\"title\":\"Fix the thing\",\"description\":\"do it\"}'; }
    _retro_prepare_workspace() {
      mkdir -p '$TMP/ws/.boucle-state/retro-workspace'
      echo '$TMP/ws/.boucle-state/retro-workspace'
    }
    _retro_t2_chain 42
  "
  assert_success
  assert_output --partial "T2: implementing #42"
  # B2: the cleanup target survives the command substitution — before the
  # fix, _RETRO_T2_WORKSPACE was set in the subshell and this dir stayed.
  [ ! -e "$TMP/ws/.boucle-state/retro-workspace" ]
  # N3: both transcripts survive bin/jc truncating the per-run log.
  run cat "$TMP/ws/.boucle-state/retro-agent-output.log"
  assert_output --partial "RETRO-TRANSCRIPT"
  run cat "$TMP/ws/.boucle-state/agent-output.log"
  assert_output --partial "IMPL-TRANSCRIPT"
}

@test "T2: the cleanup trap covers the 45m job's TERM and INT, not only EXIT" {
  run grep -Fq "trap '_retro_t2_cleanup' EXIT" "$REPO/lib/boucle-ci/retro.sh"
  assert_success
  run grep -Fq "trap '_retro_t2_cleanup; exit 143' TERM" "$REPO/lib/boucle-ci/retro.sh"
  assert_success
  run grep -Fq "trap '_retro_t2_cleanup; exit 130' INT" "$REPO/lib/boucle-ci/retro.sh"
  assert_success
}

@test "artifacts: the depth-1 retro logs are explicitly listed on both forges (N6)" {
  run grep -Fq '.boucle-state/retro-agent-output.log' "$REPO/.gitlab-ci.yml"
  assert_success
  run grep -Fq '.boucle-state/agent-output.log' "$REPO/.gitlab-ci.yml"
  assert_success
  # Exactly one GitHub job carries them — the retro job's upload.
  run grep -Fc '.boucle-state/retro-agent-output.log' "$REPO/.github/workflows/boucle.yml"
  assert_output "1"
  run grep -Fq '.boucle-state/agent-output.log' "$REPO/.github/workflows/boucle.yml"
  assert_success
}

# ── Doctor hook ─────────────────────────────────────────────────────────

@test "doctor hook: chains the retro stage when the threshold is reached" {
  run bash -c "
    set -euo pipefail
    source '$REPO/lib/boucle-ci/retro.sh' 2> /dev/null || true
    BOUCLE_ENABLED=true
    retro_enabled() { return 0; }
    retro_upstream_ready() { return 0; }
    retro_llm_ready() { return 0; }
    retro_threshold_reached() { return 0; }
    chain_to_role() { echo \"CHAIN:\$1:\$2\"; }
    boucle_retro_doctor_chain
  "
  assert_success
  assert_output --partial "retro due"
  assert_output --partial "CHAIN:retro:retro"
}

@test "doctor hook: quiet when the threshold is not reached, disabled or token-less" {
  run bash -c "
    set -euo pipefail
    source '$REPO/lib/boucle-ci/retro.sh' 2> /dev/null || true
    BOUCLE_ENABLED=true
    retro_enabled() { return 0; }
    retro_upstream_ready() { return 0; }
    retro_llm_ready() { return 0; }
    retro_threshold_reached() { return 1; }
    chain_to_role() { echo \"CHAIN:\$1:\$2\"; }
    boucle_retro_doctor_chain
  "
  assert_success
  refute_output --partial "CHAIN:"

  # An absent or empty BOUCLE_ENABLED is the GitHub env reality: the workflow
  # env block never exports it, only the job `if:` gate reads it. The hook
  # must still chain (the job gate has already handled the opt-out).
  run bash -c "
    set -euo pipefail
    source '$REPO/lib/boucle-ci/retro.sh' 2> /dev/null || true
    BOUCLE_ENABLED=
    retro_enabled() { return 0; }
    retro_upstream_ready() { return 0; }
    retro_llm_ready() { return 0; }
    retro_threshold_reached() { return 0; }
    chain_to_role() { echo \"CHAIN:\$1:\$2\"; }
    boucle_retro_doctor_chain
  "
  assert_success
  assert_output --partial "CHAIN:retro:retro"
}

@test "doctor hook: quiet without a usable token, even when due" {
  run bash -c "
    set -euo pipefail
    source '$REPO/lib/boucle-ci/retro.sh' 2> /dev/null || true
    BOUCLE_ENABLED=true
    retro_enabled() { return 0; }
    retro_upstream_ready() { return 1; }
    retro_threshold_reached() { return 0; }
    chain_to_role() { echo \"CHAIN:\$1:\$2\"; }
    boucle_retro_doctor_chain
  "
  assert_success
  refute_output --partial "CHAIN:"
}

@test "doctor hook: BOUCLE_RETRO_FORCE can never make the periodic trigger fire (S5)" {
  run bash -c "
    set -euo pipefail
    source '$REPO/lib/boucle-ci/retro.sh' 2> /dev/null || true
    BOUCLE_ENABLED=true BOUCLE_RETRO_FORCE=true
    retro_enabled() { return 0; }
    retro_upstream_ready() { return 0; }
    retro_llm_ready() { return 0; }
    retro_threshold_reached() { return 1; }
    chain_to_role() { echo \"CHAIN:\$1:\$2\"; }
    boucle_retro_doctor_chain
  "
  assert_success
  refute_output --partial "CHAIN:"
}

# ── Post helpers (dry-run + scrub, enforced in code) ─────────────────────

@test "post helpers: dry-run no-ops all four write paths and says so" {
  run bash -c "
    set -euo pipefail
    source '$REPO/lib/boucle.sh' 2> /dev/null || true
    source '$REPO/lib/boucle-ci/retro.sh' 2> /dev/null || true
    retro_scrub() { cat; }
    retro_dry_run() { return 0; }
    BOUCLE_UPSTREAM_REPO=owner/upstream
    forge_issue_create() { echo FORGE-LOCAL; }
    forge_issue_create_in() { echo FORGE-CREATE; }
    forge_issue_note_in() { echo FORGE-NOTE; }
    forge_pr_create_in() { echo FORGE-PR; }
    retro_post_report title body
    retro_post_create title body
    retro_post_enrich 5 body
    retro_post_pr title head main body
  "
  assert_success
  assert_output --partial "[retro] dry-run: skip local report issue"
  assert_output --partial "[retro] dry-run: skip upstream proposal issue"
  assert_output --partial "[retro] dry-run: skip upstream enrichment comment on #5"
  assert_output --partial "[retro] dry-run: skip upstream pull request"
  refute_output --partial "FORGE-"
}

@test "post helpers: every body is scrubbed before it leaves, and the ids are printed" {
  run bash -c "
    set -euo pipefail
    source '$REPO/lib/boucle.sh' 2> /dev/null || true
    source '$REPO/lib/boucle-ci/retro.sh' 2> /dev/null || true
    retro_scrub() { sed 's/CONSUMER/[consumer]/g'; }
    retro_dry_run() { return 1; }
    export BOUCLE_UPSTREAM_TOKEN=tok BOUCLE_UPSTREAM_REPO=owner/upstream
    forge_label_create() { :; }
    forge_label_create_in() { :; }
    forge_issue_create() { printf '%s' \"\$1\" > '$TMP/local-title.txt'; printf '%s' \"\$2\" > '$TMP/local-body.txt'; echo 7; }
    forge_issue_create_in() { echo \"CREATE-TITLE:\$3\" >&2; echo \"CREATE-BODY:\$4\" >&2; echo 42; }
    forge_issue_note_in() { echo \"NOTE-BODY:\$4\" >&2; return 0; }
    forge_pr_create_in() { echo \"PR-TITLE:\$3|HEAD:\$4|BASE:\$5\" >&2; echo \"PR-BODY:\$6\" >&2; echo 9; }
    retro_post_report 'title CONSUMER' 'body CONSUMER'
    retro_post_create 'title CONSUMER' 'body CONSUMER'
    retro_post_enrich 5 'body CONSUMER'
    retro_post_pr 'title CONSUMER' retro/slug main 'body CONSUMER'
  "
  assert_success
  assert_output --partial "[retro-post] report=7"
  assert_output --partial "[retro-post] created=42"
  assert_output --partial "[retro-post] enriched=5"
  assert_output --partial "[retro-post] pr=9"
  assert_output --partial "CREATE-TITLE:title [consumer]"
  assert_output --partial "CREATE-BODY:body [consumer]"
  assert_output --partial "NOTE-BODY:body [consumer]"
  assert_output --partial "PR-TITLE:title [consumer]|HEAD:retro/slug|BASE:main"
  assert_output --partial "PR-BODY:body [consumer]"
  refute_output --partial "CONSUMER"
  # The local report title AND body are scrubbed too (captured by the stub).
  run cat "$TMP/local-title.txt"
  assert_output "title [consumer]"
  run cat "$TMP/local-body.txt"
  assert_output "body [consumer]"
}

@test "post helpers: a title carrying a live-URL host is scrubbed (B3)" {
  run bash -c "
    set -euo pipefail
    source '$REPO/lib/boucle.sh' 2> /dev/null || true
    source '$REPO/lib/boucle-ci/retro.sh' 2> /dev/null || true
    export BOUCLE_LIVE_URL='https://site-urgence.pages.dev'
    SCRATCH='$TMP/live';
    mkdir -p \"\$SCRATCH\"
    cd \"\$SCRATCH\"
    export BOUCLE_UPSTREAM_TOKEN=tok BOUCLE_UPSTREAM_REPO=owner/upstream
    forge_label_create_in() { :; }
    forge_issue_create_in() { echo \"CREATE-TITLE:\$3\" >&2; echo 42; }
    retro_post_create 'failure on site-urgence.pages.dev' 'body'
  "
  assert_success
  assert_output --partial "CREATE-TITLE:failure on [consumer-host]"
}

@test "post helpers: a head branch that is not a branch name is rejected (B3)" {
  run bash -c "
    set -euo pipefail
    source '$REPO/lib/boucle.sh' 2> /dev/null || true
    source '$REPO/lib/boucle-ci/retro.sh' 2> /dev/null || true
    retro_scrub() { cat; }
    retro_dry_run() { return 1; }
    export BOUCLE_UPSTREAM_TOKEN=tok BOUCLE_UPSTREAM_REPO=owner/upstream
    forge_pr_create_in() { echo FORGE-PR; }
    retro_post_pr title 'bad head!' main body
  "
  assert_failure
  assert_output --partial "invalid head branch"
  refute_output --partial "FORGE-PR"
}

@test "post helpers: a missing upstream token fails loud, never posts" {
  run bash -c "
    set -euo pipefail
    source '$REPO/lib/boucle.sh' 2> /dev/null || true
    source '$REPO/lib/boucle-ci/retro.sh' 2> /dev/null || true
    retro_scrub() { cat; }
    retro_dry_run() { return 1; }
    retro_upstream_token() { return 1; }
    forge_issue_create_in() { echo FORGE-CREATE; }
    retro_post_create title body
  "
  assert_failure
  assert_output --partial "no upstream token"
  refute_output --partial "FORGE-CREATE"
}

@test "post helpers: on a GitLab consumer the upstream call loads the GitHub backend in a subshell" {
  mkdir -p "$TMP/home/bin/forge"
  cat > "$TMP/home/bin/forge/github.sh" << 'EOF'
forge_label_create_in() { :; }
forge_issue_create_in() { echo 99; }
EOF
  run bash -c "
    set -euo pipefail
    source '$REPO/lib/boucle.sh' 2> /dev/null || true
    source '$REPO/lib/boucle-ci/retro.sh' 2> /dev/null || true
    retro_scrub() { cat; }
    retro_dry_run() { return 1; }
    export BOUCLE_UPSTREAM_TOKEN=tok BOUCLE_UPSTREAM_REPO=owner/upstream BOUCLE_HOME='$TMP/home'
    retro_post_create title body
  "
  assert_success
  assert_output "[retro-post] created=99"
}

# ── Helpers: renumber map + value counting (N2/S3) ─────────────────────

@test "renumber map: deterministic #1..#N in order of first appearance (S3)" {
  run bash -c "source '$REPO/lib/boucle-ci/retro.sh' 2> /dev/null || true; printf '4242\n777\n4242\n999\n' | _retro_renumber_map"
  assert_success
  assert_output "$(printf '4242\t#1\n777\t#2\n999\t#3')"
}

@test "count_values: a no-match grep does not append a second zero (N2)" {
  # grep -c prints 0 AND exits 1; `|| echo 0` produced "0\n0" and the
  # record's jq --argjson refused it.
  run bash -c "source '$REPO/lib/boucle-ci/retro.sh' 2> /dev/null || true; _retro_count_values '101,102'"
  assert_output "2"
  run bash -c "source '$REPO/lib/boucle-ci/retro.sh' 2> /dev/null || true; _retro_count_values ''"
  assert_output "0"
  run bash -c "source '$REPO/lib/boucle-ci/retro.sh' 2> /dev/null || true; _retro_count_values none"
  assert_output "0"
}

@test "digest: consumer IIDs are renumbered — no raw issue number survives (S3)" {
  REMOTE="$TMP/remote.git"
  WORK="$TMP/digest-work"
  git init -q --bare "$REMOTE"
  git init -q "$WORK"
  git -C "$WORK" remote add origin "$REMOTE"
  git -C "$WORK" -c user.email=a@b -c user.name=a commit -q --allow-empty -m init
  git -C "$WORK" push -q origin HEAD:main
  git -C "$WORK" checkout -q --orphan boucle/metrics
  mkdir -p "$WORK/raw"
  printf '%s\n' \
    '{"schema":2,"timestamp":"2026-10-01T10:00:00Z","issue":"4242","terminal":"done"}' \
    '{"schema":2,"timestamp":"2026-10-02T10:00:00Z","issue":"777","terminal":"human"}' \
    > "$WORK/metrics.jsonl"
  printf '%s\n' '{"timestamp":"2026-10-01T09:00:00Z","role":"worker","iteration":1,"outcome":"committed"}' > "$WORK/raw/4242.jsonl"
  printf '%s\n' '{"timestamp":"2026-10-02T09:00:00Z","role":"worker","iteration":1,"outcome":"build-fail"}' > "$WORK/raw/777.jsonl"
  git -C "$WORK" add -A
  git -C "$WORK" -c user.email=a@b -c user.name=a commit -q -m metrics
  git -C "$WORK" push -q origin boucle/metrics

  run bash -c "
    set -euo pipefail
    unset GITHUB_REPOSITORY BOUCLE_PROJECT_ID BOUCLE_PROJECT_PATH || true
    export BOUCLE_WORKSPACE='$WORK' BOUCLE_HOME='$REPO'
    source '$REPO/lib/boucle.sh' 2> /dev/null || true
    source '$REPO/lib/boucle-ci/retro.sh' 2> /dev/null || true
    cd '$WORK'
    forge_issue_list_all() { echo '[{\"iid\":999,\"title\":\"Closed leak\",\"closed_at\":\"2026-10-03T00:00:00Z\"}]'; }
    retro_upstream_ready() { return 1; }
    _retro_build_digest '$TMP/digest.md' '2026-09-15T00:00:00Z'
  "
  assert_success
  run cat "$TMP/digest.md"
  refute_output --partial "4242"
  refute_output --partial "777"
  refute_output --partial "999"
  assert_output --partial '"issue":"#1"'
  assert_output --partial '"issue":"#2"'
  assert_output --partial "- #3 Closed leak"
}

# ── Digest: completeness cross-check (metrics blackout) ─────────────────
# A window with closed issues but ZERO metrics rows is a hollow retro: it
# renders clean while the primary evidence layer is absent. The digest MUST
# warn on it, MUST name a failed fetch differently from an empty one, and MUST
# stay silent when the window is genuinely quiet or the rows are present.

# digest_work <work-dir> [metrics-lines-file] [retros-lines-file] [raw-mode] [raw-dir]
# Bare origin + work clone whose `boucle/metrics` branch carries the given
# metrics.jsonl, optional retros.jsonl and one raw run row per issue it names.
# Without a metrics file the branch is never created — the fetch-failure path.
# raw-mode: files (default) writes one run row per issue; none writes no raw
# file; empty writes an empty raw/<iid>.jsonl. The #399 cases need the
# difference between "no per-issue file", "an empty one" and a readable one.
# raw-dir holds extra `<iid>.jsonl` rows appended to the issue's raw file
# before the push (e.g. reviewer rows declaring violated lessons).
digest_work() {
  local work="$1" metrics="${2:-}" retros="${3:-}" rawmode="${4:-files}" raw_dir="${5:-}"
  git init -q --bare "$TMP/remote.git"
  git init -q "$work"
  git -C "$work" remote add origin "$TMP/remote.git"
  git -C "$work" -c user.email=a@b -c user.name=a commit -q --allow-empty -m init
  git -C "$work" push -q origin HEAD:main
  [ -n "$metrics" ] || return 0
  git -C "$work" checkout -q --orphan boucle/metrics
  cp "$metrics" "$work/metrics.jsonl"
  [ -z "$retros" ] || cp "$retros" "$work/retros.jsonl"
  mkdir -p "$work/raw"
  if [ "$rawmode" != none ]; then
    # Tolerant per-line parse: the stray-line fixture still has to name its
    # issues, or the helper would silently produce no raw files.
    local id
    while IFS= read -r id; do
      [ -n "$id" ] || continue
      if [ "$rawmode" = empty ]; then
        : > "$work/raw/$id.jsonl"
      else
        printf '%s\n' '{"timestamp":"2026-10-01T09:00:00Z","role":"worker","iteration":1,"outcome":"committed"}' \
          > "$work/raw/$id.jsonl"
      fi
    done < <(jq -R -r 'fromjson? | .issue // empty' "$work/metrics.jsonl" 2> /dev/null || true)
  fi
  if [ -n "$raw_dir" ]; then
    local f
    for f in "$raw_dir"/*.jsonl; do
      [ -f "$f" ] || continue
      cat "$f" >> "$work/raw/$(basename "$f")"
    done
  fi
  git -C "$work" add -A
  git -C "$work" -c user.email=a@b -c user.name=a commit -q -m metrics
  git -C "$work" push -q origin boucle/metrics
}

# digest_run <work-dir> <out-file> <closed-issues-json> [setup-snippet]
digest_run() {
  local work="$1" out="$2" closed="$3" setup="${4:-:}"
  bash -c "
    set -euo pipefail
    unset GITHUB_REPOSITORY BOUCLE_PROJECT_ID BOUCLE_PROJECT_PATH || true
    export BOUCLE_WORKSPACE='$work' BOUCLE_HOME='$REPO'
    source '$REPO/lib/boucle.sh' 2> /dev/null || true
    source '$REPO/lib/boucle-ci/retro.sh' 2> /dev/null || true
    cd '$work'
    forge_issue_list_all() { echo '$closed'; }
    retro_upstream_ready() { return 1; }
    $setup
    _retro_build_digest '$out' '2026-09-15T00:00:00Z'
  "
}

@test "digest: closed issues with zero metrics rows warn — blackout, never a clean empty window" {
  WORK="$TMP/blackout-work"
  : > "$TMP/empty-metrics.jsonl"
  digest_work "$WORK" "$TMP/empty-metrics.jsonl"

  run digest_run "$WORK" "$TMP/blackout.md" \
    '[{"id":11,"title":"One","closed_at":"2026-10-03T00:00:00Z","labels":["boucle:done"]},{"id":12,"title":"Two","closed_at":"2026-10-04T00:00:00Z","labels":["boucle:done"]},{"id":13,"title":"Old","closed_at":"2026-08-01T00:00:00Z"}]'
  assert_success
  # The machine-readable escalation is printed on stdout, beside the digest:
  # a warning that lives only in a file the agent reads is not actionable by CI.
  assert_output --partial "metrics_blackout=never-populated"
  run cat "$TMP/blackout.md"
  # The count is window-scoped (the August issue is out) and names the two
  # fault modes apart: fetched-but-empty is NOT a failed fetch. With no
  # metrics_publish event anywhere, the cause is named as unwired rather than
  # offered as a disjunction with "rows dropped".
  assert_output --partial "WARNING: metrics blackout — 0 metrics rows for 2 closed issue(s) in window; the retro evidence layer is missing: unwired — no metrics_publish event anywhere for the window: the terminal transition never invoked the collector."
  assert_output --partial "fetched: yes, 0 issue rows on the branch"
  refute_output --partial "collector unwired or never ran"
  assert_output --partial "metrics rows: 0 in window, 0 on branch"
  assert_output --partial "last metrics row: never"
  assert_output --partial "last issue row: never"
  assert_output --partial "list: raw file names — fallback raw-scan-empty (window query skipped, 0 id(s); raw scan empty)"
  # The per-issue section must not read as "no data"; it points at the finding.
  assert_output --partial "metrics blackout"
  refute_output --partial "no metrics data in this window"
}

@test "digest: metrics rows present render as today — no warning, no noise" {
  WORK="$TMP/present-work"
  printf '%s\n' \
    '{"schema":2,"timestamp":"2026-10-01T10:00:00Z","issue":"4242","terminal":"done"}' \
    '{"schema":2,"timestamp":"2026-10-02T10:00:00Z","issue":"777","terminal":"human"}' \
    > "$TMP/present-metrics.jsonl"
  digest_work "$WORK" "$TMP/present-metrics.jsonl"

  run digest_run "$WORK" "$TMP/present.md" \
    '[{"id":42,"title":"Closed","closed_at":"2026-10-03T00:00:00Z"}]'
  assert_success
  run cat "$TMP/present.md"
  # The banner prefix and the word "blackout" are unique to a real banner: no
  # other digest line carries them, so a grep for either cannot false-positive.
  refute_output --partial "WARNING: metrics blackout"
  refute_output --partial "blackout"
  assert_output --partial "fetched: yes;"
  assert_output --partial "metrics rows: 2 in window, 2 on branch"
  assert_output --partial "issue rows: 2 read (2 id(s) matched, bound 40)"
  assert_output --partial "last metrics row: 2026-10-02T10:00:00Z"
}

@test "digest: an empty per-issue fetch is INCONSISTENT, never a quiet zero (#399)" {
  # The cited window: the metrics summary backs in-window measurements, but
  # the bounded per-issue fetch reads no raw file. `issue rows: 0` beside a
  # window-internal `last issue row` used to render as a clean window.
  WORK="$TMP/empty-backend-work"
  printf '%s\n' \
    '{"schema":2,"timestamp":"2026-10-01T10:00:00Z","issue":"4242","terminal":"done"}' \
    '{"schema":2,"timestamp":"2026-10-02T10:00:00Z","issue":"777","terminal":"human"}' \
    > "$TMP/empty-backend-metrics.jsonl"
  digest_work "$WORK" "$TMP/empty-backend-metrics.jsonl" "" none

  run digest_run "$WORK" "$TMP/empty-backend.md" \
    '[{"id":42,"title":"Closed","closed_at":"2026-10-03T00:00:00Z","labels":["boucle:done"]}]'
  assert_success
  # The stdout classification names both the contradiction and the fetch
  # state, so CI sees a degraded digest instead of a contradictory one.
  assert_output --partial "metrics_digest=degraded reason=empty-backed-fetch"
  assert_output --partial "fetch=raw-missing"
  assert_output --partial "fallback=none"
  run cat "$TMP/empty-backend.md"
  assert_output --partial "issue rows: 0 read (2 id(s) matched, bound 40)"
  assert_output --partial "measurements: 2 in window"
  assert_output --partial "per-issue files: 0 read of 2 selected (2 missing, 0 empty; 2 required)"
  assert_output --partial "fetch: raw-missing"
  assert_output --partial "last issue row: 2026-10-02T10:00:00Z"
  assert_output --partial "INCONSISTENT: 2 measurement row(s) in this window back a per-issue fetch that read 0"
  # The per-issue section must point at the finding, not read as "no data".
  refute_output --partial "no metrics data in this window"
  assert_output --partial "the detail is unavailable, not absent"
}

@test "digest: a coverage row is not a measurement — no false inconsistency (#399)" {
  # The other branch of the cited contradiction: the window-internal "last
  # issue row" was a coverage row, which the digest's own vocabulary says is
  # never a measurement. It must not produce an inconsistency claim.
  WORK="$TMP/coverage-last-work"
  printf '%s\n' \
    '{"schema":3,"timestamp":"2026-10-02T12:00:00Z","issue":"4242","terminal":"closed","coverage":"no-data","telemetry_gap":["no_health_data","close_without_collected_run"]}' \
    > "$TMP/coverage-last-metrics.jsonl"
  digest_work "$WORK" "$TMP/coverage-last-metrics.jsonl" "" none

  run digest_run "$WORK" "$TMP/coverage-last.md" \
    '[{"id":42,"title":"Closed","closed_at":"2026-10-03T00:00:00Z","labels":["boucle:done"]}]'
  assert_success
  refute_output --partial "metrics_digest=degraded"
  run cat "$TMP/coverage-last.md"
  assert_output --partial "measurements: 0 in window"
  assert_output --partial "last issue row: never"
  assert_output --partial "fetch: no-measurement"
  refute_output --partial "INCONSISTENT:"
  # The coverage line names the gap; the data-source line must not call the
  # expected absence of a health log a failed fetch.
  assert_output --partial "metrics_coverage: 0/1"
  assert_output --partial "coverage rows: 1"
}

@test "digest: a stray non-JSON line no longer empties the bounded fetch (#399)" {
  # Slurp mode (`jq -s`) died on the first malformed line. That emptied the
  # window list and the per-issue rows while the per-line counts still saw the
  # rows — the contradiction this issue reports.
  WORK="$TMP/stray-work"
  printf '%s\n' \
    '{"schema":2,"timestamp":"2026-10-01T10:00:00Z","issue":"4242","terminal":"done"}' \
    '{"schema":2,"timestamp":"2026-10-02T10:00:00Z","issue":"777","terminal":"human"}' \
    'not json at all' \
    > "$TMP/stray-metrics.jsonl"
  digest_work "$WORK" "$TMP/stray-metrics.jsonl"

  run digest_run "$WORK" "$TMP/stray.md" \
    '[{"id":42,"title":"Closed","closed_at":"2026-10-03T00:00:00Z","labels":["boucle:done"]}]'
  assert_success
  refute_output --partial "metrics_digest=degraded"
  run cat "$TMP/stray.md"
  assert_output --partial "issue rows: 2 read (2 id(s) matched, bound 40)"
  assert_output --partial "per-issue files: 2 read of 2 selected (0 missing, 0 empty; 2 required)"
  assert_output --partial "fetch: ok"
  assert_output --partial "list: metrics window (2 id(s) matched, bound 40)"
  refute_output --partial "INCONSISTENT:"
}

@test "digest: a query failure falls back by name, and an empty backed fetch is flagged (#399)" {
  # A synthetic window-query failure with an empty backed fetch: the digest
  # must fall back to the raw scan, flag the contradiction, and carry the
  # fallback name in the machine-readable stdout classification.
  WORK="$TMP/query-fallback-work"
  printf '%s\n' \
    '{"schema":2,"timestamp":"2026-10-01T10:00:00Z","issue":"4242","terminal":"done"}' \
    '{"schema":2,"timestamp":"2026-10-02T10:00:00Z","issue":"777","terminal":"human"}' \
    > "$TMP/query-fallback-metrics.jsonl"
  digest_work "$WORK" "$TMP/query-fallback-metrics.jsonl" "" empty

  run digest_run "$WORK" "$TMP/query-fallback.md" \
    '[{"id":42,"title":"Closed","closed_at":"2026-10-03T00:00:00Z","labels":["boucle:done"]}]' \
    'jq() { case "$*" in *"--argjson max"*) return 1 ;; esac; command jq "$@"; }'
  assert_success
  assert_output --partial "metrics_digest=degraded reason=empty-backed-fetch"
  assert_output --partial "fetch=raw-empty"
  assert_output --partial "fallback=raw-scan"
  run cat "$TMP/query-fallback.md"
  assert_output --partial "list: raw file names — fallback raw-scan (window query error, 0 id(s); 2 file(s) scanned)"
  assert_output --partial "fetch: raw-empty"
  assert_output --partial "INCONSISTENT:"
}

@test "digest: a partially unreadable fetch is degraded and counted (#399)" {
  WORK="$TMP/partial-fetch-work"
  printf '%s\n' \
    '{"schema":2,"timestamp":"2026-10-01T10:00:00Z","issue":"4242","terminal":"done"}' \
    '{"schema":2,"timestamp":"2026-10-02T10:00:00Z","issue":"777","terminal":"human"}' \
    > "$TMP/partial-fetch-metrics.jsonl"
  digest_work "$WORK" "$TMP/partial-fetch-metrics.jsonl"
  : > "$WORK/raw/777.jsonl"
  git -C "$WORK" add -A
  git -C "$WORK" -c user.email=a@b -c user.name=a commit -q -m "empty one raw file"
  git -C "$WORK" push -q origin boucle/metrics

  run digest_run "$WORK" "$TMP/partial-fetch.md" \
    '[{"id":42,"title":"Closed","closed_at":"2026-10-03T00:00:00Z","labels":["boucle:done"]}]'
  assert_success
  assert_output --partial "metrics_digest=degraded reason=partial"
  assert_output --partial "fetch=partial"
  run cat "$TMP/partial-fetch.md"
  assert_output --partial "issue rows: 1 read (2 id(s) matched, bound 40)"
  assert_output --partial "per-issue files: 1 read of 2 selected (0 missing, 1 empty; 2 required)"
  assert_output --partial "DEGRADED: the per-issue fetch is incomplete"
  refute_output --partial "INCONSISTENT:"
}

@test "digest: a genuinely quiet window stays silent — no closed issues, no metrics rows" {
  WORK="$TMP/quiet-work"
  : > "$TMP/empty-metrics.jsonl"
  digest_work "$WORK" "$TMP/empty-metrics.jsonl"

  run digest_run "$WORK" "$TMP/quiet.md" '[{"id":7,"title":"Long closed","closed_at":"2026-01-01T00:00:00Z"}]'
  assert_success
  run cat "$TMP/quiet.md"
  refute_output --partial "WARNING: metrics blackout"
  refute_output --partial "blackout"
  assert_output --partial "fetched: yes, 0 issue rows on the branch"
}

@test "digest: a failed fetch is named as such, and a closed-issue window still warns" {
  WORK="$TMP/nofetch-work"
  digest_work "$WORK"

  run digest_run "$WORK" "$TMP/nofetch.md" \
    '[{"id":9,"title":"Closed","closed_at":"2026-10-03T00:00:00Z","labels":["boucle:done"]}]'
  assert_success
  # A failed fetch is not the same claim as a fetched-but-empty branch: the
  # machine marker says `unreachable`, never `never-populated`.
  assert_output --partial "metrics_blackout=unreachable"
  run cat "$TMP/nofetch.md"
  assert_output --partial "fetch failed — boucle/metrics unavailable (branch, credential or remote missing)"
  assert_output --partial "WARNING: metrics blackout — 0 metrics rows for 1 closed issue(s) in window"
  refute_output --partial "fetched: yes, 0 rows"
}

# ── Wired mid-window: a fixed collector must not page a human ─────────────
# Every terminal in a window can precede the commit that wired the terminal
# publish hook. The branch then proves the push path works (heartbeat) and the
# hook IS defined at the synced engine tip, yet events = 0. That is not
# "unwired": the fix landed after the window's terminals. It deserves one more
# window, not a human code fix — and MUST escalate if the next window is again
# row-less.

@test "digest: row-less window with a heartbeat and the hook is wired-mid-window, not unwired" {
  WORK="$TMP/wired-mid-work"
  printf '%s\n' '{"schema":1,"timestamp":"2026-10-02T09:00:00Z","event":"heartbeat","source":"doctor"}' \
    > "$TMP/wired-mid-metrics.jsonl"
  digest_work "$WORK" "$TMP/wired-mid-metrics.jsonl"

  run digest_run "$WORK" "$TMP/wired-mid.md" \
    '[{"id":21,"title":"Closed","closed_at":"2026-10-03T00:00:00Z","labels":["boucle:done"]}]'
  assert_success
  assert_output --partial "metrics_blackout=wired-mid-window"
  refute_output --partial "metrics_blackout=never-populated"
  run cat "$TMP/wired-mid.md"
  assert_output --partial "WARNING: metrics blackout"
  assert_output --partial "wired-mid-window — the terminal publish hook is defined at the synced engine tip"
  refute_output --partial "unwired —"
}

@test "digest: wired-mid-window needs a heartbeat INSIDE the window — an old one stays unwired" {
  WORK="$TMP/old-heartbeat-work"
  printf '%s\n' '{"schema":1,"timestamp":"2026-08-01T09:00:00Z","event":"heartbeat","source":"doctor"}' \
    > "$TMP/old-heartbeat-metrics.jsonl"
  digest_work "$WORK" "$TMP/old-heartbeat-metrics.jsonl"

  run digest_run "$WORK" "$TMP/old-heartbeat.md" \
    '[{"id":22,"title":"Closed","closed_at":"2026-10-03T00:00:00Z","labels":["boucle:done"]}]'
  assert_success
  assert_output --partial "metrics_blackout=never-populated"
  refute_output --partial "wired-mid-window"
  run cat "$TMP/old-heartbeat.md"
  assert_output --partial "unwired — no metrics_publish event anywhere"
  assert_output --partial "heartbeats: 1 on branch"
}

@test "digest: an engine without the terminal hook stays unwired even with a heartbeat" {
  # The hook check is what separates "wired after the terminals" from "never
  # wired": a consumer whose synced engine predates the hook has the heartbeat
  # (the append path works) but no terminal publisher to land late.
  WORK="$TMP/no-hook-work"
  printf '%s\n' '{"schema":1,"timestamp":"2026-10-02T09:00:00Z","event":"heartbeat","source":"doctor"}' \
    > "$TMP/no-hook-metrics.jsonl"
  digest_work "$WORK" "$TMP/no-hook-metrics.jsonl"

  run digest_run "$WORK" "$TMP/no-hook.md" \
    '[{"id":24,"title":"Closed","closed_at":"2026-10-03T00:00:00Z","labels":["boucle:done"]}]' \
    'unset -f boucle_metrics_publish'
  assert_success
  assert_output --partial "metrics_blackout=never-populated"
  refute_output --partial "wired-mid-window"
  run cat "$TMP/no-hook.md"
  assert_output --partial "unwired — no metrics_publish event anywhere"
}

@test "digest: a measured window after wired-mid-window reports coverage normally" {
  WORK="$TMP/after-mid-row-work"
  printf '%s\n' '{"schema":3,"timestamp":"2026-10-02T10:00:00Z","issue":"4242","terminal":"done"}' \
    > "$TMP/after-mid-metrics.jsonl"
  printf '%s\n' '{"schema":1,"timestamp":"2026-10-01T00:00:00Z","blackout":"wired-mid-window"}' \
    > "$TMP/after-mid-retros.jsonl"
  digest_work "$WORK" "$TMP/after-mid-metrics.jsonl" "$TMP/after-mid-retros.jsonl"

  run digest_run "$WORK" "$TMP/after-mid.md" \
    '[{"iid":4242,"title":"Closed","closed_at":"2026-10-03T00:00:00Z","labels":["boucle:done"]}]'
  assert_success
  refute_output --partial "metrics_blackout="
  run cat "$TMP/after-mid.md"
  refute_output --partial "WARNING: metrics blackout"
  assert_output --partial "metrics rows: 1 in window, 1 on branch"
  assert_output --partial "metrics_coverage: 1/1"
}

@test "digest: a second row-less window after wired-mid-window escalates as wired-failing" {
  WORK="$TMP/after-mid-zero-work"
  printf '%s\n' '{"schema":1,"timestamp":"2026-10-02T09:00:00Z","event":"heartbeat","source":"doctor"}' \
    > "$TMP/after-mid-zero-metrics.jsonl"
  printf '%s\n' '{"schema":1,"timestamp":"2026-10-01T00:00:00Z","blackout":"wired-mid-window"}' \
    > "$TMP/after-mid-zero-retros.jsonl"
  digest_work "$WORK" "$TMP/after-mid-zero-metrics.jsonl" "$TMP/after-mid-zero-retros.jsonl"

  run digest_run "$WORK" "$TMP/after-mid-zero.md" \
    '[{"id":23,"title":"Closed","closed_at":"2026-10-03T00:00:00Z","labels":["boucle:done"]}]'
  assert_success
  assert_output --partial "metrics_blackout=wired-failing"
  refute_output --partial "metrics_blackout=wired-mid-window"
  run cat "$TMP/after-mid-zero.md"
  assert_output --partial "wired-failing — a previous window was classified wired-mid-window"
  assert_output --partial "content convergence, not heartbeat presence"
}

@test "digest: a quiet window does not reset the wired-mid-window grace" {
  # A retro run with no closed issues records blackout=null. Reading only the
  # last line would reset the grace and let a broken issue-row path alternate
  # between "watch" and "escalate" forever. The classifier must read the last
  # NON-NULL class.
  WORK="$TMP/after-mid-quiet-work"
  printf '%s\n' '{"schema":1,"timestamp":"2026-10-02T09:00:00Z","event":"heartbeat","source":"doctor"}' \
    > "$TMP/after-mid-quiet-metrics.jsonl"
  printf '%s\n' \
    '{"schema":1,"timestamp":"2026-10-01T00:00:00Z","blackout":"wired-mid-window"}' \
    '{"schema":1,"timestamp":"2026-10-02T00:00:00Z","blackout":null}' \
    > "$TMP/after-mid-quiet-retros.jsonl"
  digest_work "$WORK" "$TMP/after-mid-quiet-metrics.jsonl" "$TMP/after-mid-quiet-retros.jsonl"

  run digest_run "$WORK" "$TMP/after-mid-quiet.md" \
    '[{"id":25,"title":"Closed","closed_at":"2026-10-03T00:00:00Z","labels":["boucle:done"]}]'
  assert_success
  assert_output --partial "metrics_blackout=wired-failing"
  refute_output --partial "metrics_blackout=wired-mid-window"
  run cat "$TMP/after-mid-quiet.md"
  assert_output --partial "a previous window was classified wired-mid-window"
}

@test "digest: the bounded watch expires on content convergence, not an in-window heartbeat" {
  # Once the grace is spent, the second window's zero rows are a live defect
  # whenever the engine content carries the hook. Requiring a fresh heartbeat
  # would let a push-path outage downgrade a known issue-row regression to
  # merely "unwired" and hand the human the wrong fix.
  WORK="$TMP/after-mid-no-heartbeat-work"
  printf '%s\n' '{"schema":1,"timestamp":"2026-08-01T09:00:00Z","event":"heartbeat","source":"doctor"}' \
    > "$TMP/after-mid-no-heartbeat-metrics.jsonl"
  printf '%s\n' '{"schema":1,"timestamp":"2026-10-01T00:00:00Z","blackout":"wired-mid-window"}' \
    > "$TMP/after-mid-no-heartbeat-retros.jsonl"
  digest_work "$WORK" "$TMP/after-mid-no-heartbeat-metrics.jsonl" "$TMP/after-mid-no-heartbeat-retros.jsonl"

  run digest_run "$WORK" "$TMP/after-mid-no-heartbeat.md" \
    '[{"id":26,"title":"Closed","closed_at":"2026-10-03T00:00:00Z","labels":["boucle:done"]}]'
  assert_success
  assert_output --partial "metrics_blackout=wired-failing"
  refute_output --partial "metrics_blackout=wired-mid-window"
  refute_output --partial "metrics_blackout=never-populated"
  run cat "$TMP/after-mid-no-heartbeat.md"
  assert_output --partial "content convergence, not heartbeat presence"
}

@test "digest: a row-less window after wired-failing does not regress to the grace" {
  # The grace is spent once. Reading the last line would see wired-failing,
  # miss the wired-mid-window record before it, and grant a new grace to the
  # very next window — an unbounded watch behind an alternating escalation.
  WORK="$TMP/after-failing-work"
  printf '%s\n' '{"schema":1,"timestamp":"2026-10-02T09:00:00Z","event":"heartbeat","source":"doctor"}' \
    > "$TMP/after-failing-metrics.jsonl"
  printf '%s\n' \
    '{"schema":1,"timestamp":"2026-10-01T00:00:00Z","blackout":"wired-mid-window"}' \
    '{"schema":1,"timestamp":"2026-10-02T00:00:00Z","blackout":"wired-failing"}' \
    > "$TMP/after-failing-retros.jsonl"
  digest_work "$WORK" "$TMP/after-failing-metrics.jsonl" "$TMP/after-failing-retros.jsonl"

  run digest_run "$WORK" "$TMP/after-failing.md" \
    '[{"id":27,"title":"Closed","closed_at":"2026-10-03T00:00:00Z","labels":["boucle:done"]}]'
  assert_success
  assert_output --partial "metrics_blackout=wired-failing"
  refute_output --partial "metrics_blackout=wired-mid-window"
}

# ── Escalation: a blackout that only prose describes is repeated forever ──

@test "stage: a never-populated metrics blackout fails the stage and annotates the run" {
  # The digest's WARNING is a finding the agent may cite; it is not something a
  # CI step can act on. The stage must surface the machine marker, keep the
  # bookkeeping (so the cadence advances instead of re-firing every sweep) and
  # exit non-zero so a human is sent to fix the collector.
  run stage "export GITHUB_ACTIONS=true
    _retro_build_digest() { printf '# digest\n' > \"\$1\"; _RETRO_METRICS_BLACKOUT=never-populated; echo 'metrics_blackout=never-populated'; }"
  assert_failure
  assert_output --partial "metrics_blackout=never-populated"
  assert_output --partial "::warning::"
  # The work still happened: the window was analysed and the run recorded.
  run cat "$TMP/capture"
  assert_output --partial "JC-ROLE:retro"
  assert_output --partial "RECORD:"
}

@test "stage: a wired-mid-window blackout watches — no human-fix FAIL, no annotation" {
  # The collector is fixed in code; every terminal in the window simply predates
  # the fix. Failing the stage here teaches the human to ignore the alarm and
  # wastes the runner. The run record carries the class so the NEXT row-less
  # window escalates as wired-failing.
  run stage "export GITHUB_ACTIONS=true
    _retro_build_digest() { printf '# digest\n' > \"\$1\"; _RETRO_METRICS_BLACKOUT=wired-mid-window; echo 'metrics_blackout=wired-mid-window'; }"
  assert_success
  assert_output --partial "metrics_blackout=wired-mid-window"
  assert_output --partial "next window MUST carry issue rows, or this escalates to wired-failing"
  refute_output --partial "a human MUST fix the collector"
  refute_output --partial "::warning::"
  run cat "$TMP/capture"
  assert_output --partial "JC-ROLE:retro"
  assert_output --partial "RECORD:"
  assert_output --partial '"blackout":"wired-mid-window"'
}

@test "stage: a wired-failing blackout after the grace window fails the stage" {
  run stage "export GITHUB_ACTIONS=true
    _retro_build_digest() { printf '# digest\n' > \"\$1\"; _RETRO_METRICS_BLACKOUT=wired-failing; echo 'metrics_blackout=wired-failing'; }"
  assert_failure
  assert_output --partial "metrics_blackout=wired-failing"
  assert_output --partial "a human MUST fix the collector"
  assert_output --partial "::warning::"
}

@test "stage: no blackout marker keeps the stage green" {
  run stage
  assert_success
  refute_output --partial "metrics_blackout="
  assert_output --partial "result:"
}

@test "stage: a degraded digest warns and annotates but stays green (#399)" {
  # A summary-only or fallback digest is degraded, not a blackout: the retro
  # still has summary evidence and must run. CI must see the machine marker and
  # the annotation without opening the agent's input file, and the operator
  # opt-out (BOUCLE_METRICS_SYNC=false) must not turn every retro red.
  run stage "export GITHUB_ACTIONS=true
    _retro_build_digest() { printf '# digest\n' > \"\$1\"; _RETRO_METRICS_DIGEST='degraded reason=empty-backed-fetch fetch=raw-missing fallback=none'; echo \"metrics_digest=\$_RETRO_METRICS_DIGEST\"; }"
  assert_success
  assert_output --partial "metrics_digest=degraded reason=empty-backed-fetch"
  assert_output --partial "the window digest is degraded"
  assert_output --partial "::warning::"
  refute_output --partial "FAIL: metrics_blackout"
  run cat "$TMP/capture"
  assert_output --partial "JC-ROLE:retro"
  assert_output --partial "RECORD:"
}

# ── Doctor advisory: the engine's self-targeting token ──────────────────

@test "doctor --audit: the engine's self-targeting token suppresses the retro advisory" {
  cd "$REPO" || return 1
  run env -i PATH="$PATH" HOME="$HOME" BOUCLE_LLM_API_KEY=k BOUCLE_FORGE=github BOUCLE_TOKEN=ghp_self bash bin/doctor --audit
  assert_success
  refute_output --partial "without BOUCLE_UPSTREAM_TOKEN"

  # A GitHub consumer is NOT the upstream: the fallback must not apply, and
  # the advisory must still be reported. Run from a scratch checkout whose
  # origin is a consumer repo — the engine checkout's own origin IS the
  # upstream, so in-place would silently test the wrong branch.
  SCRATCH="$TMP/consumer"
  mkdir -p "$SCRATCH"
  git init -q "$SCRATCH"
  git -C "$SCRATCH" remote add origin https://gitlab.example.com/asso/site.git
  cd "$SCRATCH" || return 1
  run env -i PATH="$PATH" HOME="$HOME" BOUCLE_LLM_API_KEY=k BOUCLE_FORGE=github BOUCLE_TOKEN=ghp_consumer BOUCLE_PROJECT_ID=someone/consumer bash "$REPO/bin/doctor" --audit
  assert_success
  assert_output --partial "BOUCLE_RETRO_ENABLED=true without BOUCLE_UPSTREAM_TOKEN"
}

@test "digest: metrics coverage quantifies the rows the window is missing" {
  # The reported window's shape: 33 closed issues, 3 metrics rows, nothing
  # anywhere saying which 30 were missing — so an empty verdicts array read as
  # "the gates never ran" when the truth was "30 runs emitted no measurement
  # at all". The digest must state the gap, name the issues it can (renumbered,
  # S3), and flag what each surviving row could not measure.
  REMOTE="$TMP/remote-coverage.git"
  WORK="$TMP/digest-coverage"
  git init -q --bare "$REMOTE"
  git init -q "$WORK"
  git -C "$WORK" remote add origin "$REMOTE"
  git -C "$WORK" -c user.email=a@b -c user.name=a commit -q --allow-empty -m init
  git -C "$WORK" push -q origin HEAD:main
  git -C "$WORK" checkout -q --orphan boucle/metrics
  mkdir -p "$WORK/raw"
  printf '%s\n' \
    '{"schema":3,"timestamp":"2026-10-01T10:00:00Z","issue":"4242","terminal":"done","coverage":"complete","telemetry_gap":[]}' \
    '{"schema":3,"timestamp":"2026-10-02T10:00:00Z","issue":"7771","terminal":"done","coverage":"partial","telemetry_gap":["verdict_missing","cost_unavailable"]}' \
    '{"schema":3,"timestamp":"2026-10-03T10:00:00Z","issue":"9990","terminal":"human","coverage":"no-data","telemetry_gap":["no_health_data"],"iterations":null}' \
    > "$WORK/metrics.jsonl"
  printf '%s\n' \
    '{"timestamp":"2026-10-01T09:00:00Z","role":"worker","iteration":1,"tokens":"10","cost_usd":"0.5","model":"m","skills":[],"setup_fail":""}' \
    '{"timestamp":"2026-10-01T09:30:00Z","role":"reviewer","outcome":"PASS","detail":"iteration 1"}' \
    > "$WORK/raw/4242.jsonl"
  printf '%s\n' \
    '{"timestamp":"2026-10-02T09:00:00Z","role":"worker","iteration":1,"tokens":"n/a","cost_usd":"n/a","model":"","skills":[],"setup_fail":""}' \
    > "$WORK/raw/7771.jsonl"
  git -C "$WORK" add -A
  git -C "$WORK" -c user.email=a@b -c user.name=a commit -q -m metrics
  git -C "$WORK" push -q origin boucle/metrics

  # Six closed issues in the window: three with a metrics row (one of them a
  # coverage row), three with none at all.
  run bash -c "
    set -euo pipefail
    unset GITHUB_REPOSITORY BOUCLE_PROJECT_ID BOUCLE_PROJECT_PATH || true
    export BOUCLE_WORKSPACE='$WORK' BOUCLE_HOME='$REPO'
    source '$REPO/lib/boucle.sh' 2> /dev/null || true
    source '$REPO/lib/boucle-ci/retro.sh' 2> /dev/null || true
    cd '$WORK'
    forge_issue_list_all() { echo '[{\"iid\":6003,\"title\":\"Newest\",\"closed_at\":\"2026-10-06T00:00:00Z\",\"labels\":[\"boucle:done\"]},{\"iid\":6002,\"title\":\"Then\",\"closed_at\":\"2026-10-05T00:00:00Z\",\"labels\":[\"boucle:done\"]},{\"iid\":6001,\"title\":\"Older\",\"closed_at\":\"2026-10-04T00:00:00Z\",\"labels\":[\"boucle:done\"]},{\"iid\":9990,\"title\":\"Unmeasured\",\"closed_at\":\"2026-10-03T00:00:00Z\",\"labels\":[\"boucle:done\"]},{\"iid\":7771,\"title\":\"Partial\",\"closed_at\":\"2026-10-02T00:00:00Z\",\"labels\":[\"boucle:done\"]},{\"iid\":4242,\"title\":\"Measured\",\"closed_at\":\"2026-10-01T00:00:00Z\",\"labels\":[\"boucle:done\"]}]'; }
    retro_upstream_ready() { return 1; }
    _retro_build_digest '$TMP/digest-coverage.md' '2026-09-15T00:00:00Z'
  "
  assert_success
  run cat "$TMP/digest-coverage.md"
  # Two usable rows out of six closed issues, the newest unmeasured ones named.
  assert_output --partial "metrics_coverage: 2/6"
  assert_output --partial "without a row: #3 #4 #5 #6"
  assert_output --partial "coverage rows: 1"
  # What each surviving row could not measure.
  assert_output --partial '"gaps":["model_unavailable","tokens_unavailable","cost_unavailable","verdict_missing"]'
  assert_output --partial '"gaps":[]'
  assert_output --partial '"issues_with_verdicts":1'
  # The coverage line names renumbered issues only — never a consumer IID (S3).
  refute_output --partial "4242"
  refute_output --partial "7771"
  refute_output --partial "9990"
  refute_output --partial "6001"
}

# ── Digest: coverage denominator + partial warning (#175 / #224 / #251 / #253) ──
# The coverage denominator counts DELIVERY issues only (boucle:report /
# boucle:retro / boucle:board are bookkeeping), a shell row (runs = 0) is NOT
# usable coverage, and a PARTIAL collapse warns instead of rendering silent.

@test "digest: a bookkeeping-only window is 0/0 — no blackout, bookkeeping counted (#175)" {
  WORK="$TMP/bookkeeping-only-work"
  : > "$TMP/bookkeeping-metrics.jsonl"
  digest_work "$WORK" "$TMP/bookkeeping-metrics.jsonl"

  # GitLab payload: labels are bare strings.
  run digest_run "$WORK" "$TMP/bookkeeping.md" \
    '[{"iid":501,"title":"Loop report","closed_at":"2026-10-03T00:00:00Z","labels":["boucle:report"]}]'
  assert_success
  # A bookkeeping-only window is quiet, not blind: the terminal banner and its
  # machine marker MUST stay absent.
  refute_output --partial "metrics_blackout="
  run cat "$TMP/bookkeeping.md"
  assert_output --partial "metrics_coverage: 0/0"
  assert_output --partial "bookkeeping: 1 of 1 closed issue(s) excluded from coverage"
  refute_output --partial "WARNING: metrics blackout"
  refute_output --partial "blackout"
  # The raw consumer IID is never printed — renumbered, even when excluded (S3).
  refute_output --partial "501"
}

@test "digest: a shell row is not usable coverage and a partial window warns (#224/#251/#253)" {
  WORK="$TMP/shell-work"
  printf '%s\n' \
    '{"schema":3,"timestamp":"2026-10-02T10:00:00Z","issue":"801","terminal":"done","runs":0,"coverage":"partial","telemetry_gap":["no_runs","model_unavailable","tokens_unavailable","cost_unavailable"]}' \
    > "$TMP/shell-metrics.jsonl"
  digest_work "$WORK" "$TMP/shell-metrics.jsonl"

  run digest_run "$WORK" "$TMP/shell.md" \
    '[{"iid":802,"title":"Unmeasured","closed_at":"2026-10-04T00:00:00Z","labels":["boucle:done"]},{"iid":801,"title":"Shell","closed_at":"2026-10-03T00:00:00Z","labels":["boucle:done"]}]'
  assert_success
  # A row exists, so this is NOT the total-collapse banner: it is the partial
  # warning the banner used to leave silent.
  refute_output --partial "metrics_blackout="
  run cat "$TMP/shell.md"
  assert_output --partial "metrics_coverage: 0/2"
  assert_output --partial "shell rows: 1 (not counted)"
  assert_output --partial "coverage_warning: 2 of 2 delivery issue(s) lack a usable metrics row"
  assert_output --partial "1 shell row(s) present but not counted"
  refute_output --partial "WARNING: metrics blackout"
  refute_output --partial "blackout"
  refute_output --partial "801"
  refute_output --partial "802"
}

@test "digest: a fully covered window emits no coverage warning (#175)" {
  WORK="$TMP/full-work"
  printf '%s\n' \
    '{"schema":3,"timestamp":"2026-10-02T10:00:00Z","issue":"901","terminal":"done","runs":1,"coverage":"complete","telemetry_gap":[]}' \
    '{"schema":3,"timestamp":"2026-10-03T10:00:00Z","issue":"902","terminal":"done","runs":2,"coverage":"complete","telemetry_gap":[]}' \
    > "$TMP/full-metrics.jsonl"
  digest_work "$WORK" "$TMP/full-metrics.jsonl"

  run digest_run "$WORK" "$TMP/full.md" \
    '[{"iid":902,"title":"Two","closed_at":"2026-10-04T00:00:00Z","labels":["boucle:done"]},{"iid":901,"title":"One","closed_at":"2026-10-03T00:00:00Z","labels":["boucle:done"]}]'
  assert_success
  refute_output --partial "metrics_blackout="
  run cat "$TMP/full.md"
  assert_output --partial "metrics_coverage: 2/2"
  refute_output --regexp "^coverage_warning:"
  refute_output --partial "WARNING: metrics blackout"
  refute_output --partial "shell rows:"
  refute_output --partial "901"
  refute_output --partial "902"
}

@test "digest: bookkeeping issues are excluded from the denominator — a mixed window reads 1/1 (#175)" {
  WORK="$TMP/mixed-work"
  printf '%s\n' \
    '{"schema":3,"timestamp":"2026-10-02T10:00:00Z","issue":"1001","terminal":"done","runs":1,"coverage":"complete","telemetry_gap":[]}' \
    > "$TMP/mixed-metrics.jsonl"
  digest_work "$WORK" "$TMP/mixed-metrics.jsonl"

  # GitHub payload: labels are objects carrying a name.
  run digest_run "$WORK" "$TMP/mixed.md" \
    '[{"iid":1002,"title":"Retro report","closed_at":"2026-10-04T00:00:00Z","labels":[{"name":"boucle:retro"}]},{"iid":1001,"title":"Delivered","closed_at":"2026-10-03T00:00:00Z","labels":[{"name":"boucle:done"},{"name":"type:feature"}]}]'
  assert_success
  refute_output --partial "metrics_blackout="
  run cat "$TMP/mixed.md"
  assert_output --partial "metrics_coverage: 1/1"
  assert_output --partial "bookkeeping: 1 of 2 closed issue(s) excluded from coverage"
  refute_output --regexp "^coverage_warning:"
  refute_output --partial "WARNING: metrics blackout"
  refute_output --partial "1001"
  refute_output --partial "1002"
}

# ── Digest: the denominator counts loop deliveries only (#376) ──────────────
# An issue closed outside a loop terminal state can never have a metrics row:
# the loop never dispatched it (no boucle label — interactive-mode work or a
# manual close) or never finished it (an in-flight label at close). Counting
# it as a delivery read every such close as a coverage collapse, and the retro
# filed that upstream, window after window.

@test "digest: an unowned-only window with no rows is quiet — 0/0, no blackout, unowned counted (#376)" {
  # The reported window: issues closed outside the loop, and no metrics row at
  # all (a consumer whose close path writes none). Nothing was dispatched, so
  # there is no delivery to cover and nothing for the collector to have lost.
  WORK="$TMP/unowned-only-work"
  : > "$TMP/unowned-only-metrics.jsonl"
  digest_work "$WORK" "$TMP/unowned-only-metrics.jsonl"

  # GitLab payload: labels are bare strings, here none.
  run digest_run "$WORK" "$TMP/unowned-only.md" \
    '[{"iid":1103,"title":"Third","closed_at":"2026-10-05T00:00:00Z","labels":[]},{"iid":1102,"title":"Second","closed_at":"2026-10-04T00:00:00Z","labels":[]},{"iid":1101,"title":"First","closed_at":"2026-10-03T00:00:00Z","labels":[]}]'
  assert_success
  # No delivery, so no total-collapse banner and no machine marker: the stage
  # MUST stay green on a window the loop had nothing to do with.
  refute_output --partial "metrics_blackout="
  run cat "$TMP/unowned-only.md"
  assert_output --partial "metrics_coverage: 0/0"
  assert_output --partial "unowned: 3 of 3 closed issue(s) never carried a boucle label"
  refute_output --regexp "^in-flight:"
  refute_output --regexp "^coverage_warning:"
  refute_output --partial "WARNING: metrics blackout"
  # Each closed entry says why it is not a delivery, and no raw IID is printed (S3).
  assert_output --partial " — closed outside the loop"
  refute_output --partial "1101"
  refute_output --partial "1102"
  refute_output --partial "1103"
}

@test "digest: a close outside the loop does not dilute coverage — a mixed window reads 1/1 (#376)" {
  WORK="$TMP/unowned-mixed-work"
  # The unowned closes carry the close-path coverage row the collector writes
  # for them (#229): a row exists, and it is not evidence of a lost measurement.
  printf '%s\n' \
    '{"schema":3,"timestamp":"2026-10-02T11:00:00Z","issue":"1203","terminal":"closed","coverage":"no-data","telemetry_gap":["no_health_data","close_without_collected_run"]}' \
    '{"schema":3,"timestamp":"2026-10-02T12:00:00Z","issue":"1201","terminal":"done","runs":1,"coverage":"complete","telemetry_gap":[]}' \
    > "$TMP/unowned-mixed-metrics.jsonl"
  digest_work "$WORK" "$TMP/unowned-mixed-metrics.jsonl"

  # GitHub payload: labels are objects carrying a name; a non-boucle label
  # does not make an issue the loop's. One unowned close, one delivery.
  run digest_run "$WORK" "$TMP/unowned-mixed.md" \
    '[{"iid":1203,"title":"Harness work","closed_at":"2026-10-04T00:00:00Z","labels":[{"name":"bug"}]},{"iid":1201,"title":"Delivered","closed_at":"2026-10-03T00:00:00Z","labels":[{"name":"boucle:done"},{"name":"size:s"}]}]'
  assert_success
  refute_output --partial "metrics_blackout="
  run cat "$TMP/unowned-mixed.md"
  assert_output --partial "metrics_coverage: 1/1"
  assert_output --partial "unowned: 1 of 2 closed issue(s) never carried a boucle label"
  refute_output --regexp "^coverage_warning:"
  refute_output --partial "WARNING: metrics blackout"
  refute_output --partial "1201"
  refute_output --partial "1203"
}

@test "digest: a loop delivery closed without a row stays a delivery — 1/2 and the warning names it (#376)" {
  # The guard against over-exclusion: excluding closes outside the loop MUST NOT
  # hide a delivery whose evidence was lost. done and human are the two loop
  # terminal states; both count, with or without a row.
  WORK="$TMP/delivery-kept-work"
  printf '%s\n' \
    '{"schema":3,"timestamp":"2026-10-02T10:00:00Z","issue":"1302","terminal":"human","runs":2,"coverage":"partial","telemetry_gap":["cost_unavailable"]}' \
    > "$TMP/delivery-kept-metrics.jsonl"
  digest_work "$WORK" "$TMP/delivery-kept-metrics.jsonl"

  # 1301: boucle:done, no row at all — a failed terminal publish.
  # 1302: boucle:human, measured. 1303 and 1304: closed outside the loop.
  run digest_run "$WORK" "$TMP/delivery-kept.md" \
    '[{"iid":1304,"title":"Manual","closed_at":"2026-10-06T00:00:00Z","labels":[]},{"iid":1303,"title":"Harness","closed_at":"2026-10-05T00:00:00Z","labels":[]},{"iid":1302,"title":"Escalated then closed","closed_at":"2026-10-04T00:00:00Z","labels":["boucle:human"]},{"iid":1301,"title":"Done, row lost","closed_at":"2026-10-03T00:00:00Z","labels":["boucle:done"]}]'
  assert_success
  refute_output --partial "metrics_blackout="
  run cat "$TMP/delivery-kept.md"
  assert_output --partial "metrics_coverage: 1/2"
  assert_output --partial "coverage_warning: 1 of 2 delivery issue(s) lack a usable metrics row"
  assert_output --partial "unowned: 2 of 4 closed issue(s) never carried a boucle label"
  refute_output --regexp "^in-flight:"
  refute_output --partial "1301"
  refute_output --partial "1302"
  refute_output --partial "1303"
  refute_output --partial "1304"
}

@test "digest: an issue closed before a loop terminal state is not a delivery — named on the in-flight line (#376)" {
  # The terminal publish hook fires at done/human only, and both the close path
  # and the doctor skip an in-flight label by design: this close can never get
  # a row. It is neither a delivery nor missing evidence.
  WORK="$TMP/inflight-work"
  printf '%s\n' \
    '{"schema":3,"timestamp":"2026-10-02T10:00:00Z","issue":"1402","terminal":"done","runs":1,"coverage":"complete","telemetry_gap":[]}' \
    > "$TMP/inflight-metrics.jsonl"
  digest_work "$WORK" "$TMP/inflight-metrics.jsonl"

  run digest_run "$WORK" "$TMP/inflight.md" \
    '[{"iid":1401,"title":"Question never answered","closed_at":"2026-10-04T00:00:00Z","labels":["boucle:needs-info"]},{"iid":1402,"title":"Delivered","closed_at":"2026-10-03T00:00:00Z","labels":[{"name":"boucle:done"}]}]'
  assert_success
  refute_output --partial "metrics_blackout="
  run cat "$TMP/inflight.md"
  assert_output --partial "metrics_coverage: 1/1"
  assert_output --partial "in-flight: 1 of 2 closed issue(s)"
  assert_output --partial " — closed before a loop terminal state"
  assert_output --partial "unowned: 0 of 2 closed issue(s) never carried a boucle label"
  refute_output --regexp "^coverage_warning:"
  refute_output --partial "1401"
  refute_output --partial "1402"
}

@test "digest: coverage is computed on a metrics log too large for one shell argument (#376)" {
  # A real consumer branch carries thousands of heartbeat rows — liveness, not
  # measurements. The digest handed the WHOLE log to jq as one command-line
  # argument: past the kernel's per-argument limit the exec fails, the call is
  # fail-open, and every real window read `metrics_coverage: unavailable` while
  # these tests, on byte-sized fixtures, stayed green.
  WORK="$TMP/large-log-work"
  : > "$TMP/large-log-metrics.jsonl"
  # About 1.3 MB of heartbeats: past Linux's 128 KiB per-argument limit (the CI
  # platform) and past the 1 MiB ARG_MAX of the BSD kernels a developer may run
  # this suite on.
  local _i
  for _i in $(seq 8000); do
    printf '%s\n' '{"schema":1,"timestamp":"2026-10-01T00:00:00Z","event":"heartbeat","source":"doctor","note":"liveness row, never a measurement; padded so the log outgrows one shell argument"}' \
      >> "$TMP/large-log-metrics.jsonl"
  done
  printf '%s\n' \
    '{"schema":3,"timestamp":"2026-10-02T10:00:00Z","issue":"1501","terminal":"done","runs":1,"coverage":"complete","telemetry_gap":[]}' \
    >> "$TMP/large-log-metrics.jsonl"
  digest_work "$WORK" "$TMP/large-log-metrics.jsonl"

  run digest_run "$WORK" "$TMP/large-log.md" \
    '[{"iid":1501,"title":"Delivered","closed_at":"2026-10-03T00:00:00Z","labels":["boucle:done"]}]'
  assert_success
  run cat "$TMP/large-log.md"
  # The heartbeats are not evidence, so the ratio is still 1/1 — but it IS a
  # ratio: the log's size decides nothing.
  assert_output --partial "metrics_coverage: 1/1"
  # The legend names the per-row gaps (`cost_unavailable`, …), so this targets
  # the coverage line alone.
  refute_output --regexp '^metrics_coverage: unavailable'
  refute_output --partial "1501"
}

@test "digest: a gated review is told apart from an ungated one (#346)" {
  # The reviewer health row says which gate status the reviewer was given
  # (`gate`); the digest carries the count to the retro, which otherwise
  # could not tell "reviewed behind a gate" from "reviewed ungated".
  WORK="$TMP/gated-work"
  printf '%s\n' \
    '{"schema":3,"timestamp":"2026-10-01T10:00:00Z","issue":"4242","terminal":"done","coverage":"complete","telemetry_gap":[]}' \
    '{"schema":3,"timestamp":"2026-10-02T10:00:00Z","issue":"777","terminal":"done","coverage":"complete","telemetry_gap":[]}' \
    > "$TMP/gated-metrics.jsonl"
  digest_work "$WORK" "$TMP/gated-metrics.jsonl"
  # 4242: two reviewer runs, both told a gate PASS. 777: one ungated review.
  printf '%s\n' \
    '{"timestamp":"2026-10-01T09:00:00Z","role":"worker","iteration":1,"outcome":"committed"}' \
    '{"timestamp":"2026-10-01T09:10:00Z","role":"reviewer","gate":"pass","outcome":"PASS"}' \
    '{"timestamp":"2026-10-01T09:20:00Z","role":"reviewer","gate":"pass","outcome":"PASS"}' \
    > "$WORK/raw/4242.jsonl"
  printf '%s\n' \
    '{"timestamp":"2026-10-02T09:00:00Z","role":"worker","iteration":1,"outcome":"committed"}' \
    '{"timestamp":"2026-10-02T09:10:00Z","role":"reviewer","gate":"none","outcome":"FAIL"}' \
    > "$WORK/raw/777.jsonl"
  git -C "$WORK" add -A
  git -C "$WORK" -c user.email=a@b -c user.name=a commit -q -m raw
  git -C "$WORK" push -q origin boucle/metrics
  run digest_run "$WORK" "$TMP/gated.md" \
    '[{"id":4242,"title":"Gated","closed_at":"2026-10-01T00:00:00Z","labels":["boucle:done"]},{"id":777,"title":"Ungated","closed_at":"2026-10-02T00:00:00Z","labels":["boucle:done"]}]'
  assert_success
  run cat "$TMP/gated.md"
  assert_output --partial '"reviews":2,"gated_reviews":2'
  assert_output --partial '"reviews":1,"gated_reviews":0'
}

# ── Digest: lessons the reviewers declared violated (#390) ─────────────────
# The reviewer verdict names the lessons the work violated ("Violated
# lessons: e12"). The digest carries them per issue and totals them per lesson
# id. An id is prefixed: e<N> is an engine lesson, l<N> this repository's own —
# the same number in both files is two unrelated entries, so the title MUST
# come from the file the prefix names.

@test "digest: violated lessons are listed with the title of the file their id names" {
  WORK="$TMP/violations-work"
  RAWDIR="$TMP/violations-raw"
  mkdir -p "$RAWDIR"
  printf '%s\n' \
    '{"schema":2,"timestamp":"2026-10-01T10:00:00Z","issue":"1","terminal":"done"}' \
    '{"schema":2,"timestamp":"2026-10-02T10:00:00Z","issue":"2","terminal":"done"}' \
    '{"schema":2,"timestamp":"2026-10-03T10:00:00Z","issue":"3","terminal":"done"}' \
    > "$TMP/violations-metrics.jsonl"
  local i
  for i in 1 2 3; do
    printf '%s\n' '{"timestamp":"2026-10-01T09:05:00Z","role":"reviewer","outcome":"FAIL","detail":"iteration 2","violated":["e12"],"violations_declared":true}' \
      > "$RAWDIR/$i.jsonl"
  done
  digest_work "$WORK" "$TMP/violations-metrics.jsonl" "" files "$RAWDIR"
  # The engine title comes from a fixture BOUCLE_HOME (never the repository's
  # live LESSONS.yml, whose entry 12 may be edited or pruned): the test is
  # independent of the repo file's numbering and titles.
  mkdir -p "$TMP/violations-home"
  cat > "$TMP/violations-home/LESSONS.yml" << 'YAML'
12:
  title: Honor the concurrency cap
YAML
  # The repository's own file, same number, different lesson: e12 must resolve
  # against the fixture engine file ($BOUCLE_HOME/LESSONS.yml), never this one.
  cat > "$WORK/LESSONS.yml" << 'YAML'
12:
  title: Unrelated repository lesson
YAML

  run digest_run "$WORK" "$TMP/violations.md" '[]' \
    "export BOUCLE_HOME='$TMP/violations-home'"
  assert_success
  run cat "$TMP/violations.md"
  # The per-issue row carries the reviewer-declared violations.
  assert_output --partial '"violations":["e12"],"violations_declared":1'
  assert_output --partial "## Lessons carried and violated (reviewer-declared)"
  assert_output --partial "- e12 — 3 issues — Honor the concurrency cap"
  # Section-scoped: the violations section must not use the repository title.
  run bash -c "sed -n '/^## Lessons carried and violated/,/^## /p' '$TMP/violations.md'"
  assert_success
  assert_output --partial "- e12 — 3 issues — Honor the concurrency cap"
  refute_output --partial "Unrelated repository lesson"
}

@test "digest: the violated-lessons section prints (none) when no reviewer declared one" {
  WORK="$TMP/no-violations-work"
  printf '%s\n' \
    '{"schema":2,"timestamp":"2026-10-01T10:00:00Z","issue":"1","terminal":"done"}' \
    > "$TMP/no-violations-metrics.jsonl"
  digest_work "$WORK" "$TMP/no-violations-metrics.jsonl"

  run digest_run "$WORK" "$TMP/no-violations.md" '[]'
  assert_success
  run cat "$TMP/no-violations.md"
  assert_output --partial "## Lessons carried and violated (reviewer-declared)"
  assert_output --partial "\"violations\":[],\"violations_declared\":0"
  run bash -c "sed -n '/^## Lessons carried and violated/,/^## /p' '$TMP/no-violations.md'"
  assert_success
  assert_output --partial "(none)"
}
