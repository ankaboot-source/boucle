#!/usr/bin/env bats
# shellcheck disable=SC2154 # BATS_TEST_DIRNAME is set by bats at runtime
# test/jc-env-allowlist.bats — the jcode child environment gate (#202).
#
# bin/jc used to launch jcode with the whole CI job environment inherited,
# minus a hand-picked unset list. #202 inverts that: every launch runs under
# `env -i` plus an explicit allowlist built in ONE function (jc_agent_env).
#
# The suite observes the child environment with a stub `jcode` first on PATH
# that dumps `env` to a file. No network: the provider probe is disabled
# (BOUCLE_QUOTA_PROBE=false) except in the freeride-rotation case, where a
# stub `curl` answers 200. `BOUCLE_DRY_RUN=true` reaches the real launch line
# without a provider.
#
# The strict "nothing else" assertion derives the expected allowlist NAMES
# from bin/jc's own arrays (plus the freeride catalog, the same single source
# the config generator reads) instead of hand-copying them: a name added to a
# launch without an allowlist entry fails here.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  TMP="$(mktemp -d)"
  mkdir -p "$TMP/stub" "$TMP/ws" "$TMP/home" "$TMP/tmp"

  # Hermeticity: never inherit the caller's live loop config or secrets.
  local _v
  for _v in $(env | grep -oE '^BOUCLE_[A-Z0-9_]+'); do
    unset "$_v"
  done
  unset CLOUDFLARE_API_TOKEN AWS_SECRET_ACCESS_KEY GITHUB_TOKEN CI_JOB_TOKEN \
    CI_PROJECT_DIR CI_JOB_ID CI_DEFAULT_BRANCH GITHUB_REPOSITORY \
    GITHUB_SERVER_URL GITHUB_API_URL CI_PROJECT_ID CI_PROJECT_PATH \
    CI_REPOSITORY_URL 2> /dev/null || true

  unset BOUCLE_DRY_RUN BOUCLE_AGENT_ENV 2> /dev/null || true

  export PATH="$TMP/stub:$PATH"
  export HOME="$TMP/home"
  export TMPDIR="$TMP/tmp"
  export JCODE_HOME="$TMP/jcodehome"

  # The harness contract (a CI job always has these).
  export BOUCLE_HOME="$REPO"
  export BOUCLE_WORKSPACE="$TMP/ws"
  export BOUCLE_ISSUE=202
  export BOUCLE_ITERATION=1
  export BOUCLE_ROLE=e2e
  export BOUCLE_FORGE=github
  export BOUCLE_FORGE_HOST=github.example.invalid
  export BOUCLE_PROJECT_ID="acme/widget"
  export BOUCLE_PROJECT_PATH="acme/widget"
  export BOUCLE_DEFAULT_BRANCH=main
  export BOUCLE_BOT_USERNAME=up-bot
  export BOUCLE_MONO_USER=false
  export BOUCLE_DEPLOY_MODE=self
  export BOUCLE_SPEC_PROFILE=strict
  export BOUCLE_LIVE_URL="https://preview.example.invalid/"
  export BOUCLE_ISSUE_BODY="The issue body the triage reads."
  export BOUCLE_TOKEN="forge-token-1234567890"
  # Keep the loop's metrics branch writer out of the fixture workspace.
  export BOUCLE_METRICS_ENABLED=false
  # No provider probe unless a test turns it on.
  export BOUCLE_QUOTA_PROBE=false

  # Ambient secrets and unlisted names that MUST NOT cross the launch line.
  export CLOUDFLARE_API_TOKEN="cf-secret-1234567890"
  export BOUCLE_UPSTREAM_TOKEN="upstream-secret-1234567890"
  export AWS_SECRET_ACCESS_KEY="aws-secret-1234567890"
  export BOUCLE_UNLISTED_SIBLING="unlisted-1234567890"
  export AMBIENT_UNLISTED_SECRET="ambient-1234567890"

  # Legacy (non-freeride) LLM configuration: the config generator needs it.
  export BOUCLE_LLM_BASE_URL="https://llm.example.invalid/v1"
  export BOUCLE_LLM_API_KEY="llm-key-1234567890"
}

teardown() {
  rm -rf "$TMP"
}

# stub_jcode [first_emitting_attempt]
#
# Write a fake jcode first on PATH. It records its invocation number and its
# COMPLETE environment to $TMP/env.<n>. From attempt <first_emitting_attempt>
# on it prints a line the post-run guards accept as agent activity; earlier
# attempts print nothing, which is bin/jc's "API down" signal.
stub_jcode() {
  local emit_from="${1:-1}"
  cat > "$TMP/stub/jcode" << EOF
#!/usr/bin/env bash
n=\$(cat "$TMP/invocations" 2> /dev/null || echo 0)
n=\$((n + 1))
echo "\$n" > "$TMP/invocations"
env | sort > "$TMP/env.\$n"
if [ "\$n" -ge $emit_from ]; then
  echo "[forge-note] write ok"
fi
exit 0
EOF
  chmod +x "$TMP/stub/jcode"
}

