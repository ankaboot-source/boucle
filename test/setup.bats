#!/usr/bin/env bats
# test/setup.bats — smoke tests for bin/setup.
#
# bin/setup has no BASH_SOURCE guard and executes its full body on source
# (it makes network calls to glab api, runs sed on the user's GitLab CI
# file, etc.). We can't source it directly. These tests cover what we can:
# syntax validity and the function definitions present in the script.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
}

# ── Syntax ────────────────────────────────────────────────────────────

@test "bin/setup parses without syntax error" {
  run bash -n bin/setup
  assert_success
}

# ── Function definitions ──────────────────────────────────────────────

@test "bin/setup defines resolve_project_id function" {
  run grep -E '^\s*resolve_project_id\(\)' bin/setup
  assert_success
}

@test "bin/setup defines log_pass function" {
  run grep -E '^log_pass\(\)' bin/setup
  assert_success
}

@test "bin/setup defines log_fail function" {
  run grep -E '^log_fail\(\)' bin/setup
  assert_success
}

@test "bin/setup defines log_skip function" {
  run grep -E '^log_skip\(\)' bin/setup
  assert_success
}

@test "bin/setup defines run wrapper" {
  run grep -E '^run\(\)' bin/setup
  assert_success
}

# ── Pure helpers (extracted and run in isolation) ─────────────────────
# log_pass / log_fail / log_skip are pure output functions (they depend on
# the PASS/FAIL/SKIP counters, which we initialize in the subshell).

@test "log_pass prints a check and increments counter" {
  run bash -c "PASS=0; FAIL=0; SKIP=0; source <(awk 'BEGIN{p=0} /^(log_pass|log_fail|log_skip)\(\) \{/{p=1; print; next} p==1 && /^\}/{print; p=0; next} p==1{print}' bin/setup); log_pass 'created label'"
  assert_success
  assert_output --partial "created label"
  assert_output --partial "✓"
}

@test "log_fail prints an X to stderr" {
  run bash -c "PASS=0; FAIL=0; SKIP=0; source <(awk 'BEGIN{p=0} /^(log_pass|log_fail|log_skip)\(\) \{/{p=1; print; next} p==1 && /^\}/{print; p=0; next} p==1{print}' bin/setup); log_fail 'something broke'"
  assert_success
  assert_output --partial "something broke"
  assert_output --partial "✗"
}

@test "log_skip prints a skip indicator" {
  run bash -c "PASS=0; FAIL=0; SKIP=0; source <(awk 'BEGIN{p=0} /^(log_pass|log_fail|log_skip)\(\) \{/{p=1; print; next} p==1 && /^\}/{print; p=0; next} p==1{print}' bin/setup); log_skip 'optional'"
  assert_success
  assert_output --partial "optional"
  assert_output --partial "skipped"
}

# ── run wrapper (dry-run mode) ────────────────────────────────────────
# The run wrapper is pure when DRY_RUN=true: it echoes the command without
# executing it. We can extract it and test in isolation.

@test "run wrapper echoes command in dry-run mode" {
  run bash -c "DRY_RUN=true; source <(awk 'BEGIN{p=0} /^(redact_secrets|run)\(\) \{/{p=1; print; next} p==1 && /^\}/{print; p=0; next} p==1{print}' bin/setup); run 'echo hello'"
  assert_success
  assert_output --partial "echo hello"
  assert_output --partial "dry-run"
}

@test "run wrapper executes command in normal mode" {
  run bash -c "DRY_RUN=false; source <(awk 'BEGIN{p=0} /^(redact_secrets|run)\(\) \{/{p=1; print; next} p==1 && /^\}/{print; p=0; next} p==1{print}' bin/setup); run 'echo executed'"
  assert_success
  assert_output "executed"
}

# ── detect_forge_from_host (extracted and run in isolation) ───────────
# detect_forge_from_host maps a hostname to a forge name. The known SaaS
# hosts and hostname heuristics are pure (no network); only the API-probe
# fallback hits the network, which we don't test here.

@test "bin/setup defines detect_forge_from_host function" {
  run grep -E '^detect_forge_from_host\(\)' bin/setup
  assert_success
}

@test "detect_forge_from_host returns github for github.com" {
  run bash -c "source <(awk 'BEGIN{p=0} /^detect_forge_from_host\(\) \{/{p=1; print; next} p==1 && /^\}/{print; p=0; next} p==1{print}' bin/setup); detect_forge_from_host github.com"
  assert_success
  assert_output "github"
}

@test "detect_forge_from_host returns gitlab for gitlab.com" {
  run bash -c "source <(awk 'BEGIN{p=0} /^detect_forge_from_host\(\) \{/{p=1; print; next} p==1 && /^\}/{print; p=0; next} p==1{print}' bin/setup); detect_forge_from_host gitlab.com"
  assert_success
  assert_output "gitlab"
}

@test "detect_forge_from_host returns github for github.example.com" {
  run bash -c "source <(awk 'BEGIN{p=0} /^detect_forge_from_host\(\) \{/{p=1; print; next} p==1 && /^\}/{print; p=0; next} p==1{print}' bin/setup); detect_forge_from_host github.example.com"
  assert_success
  assert_output "github"
}

@test "detect_forge_from_host returns gitlab for gitlab.example.com" {
  run bash -c "source <(awk 'BEGIN{p=0} /^detect_forge_from_host\(\) \{/{p=1; print; next} p==1 && /^\}/{print; p=0; next} p==1{print}' bin/setup); detect_forge_from_host gitlab.example.com"
  assert_success
  assert_output "gitlab"
}

@test "detect_forge_from_host returns empty for unrecognized host without network" {
  # For an unrecognized host, the function falls back to an API probe.
  # Use a host that will fail to connect (3s timeout) → empty output.
  run bash -c "source <(awk 'BEGIN{p=0} /^detect_forge_from_host\(\) \{/{p=1; print; next} p==1 && /^\}/{print; p=0; next} p==1{print}' bin/setup); detect_forge_from_host nonexistent.invalid.test"
  assert_success
  assert_output ""
}

# ── gh CLI token adoption: the scope list ──────────────────────────────────
# GitHub separates the scopes of a classic token with a comma and a space
# ("gist, read:org, repo, workflow"). The adoption of the gh CLI token
# decides on that list; a match over the raw list never saw the scope, and a
# token that carried it was refused as lacking it.

gh_scopes() {
  # $1 = the scope looked for, $2 = the list as the X-OAuth-Scopes header carries it
  run bash -c "source <(awk 'BEGIN{p=0} /^gh_scopes_has\(\) \{/{p=1; print; next} p==1 && /^\}/{print; p=0; next} p==1{print}' bin/setup); gh_scopes_has '$1' '$2'"
}

@test "gh_scopes_has sees the scope after GitHub's comma-space separator" {
  gh_scopes workflow "gist, read:org, repo, workflow"
  assert_success
}

@test "gh_scopes_has refuses a list that does not carry the scope" {
  gh_scopes workflow "gist, read:org, repo"
  assert_failure
}

@test "gh_scopes_has treats an absent scope header as carrying no scope" {
  gh_scopes workflow ""
  assert_failure
}

@test "gh_scopes_has reads a list written with or without spaces the same way" {
  gh_scopes workflow "repo,workflow"
  assert_success
  gh_scopes workflow " repo ,  workflow "
  assert_success
}

@test "gh_scopes_has matches a whole scope, never a fragment of another" {
  gh_scopes workflow "read:org, workflow_scope"
  assert_failure
}

@test "the gh CLI token adoption decides through gh_scopes_has, never a glob over the raw list" {
  run grep -c 'gh_scopes_has workflow "\$_gh_scopes"' bin/setup
  assert_success
  refute_output "0"
  run grep -n -F 'case ",${_gh_scopes}," in' bin/setup
  assert_failure
}

# ── run in dry-run mode: credentials ────────────────────────────────────────
# The call sites build the command string in double quotes, so the secret's
# VALUE reaches run(), and run() echoes the command string in dry-run mode.
# These tests build the command the same way. The echo names a secret; it
# never carries its value.

run_wrapper_source="source <(awk 'BEGIN{p=0} /^(redact_secrets|run)\(\) \{/{p=1; print; next} p==1 && /^\}/{print; p=0; next} p==1{print}' bin/setup)"