stub_curl() {
  cat > "$TMP/stub/curl" << 'EOF'
#!/usr/bin/env bash
# probe_provider only consumes the -w '%{http_code}' output.
echo 200
EOF
  chmod +x "$TMP/stub/curl"
}

# array_names <array> — print the literal items of a top-level bash array in
# bin/jc, one per line. The allowlist arrays are deliberately multiline.
array_names() {
  awk -v name="$1" '
    $0 ~ "^" name "=\\(" {
      inside = 1
      raw = $0
      sub(/^[^(]*\(/, "", raw)
      sub(/[[:space:]]+$/, "", raw)
      if (raw != "") print raw
      if ($0 ~ /\)/) exit
      next
    }
    inside {
      raw = $0
      sub(/[[:space:]]+$/, "", raw)
      if (raw ~ /^\)$/) exit
      gsub(/^[[:space:]]+/, "", raw)
      if (raw != "") print raw
    }
  ' "$REPO/bin/jc"
}

# allowlist_names — the names jc_agent_env may pass, derived from bin/jc's
# arrays and the freeride catalog (the same source ensure_jcode_config reads).
allowlist_names() {
  {
    array_names JC_RUNTIME_ENV_NAMES
    array_names JC_LLM_KEY_ENVS
    array_names JC_FORGE_TOKEN_ENV_NAMES
    array_names JC_JCODE_ENV_NAMES
    array_names JC_BOUCLE_CONFIG_ENV_NAMES
    # shellcheck source=/dev/null
    bash -c '. "$1/lib/freeride.sh"; freeride_catalog' _ "$REPO" | cut -d'|' -f3
    # bash itself exports these into any script it starts; they are not
    # inherited from the CI job.
    printf '%s\n' PWD SHLVL _ OLDPWD
  } | sed '/^$/d' | sort -u
}

dump_has() {
  grep -qxF "$1" "$TMP/env.1"
}

dump_lacks() {
  ! grep -q "^$1=" "$TMP/env.1"
}

# ── Happy path + regression ────────────────────────────────────────────

@test "dry-run: the child environment is the allowlist and nothing else" {
  stub_jcode 1
  export BOUCLE_DRY_RUN=true
  run "$REPO/bin/jc" e2e
  assert_success
  [ -f "$TMP/env.1" ]

  # The configuration the agent and its tool shells need crosses.
  dump_has "BOUCLE_DEPLOY_MODE=self"
  dump_has "BOUCLE_LLM_API_KEY=llm-key-1234567890"
  dump_has "BOUCLE_TOKEN=forge-token-1234567890"
  dump_has "BOUCLE_FORGE=github"
  dump_has "BOUCLE_HOME=$REPO"
  dump_has "BOUCLE_WORKSPACE=$TMP/ws"
  dump_has "BOUCLE_ISSUE=202"
  dump_has "BOUCLE_ISSUE_BODY=The issue body the triage reads."
  dump_has "HOME=$TMP/home"
  dump_has "TMPDIR=$TMP/tmp"
  grep -q "^PATH=$TMP/stub:" "$TMP/env.1"

  # Nothing outside the enumerated allowlist reached the child — the
  # strict form of the regression criterion.
  local names expected extra
  names=$(cut -d= -f1 "$TMP/env.1" | sort -u)
  expected=$(allowlist_names)
  extra=$(comm -23 <(printf '%s\n' "$names") <(printf '%s\n' "$expected"))
  if [ -n "$extra" ]; then
    printf 'unlisted names reached the child:\n%s\n' "$extra"
    return 1
  fi
}

@test "regression: named engine secrets are cut while deploy mode and the LLM key cross" {
  stub_jcode 1
  export BOUCLE_DRY_RUN=true
  run "$REPO/bin/jc" e2e
  assert_success

  dump_lacks CLOUDFLARE_API_TOKEN
  dump_lacks BOUCLE_UPSTREAM_TOKEN
  dump_lacks AWS_SECRET_ACCESS_KEY
  dump_lacks BOUCLE_UNLISTED_SIBLING
  dump_lacks AMBIENT_UNLISTED_SECRET
  dump_has "BOUCLE_DEPLOY_MODE=self"
  dump_has "BOUCLE_LLM_API_KEY=llm-key-1234567890"
}

@test "regression: the related-issues floor crosses, so the agent's own search honours it (#385)" {
  export BOUCLE_RELATED_MIN_SCORE=0.42
  export BOUCLE_DRY_RUN=true
  stub_jcode
  run bash "$REPO/bin/jc" e2e
  [ -f "$TMP/env.1" ]
  run grep -x 'BOUCLE_RELATED_MIN_SCORE=0.42' "$TMP/env.1"
  assert_success
}