@test "run in dry-run mode echoes the command without the secret it carries" {
  cmd='"echo \"$BOT_TOKEN\" | GH_TOKEN=\"$BOT_TOKEN\" gh secret set BOUCLE_TOKEN --repo owner/repo 2>/dev/null"'
  run env DRY_RUN=true BOT_TOKEN='gho_theSecretValue0000000000000000AA' bash -c "$run_wrapper_source; run $cmd"
  assert_success
  refute_output --partial "theSecretValue"
  assert_output --partial 'echo "<BOT_TOKEN>" | GH_TOKEN="<BOT_TOKEN>" gh secret set BOUCLE_TOKEN --repo owner/repo 2>/dev/null'
}

@test "run in dry-run mode redacts every secret the script can embed in a command" {
  for name in BOT_TOKEN NEW_TOKEN CF_TOKEN LLM_API_KEY BOUCLE_LLM_API_KEY BOUCLE_FALLBACK_API_KEY; do
    cmd="\"echo \$$name\""
    run env DRY_RUN=true "$name=secret-of-$name-0000000000000000" bash -c "$run_wrapper_source; run $cmd"
    assert_success
    refute_output --partial "secret-of-$name"
    assert_output --partial "echo <$name>"
  done
}

@test "run in dry-run mode echoes a command that carries no secret unchanged" {
  cmd='"gh variable set BOUCLE_ENABLED --body true"'
  run env DRY_RUN=true bash -c "$run_wrapper_source; run $cmd"
  assert_success
  assert_output "  [dry-run] gh variable set BOUCLE_ENABLED --body true"
}

@test "run in normal mode executes the command with the real secret" {
  cmd='"printf %s \"$BOT_TOKEN\""'
  run env DRY_RUN=false BOT_TOKEN='gho_theSecretValue0000000000000000AA' bash -c "$run_wrapper_source; run $cmd"
  assert_success
  assert_output "gho_theSecretValue0000000000000000AA"
}

@test "the dry-run echo goes through redact_secrets, never verbatim" {
  run grep -c 'redact_secrets "\$\*"' bin/setup
  assert_success
  refute_output "0"
  run grep -n -F '[dry-run] $*' bin/setup
  assert_failure
}

# ── default-branch protection on GitHub ─────────────────────────────────────
# The protection request carries JSON with real nulls for its optional fields,
# and the stage reports the answer of the forge, not the attempt.

forge_branch_protect_source() {
  awk -v fn="forge_branch_protect" '$0 ~ "^"fn"\\(\\) \\{" {p=1} p {print} p && /^}/ {exit}' bin/forge/github.sh
}

protect_stage_source="source <(awk 'BEGIN{p=0} /^(setup_protect_default_branch|run|log_pass|log_fail)\(\) \{/{p=1; print; next} p==1 && /^\}/{print; p=0; next} p==1{print}' bin/setup)"

@test "forge_branch_protect sends a JSON body with real nulls for the optional fields" {
  gh() { cat > "$BATS_TEST_TMPDIR/body"; }
  export -f gh
  run env BOUCLE_PROJECT_ID=owner/repo bash -c "$(forge_branch_protect_source); forge_branch_protect main 40 30"
  assert_success
  assert [ -s "$BATS_TEST_TMPDIR/body" ]
  run jq -e '.required_pull_request_reviews.required_approving_review_count == 1
    and .required_pull_request_reviews.dismiss_stale_reviews == true
    and .allow_force_pushes == false
    and .required_status_checks == null
    and .enforce_admins == false
    and .restrictions == null' "$BATS_TEST_TMPDIR/body"
  assert_success
}

@test "forge_branch_protect fails when the forge call fails" {
  gh() { return 1; }
  export -f gh
  run env BOUCLE_PROJECT_ID=owner/repo bash -c "$(forge_branch_protect_source); forge_branch_protect main 40 30"
  assert_failure
}

@test "the protection stage reports a pass when the forge call succeeds" {
  run env DRY_RUN=false DEFAULT_BRANCH=main PROTECT_PUSH=40 PROTECT_MERGE=30 PASS=0 FAIL=0 SKIP=0 \
    bash -c "$protect_stage_source; forge_branch_protect() { return 0; }; setup_protect_default_branch"
  assert_success
  assert_output --partial "main protected (required PR reviews, no direct push)"
  refute_output --partial "protection not applied"
}

@test "the protection stage reports the failure of the forge call" {
  run env DRY_RUN=false DEFAULT_BRANCH=main PROTECT_PUSH=40 PROTECT_MERGE=30 PASS=0 FAIL=0 SKIP=0 \
    bash -c "$protect_stage_source; forge_branch_protect() { return 1; }; setup_protect_default_branch"
  assert_success
  assert_output --partial "main protection not applied"
  refute_output --partial "main protected"
}

@test "the setup stage prints its pass line only inside the branch of a successful call" {
  run grep -c '^  setup_protect_default_branch$' bin/setup
  assert_success
  refute_output "0"
  run bash -c "awk '/^setup_protect_default_branch\(\) \{/{p=1} p{print} p&&/^\}/{exit}' bin/setup"
  assert_success
  assert_line --regexp '^  if run "forge_branch_protect '
  assert_line --regexp '^    log_pass "\$DEFAULT_BRANCH protected'
  refute_line --regexp '^  log_pass '
  assert_line --regexp '^    log_fail "\$DEFAULT_BRANCH protection not applied'
}

# ── #418: repository variables — presets, operator values, defaults ─────────
# Every repository-variable write belongs to one of three classes: a profile
# preset (class 1) and an operator-provided value (class 2) are always written;
# a derived default (class 3, the installer's own value or a value detected on
# the machine) is written ONLY when the variable does not exist, so a re-run
# keeps what the consumer configured and prints one line saying so.

setup_vars_source="source <(awk 'BEGIN{p=0} /^(redact_secrets|run|log_pass|log_fail|log_skip|setup_var_names_load|setup_var_names_fail|setup_var_exists|setup_var_report|setup_var_set|setup_var_derived|setup_var_env_or_default|ops_ci_var_set|ops_ci_public_var_set)\(\) \{/{p=1; print; next} p==1 && /^\}/{print; p=0; next} p==1{print}' bin/setup)"