@test "edge: an unset allowlisted LLM variable leaves nothing behind and jcode still starts" {
  # Freeride mode: the legacy pair must be absent, one freeride key stays
  # unset. The key is permitted, not required.
  unset BOUCLE_LLM_BASE_URL BOUCLE_LLM_API_KEY
  unset BOUCLE_NVIDIA_API_KEY
  export BOUCLE_GROQ_API_KEY="groq-key-1234567890"
  stub_jcode 1
  export BOUCLE_DRY_RUN=true
  run "$REPO/bin/jc" e2e
  assert_success

  dump_has "BOUCLE_GROQ_API_KEY=groq-key-1234567890"
  dump_lacks BOUCLE_NVIDIA_API_KEY
  dump_lacks BOUCLE_LLM_API_KEY
}

# ── Parity between launch sites ────────────────────────────────────────

# strip_volatile — one job generates a fresh mktemp verdict path per run, so
# compare the dumps modulo that per-job path (and bash's own SHLVL/PWD/_).
strip_volatile() {
  grep -vE '^(BOUCLE_VERDICT_FILE|PWD|SHLVL|_|OLDPWD)=' "$1"
}

@test "parity: primary, dry-run and provider-fallback launches share one builder" {
  # Configure the legacy fallback in EVERY run so the allowlisted variables
  # are identical across the three sites.
  export BOUCLE_FALLBACK_PROVIDER=fallback
  export BOUCLE_FALLBACK_BASE_URL="https://fallback.example.invalid/v1"
  export BOUCLE_FALLBACK_API_KEY="fallback-key-1234567890"

  # Primary launch.
  stub_jcode 1
  run "$REPO/bin/jc" e2e
  assert_success
  strip_volatile "$TMP/env.1" > "$TMP/primary.dump"

  # Dry-run launch.
  rm -f "$TMP/invocations"
  export BOUCLE_DRY_RUN=true
  stub_jcode 1
  run "$REPO/bin/jc" e2e
  assert_success
  strip_volatile "$TMP/env.1" > "$TMP/dry.dump"

  # Section-5b legacy fallback: the primary attempt is API-down (empty log),
  # the fallback attempt answers.
  unset BOUCLE_DRY_RUN
  rm -f "$TMP/invocations"
  stub_jcode 2
  run "$REPO/bin/jc" e2e
  assert_success
  [ -f "$TMP/env.2" ]
  strip_volatile "$TMP/env.2" > "$TMP/fallback.dump"

  run cmp "$TMP/primary.dump" "$TMP/dry.dump"
  assert_success
  run cmp "$TMP/primary.dump" "$TMP/fallback.dump"
  assert_success
  # Both attempts of the fallback path built the same environment too.
  strip_volatile "$TMP/env.1" > "$TMP/fallback-primary.dump"
  run cmp "$TMP/primary.dump" "$TMP/fallback-primary.dump"
  assert_success
}

@test "parity: the freeride provider rotation uses the same builder" {
  unset BOUCLE_LLM_BASE_URL BOUCLE_LLM_API_KEY
  export BOUCLE_NVIDIA_API_KEY="nvidia-key-1234567890"
  export BOUCLE_GROQ_API_KEY="groq-key-1234567890"
  export BOUCLE_QUOTA_PROBE=true
  stub_curl
  stub_jcode 2

  run "$REPO/bin/jc" e2e
  assert_success
  [ -f "$TMP/env.1" ]
  [ -f "$TMP/env.2" ]
  grep -q "rotating to next provider" <<< "$output"

  strip_volatile "$TMP/env.1" > "$TMP/rotation-primary.dump"
  strip_volatile "$TMP/env.2" > "$TMP/rotation-next.dump"
  run cmp "$TMP/rotation-primary.dump" "$TMP/rotation-next.dump"
  assert_success
  assert grep -qxF "BOUCLE_GROQ_API_KEY=groq-key-1234567890" "$TMP/env.2"
  assert grep -qxF "BOUCLE_NVIDIA_API_KEY=nvidia-key-1234567890" "$TMP/env.2"
}

# ── Extension variable ─────────────────────────────────────────────────

@test "extension: BOUCLE_AGENT_ENV admits named variables, never values or siblings" {
  export BOUCLE_AGENT_ENV="BOUCLE_CONSUMER_FLAG BOUCLE_CONSUMER_UNSET"
  export BOUCLE_CONSUMER_FLAG="consumer-value"
  unset BOUCLE_CONSUMER_UNSET 2> /dev/null || true
  stub_jcode 1
  export BOUCLE_DRY_RUN=true
  run "$REPO/bin/jc" e2e
  assert_success

  dump_has "BOUCLE_CONSUMER_FLAG=consumer-value"
  dump_lacks BOUCLE_CONSUMER_UNSET
  dump_lacks BOUCLE_UNLISTED_SIBLING
  dump_lacks BOUCLE_AGENT_ENV
}