@test "#418: a derived default is written when the variable is absent" {
  run env FORGE=github PROJECT_ID=owner/repo BOT_TOKEN=x DRY_RUN=false PASS=0 FAIL=0 SKIP=0 \
    SETUP_VAR_NAMES= SETUP_VAR_NAMES_READY=false \
    bash -c "$setup_vars_source
gh() {
  if [ \"\$1\" = variable ] && [ \"\$2\" = list ]; then return 0; fi
  printf 'CALL %s\n' \"\$*\"
}
setup_var_derived BOUCLE_DND_TZ Europe/Madrid"
  assert_success
  assert_output --partial "CALL variable set BOUCLE_DND_TZ --repo owner/repo --body Europe/Madrid"
  assert_output --partial "BOUCLE_DND_TZ set to Europe/Madrid (vars)"
  refute_output --partial "kept (existing value)"
}

@test "#418: a derived default is kept when the consumer already configured it (BOUCLE_DND_TZ)" {
  # The consumer installed for months with Europe/Paris; a re-run happens on a
  # Europe/Madrid machine. The detected timezone MUST NOT replace Europe/Paris.
  run env FORGE=github PROJECT_ID=owner/repo BOT_TOKEN=x DRY_RUN=false PASS=0 FAIL=0 SKIP=0 \
    SETUP_VAR_NAMES= SETUP_VAR_NAMES_READY=false \
    bash -c "$setup_vars_source
gh() {
  if [ \"\$1\" = variable ] && [ \"\$2\" = list ]; then printf 'BOUCLE_DND_TZ\n'; return 0; fi
  printf 'CALL %s\n' \"\$*\"
}
setup_var_derived BOUCLE_DND_TZ Europe/Madrid"
  assert_success
  assert_line "  = BOUCLE_DND_TZ kept (existing value)"
  refute_output --partial "CALL"
}

@test "#418: a GitLab derived default is kept and the variable list is fetched once" {
  local calls="$BATS_TEST_TMPDIR/glab.calls"
  run env FORGE=gitlab HOST=gitlab.example.com PROJECT_ID=42 DRY_RUN=false PASS=0 FAIL=0 SKIP=0 \
    SETUP_VAR_NAMES= SETUP_VAR_NAMES_READY=false GLAB_CALLS="$calls" \
    bash -c "$setup_vars_source
glab() {
  printf '%s\n' \"\$*\" >> \"\$GLAB_CALLS\"
  case \"\$*\" in *--paginate*) printf '[{\"key\":\"BOUCLE_DND_TZ\"},{\"key\":\"BOUCLE_ENABLED\"}]' ;; esac
}
setup_var_derived BOUCLE_DND_TZ Europe/Madrid
setup_var_derived BOUCLE_ENABLED true"
  assert_success
  assert_line "  = BOUCLE_DND_TZ kept (existing value)"
  assert_line "  = BOUCLE_ENABLED kept (existing value)"
  run grep -c -- '--paginate' "$calls"
  assert_output "1"
  run grep -c -- '-X PUT' "$calls"
  assert_output "0"
}

@test "#418: a profile preset replaces an existing value (class 1, ops_ci_var_set)" {
  local calls="$BATS_TEST_TMPDIR/glab.calls"
  run env FORGE=gitlab HOST=gitlab.example.com PROJECT_ID=42 DRY_RUN=false PASS=0 FAIL=0 SKIP=0 \
    GLAB_CALLS="$calls" \
    bash -c "$setup_vars_source
glab() {
  printf '%s\n' \"\$*\" >> \"\$GLAB_CALLS\"
  case \"\$*\" in
    */variables/BOUCLE_PROFILE) printf '{\"key\":\"BOUCLE_PROFILE\",\"value\":\"site\"}' ;;
  esac
}
ops_ci_var_set BOUCLE_PROFILE ops"
  assert_success
  run grep -- '-X PUT /projects/42/variables/BOUCLE_PROFILE -f value=ops' "$calls"
  assert_success
  assert_output --partial "-X PUT /projects/42/variables/BOUCLE_PROFILE -f value=ops"
}

@test "#418: an operator-provided value replaces an existing one (class 2)" {
  run env FORGE=github PROJECT_ID=owner/repo BOT_TOKEN=x DRY_RUN=false PASS=0 FAIL=0 SKIP=0 \
    SETUP_VAR_NAMES= SETUP_VAR_NAMES_READY=false BOUCLE_FALLBACK_MODEL_TRIAGE=glm-5.2 \
    bash -c "$setup_vars_source
gh() {
  if [ \"\$1\" = variable ] && [ \"\$2\" = list ]; then printf 'BOUCLE_FALLBACK_MODEL_TRIAGE\n'; return 0; fi
  printf 'CALL %s\n' \"\$*\"
}
setup_var_env_or_default BOUCLE_FALLBACK_MODEL_TRIAGE \"\${BOUCLE_FALLBACK_MODEL_TRIAGE:-}\" glm-5.3-flash"
  assert_success
  assert_output --partial "CALL variable set BOUCLE_FALLBACK_MODEL_TRIAGE --repo owner/repo --body glm-5.2"
  refute_output --partial "kept (existing value)"
}

@test "#418: a failed variable listing stops the run before any variable is written" {
  run env FORGE=github PROJECT_ID=owner/repo BOT_TOKEN=x DRY_RUN=false PASS=0 FAIL=0 SKIP=0 \
    SETUP_VAR_NAMES= SETUP_VAR_NAMES_READY=false \
    bash -c "$setup_vars_source
gh() { return 1; }
setup_var_derived BOUCLE_ENABLED true
echo 'AFTER-WRITE'"
  assert_failure
  assert_output --partial "could not list the repository's CI variables"
  refute_output --partial "AFTER-WRITE"
  refute_output --partial "kept (existing value)"
}

@test "#418: the ops public-key variables are refreshed on every run (class 2)" {
  local calls="$BATS_TEST_TMPDIR/glab.calls"
  run env FORGE=gitlab HOST=gitlab.example.com PROJECT_ID=42 DRY_RUN=false PASS=0 FAIL=0 SKIP=0 \
    GLAB_CALLS="$calls" \
    bash -c "$setup_vars_source
glab() {
  printf '%s\n' \"\$*\" >> \"\$GLAB_CALLS\"
  case \"\$*\" in
    */variables/BOUCLE_OPS_OBSERVE_PUBKEY) printf '{\"key\":\"BOUCLE_OPS_OBSERVE_PUBKEY\"}' ;;
  esac
}
ops_ci_public_var_set BOUCLE_OPS_OBSERVE_PUBKEY 'ssh-ed25519 AAAA test'"
  assert_success
  run grep -- '-X PUT /projects/42/variables/BOUCLE_OPS_OBSERVE_PUBKEY' "$calls"
  assert_success
  assert_output --partial "--field value=ssh-ed25519 AAAA test"
}

@test "#418: the ops e2e command is written when the operator provides it (class 2)" {
  local calls="$BATS_TEST_TMPDIR/glab.calls"
  run env FORGE=gitlab HOST=gitlab.example.com PROJECT_ID=42 DRY_RUN=false PASS=0 FAIL=0 SKIP=0 \
    SETUP_VAR_NAMES= SETUP_VAR_NAMES_READY=false GLAB_CALLS="$calls" \
    E2E_CMD_PROVIDED='bash scripts/e2e-verify.sh' \
    bash -c "$setup_vars_source
glab() {
  printf '%s\n' \"\$*\" >> \"\$GLAB_CALLS\"
  case \"\$*\" in *--paginate*) printf '[{\"key\":\"BOUCLE_E2E_COMMAND\"}]' ;; esac
}
setup_var_env_or_default BOUCLE_E2E_COMMAND \"\${E2E_CMD_PROVIDED:-}\" 'bash bin/boucle-ci ops-observe --e2e'"
  assert_success
  refute_output --partial "kept (existing value)"
  run grep -- '-X PUT /projects/42/variables/BOUCLE_E2E_COMMAND -f value=bash scripts/e2e-verify.sh' "$calls"
  assert_success
}

@test "#418: the ops e2e command is kept when the run provides none (class 3)" {
  local calls="$BATS_TEST_TMPDIR/glab.calls"
  run env FORGE=gitlab HOST=gitlab.example.com PROJECT_ID=42 DRY_RUN=false PASS=0 FAIL=0 SKIP=0 \
    SETUP_VAR_NAMES= SETUP_VAR_NAMES_READY=false GLAB_CALLS="$calls" E2E_CMD_PROVIDED= \
    bash -c "$setup_vars_source
glab() {
  printf '%s\n' \"\$*\" >> \"\$GLAB_CALLS\"
  case \"\$*\" in *--paginate*) printf '[{\"key\":\"BOUCLE_E2E_COMMAND\"}]' ;; esac
}
setup_var_env_or_default BOUCLE_E2E_COMMAND \"\${E2E_CMD_PROVIDED:-}\" 'bash bin/boucle-ci ops-observe --e2e'"
  assert_success
  assert_line "  = BOUCLE_E2E_COMMAND kept (existing value)"
  run grep -c -E -- '-X (PUT|POST)' "$calls"
  assert_output "0"
}

@test "#418: the ops e2e default is written on a first install (class 3)" {
  local calls="$BATS_TEST_TMPDIR/glab.calls"
  run env FORGE=gitlab HOST=gitlab.example.com PROJECT_ID=42 DRY_RUN=false PASS=0 FAIL=0 SKIP=0 \
    SETUP_VAR_NAMES= SETUP_VAR_NAMES_READY=false GLAB_CALLS="$calls" E2E_CMD_PROVIDED= \
    bash -c "$setup_vars_source
glab() {
  printf '%s\n' \"\$*\" >> \"\$GLAB_CALLS\"
  case \"\$*\" in *--paginate*) printf '[]' ;; esac
}
setup_var_env_or_default BOUCLE_E2E_COMMAND \"\${E2E_CMD_PROVIDED:-}\" 'bash bin/boucle-ci ops-observe --e2e'"
  assert_success
  assert_output --partial "BOUCLE_E2E_COMMAND set (bash bin/boucle-ci ops-observe --e2e)"
  run grep -- '-X POST /projects/42/variables -f key=BOUCLE_E2E_COMMAND -f value=bash bin/boucle-ci ops-observe --e2e' "$calls"
  assert_success
}

@test "#418: the ops preset writes BOUCLE_E2E_COMMAND through the three-class seam" {
  run grep -F 'setup_var_env_or_default BOUCLE_E2E_COMMAND "${E2E_CMD_PROVIDED:-}" "$E2E_CMD"' bin/setup
  assert_success
  run grep -E '^\s*ops_ci_var_set BOUCLE_E2E_COMMAND' bin/setup
  assert_failure
}