@test "extension: an invalid variable name is refused before the child starts" {
  export BOUCLE_AGENT_ENV="BOUCLE_OK NOT-A-NAME"
  export BOUCLE_OK=enabled
  stub_jcode 1
  export BOUCLE_DRY_RUN=true
  run "$REPO/bin/jc" e2e
  assert_failure
  assert_output --partial "not a valid environment variable name"
  [ ! -f "$TMP/env.1" ]
}

# ── Static guarantees ─────────────────────────────────────────────────

@test "static: the config generator's key-name fallbacks match the shared list" {
  # ensure_jcode_config is extracted standalone by test/jc.bats, so it carries
  # `:-` literals for the two legacy names. They MUST equal the first two
  # entries of JC_LLM_KEY_ENVS, or the generated config.toml and the child
  # environment gate would name different variables.
  local first second fallbacks
  first=$(array_names JC_LLM_KEY_ENVS | sed -n '1p')
  second=$(array_names JC_LLM_KEY_ENVS | sed -n '2p')
  [ "$first" = "BOUCLE_LLM_API_KEY" ]
  [ "$second" = "BOUCLE_FALLBACK_API_KEY" ]
  fallbacks=$(grep -oE ':-BOUCLE_(LLM|FALLBACK)_API_KEY\}' "$REPO/bin/jc" | sed 's/^:-//; s/}$//')
  run bash -c "printf '%s\n' \"\$1\" | sort -u" _ "$fallbacks"
  assert_output "$(printf '%s\n%s' "$first" "$second" | sort -u)"
}

@test "static: every JCODE_* exported by bin/jc for the child is in the allowlist" {
  local exported allowlisted
  exported=$(grep -oE '^export (JCODE_[A-Z0-9_]+)=' "$REPO/bin/jc" | sed 's/^export //; s/=$//' | sort -u)
  allowlisted=$(array_names JC_JCODE_ENV_NAMES | sort -u)
  [ -n "$exported" ]
  printf '%s\n' "$exported" > "$TMP/exported"
  printf '%s\n' "$allowlisted" > "$TMP/allowlisted"
  run comm -23 "$TMP/exported" "$TMP/allowlisted"
  assert_output ""
}

@test "static: every jcode launch line goes through the allowlist builder" {
  # No launch line may bypass the array; the sites are the primary launch,
  # the dry-run launch, the freeride rotation and the legacy fallback.
  run bash -c "! grep -nE '^[^#]*jcode --provider-profile' '$REPO/bin/jc' | grep -v 'JC_AGENT_ENV'"
  assert_success
  run bash -c "grep -cE '^[^#]*jcode --provider-profile' '$REPO/bin/jc'"
  [ "$output" -ge 5 ]
  run grep -q 'JC_AGENT_ENV=(env -i)' "$REPO/bin/jc"
  assert_success
}

@test "static: the allowlist never names the excluded secrets" {
  local names name
  names=$(allowlist_names)
  for name in CLOUDFLARE_API_TOKEN BOUCLE_UPSTREAM_TOKEN AWS_SECRET_ACCESS_KEY BOUCLE_TRIGGER_TOKEN; do
    run bash -c "printf '%s\n' \"\$1\" | grep -qxF '$name'" _ "$names"
    assert_failure
  done
}

@test "static: the log-content scrub list is unchanged (env gate and log scrub are separate)" {
  run bash -c "awk '/n = split\\(\"BOUCLE_LLM_API_KEY/,/\", names, \" \"\\)/' '$REPO/bin/jc'"
  assert_success
  assert_output --partial "BOUCLE_LLM_API_KEY"
  assert_output --partial "BOUCLE_UPSTREAM_TOKEN"
  assert_output --partial "CLOUDFLARE_API_TOKEN"
  assert_output --partial "BOUCLE_TOKEN"
}

@test "structured line: one names=N line per launch, a count only, never a value" {
  stub_jcode 1
  export BOUCLE_DRY_RUN=true
  run "$REPO/bin/jc" e2e
  assert_success
  local line lines
  line=$(grep '^\[boucle:env-allowlist\]' <<< "$output")
  [[ "$line" =~ ^\[boucle:env-allowlist\]\ names=[0-9]+$ ]]
  lines=$(grep -c '^\[boucle:env-allowlist\] names=[0-9][0-9]*$' <<< "$output")
  [ "$lines" -eq 1 ]
  run grep -q '1234567890' <<< "$line"
  assert_failure
}
