#!/usr/bin/env bats
# Per-issue token and cost accounting (#35)
#
# Boucle's pitch is a 9.9x cost advantage over Claude Code
# (docs/cost-benchmark.md). Until now a user could not verify that on their
# own repository: the number lived in the README, not in the product.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
}

extract_cost_funcs() {
  awk '/^extract_token_usage\(\) \{/,/^}/' bin/jc > "$1"
  awk '/^record_cost\(\) \{/,/^}/' bin/jc >> "$1"
}

summary_func() {
  awk '/^boucle_cost_summary\(\) \{/,/^}/' lib/boucle.sh > "$1"
}

@test "cost: token usage is summed across every call in the log" {
  TMPF=$(mktemp); LOG=$(mktemp)
  extract_cost_funcs "$TMPF"
  printf '{"usage":{"prompt_tokens": 1200, "completion_tokens":340}}\nusage: {"prompt_tokens":800,"completion_tokens": 60}\n' > "$LOG"
  run bash -c "source '$TMPF'; extract_token_usage '$LOG' prompt_tokens"
  assert_output "2000"
  run bash -c "source '$TMPF'; extract_token_usage '$LOG' completion_tokens"
  assert_output "400"
  rm -f "$TMPF" "$LOG"
}

@test "cost: a log with no usage reports nothing rather than zero" {
  # Fabricating a number would be worse than reporting none.
  TMPF=$(mktemp); LOG=$(mktemp)
  extract_cost_funcs "$TMPF"
  printf 'wrote src/index.astro\n' > "$LOG"
  run bash -c "source '$TMPF'; extract_token_usage '$LOG' prompt_tokens"
  assert_output ""
  rm -f "$TMPF" "$LOG"
}

@test "cost: entries accumulate across iterations instead of overwriting" {
  TMPF=$(mktemp); T=$(mktemp -d)
  extract_cost_funcs "$TMPF"
  printf '{"prompt_tokens":100,"completion_tokens":10}\n' > "$T/agent-output.log"
  bash -c "
    AGENT_LOG='$T/agent-output.log'; STATE_DIR='$T'; ROLE=worker; ITERATION=1
    MODEL=m; PROVIDER_PROFILE=p
    source '$TMPF'
    record_cost
    ITERATION=2 record_cost
  " 2> /dev/null
  run jq '.entries | length' "$T/cost.json"
  assert_output "2"
  rm -rf "$TMPF" "$T"
}

@test "cost: no dollar figure without BOUCLE_PRICING_JSON" {
  # Provider prices drift and boucle is provider-agnostic: a confident
  # wrong number is worse than tokens alone.
  TMPF=$(mktemp); T=$(mktemp -d)
  extract_cost_funcs "$TMPF"
  printf '{"prompt_tokens":100,"completion_tokens":10}\n' > "$T/agent-output.log"
  bash -c "
    AGENT_LOG='$T/agent-output.log'; STATE_DIR='$T'; ROLE=worker; ITERATION=1
    MODEL=m; PROVIDER_PROFILE=p
    unset BOUCLE_PRICING_JSON
    source '$TMPF'; record_cost
  " 2> /dev/null
  run jq -r '.entries[0].cost_usd' "$T/cost.json"
  assert_output "null"
  rm -rf "$TMPF" "$T"
}

@test "cost: pricing is applied per million tokens" {
  TMPF=$(mktemp); T=$(mktemp -d)
  extract_cost_funcs "$TMPF"
  printf '{"prompt_tokens":2000000,"completion_tokens":1000000}\n' > "$T/agent-output.log"
  bash -c "
    AGENT_LOG='$T/agent-output.log'; STATE_DIR='$T'; ROLE=worker; ITERATION=1
    MODEL=fast; PROVIDER_PROFILE=p
    BOUCLE_PRICING_JSON='{\"fast\":{\"in\":1.0,\"out\":2.0}}'
    source '$TMPF'; record_cost
  " 2> /dev/null
  run jq -r '.entries[0].cost_usd' "$T/cost.json"
  assert_output "4"
  rm -rf "$TMPF" "$T"
}

@test "cost: a fallback run is attributed to the fallback model" {
  # Otherwise the breakdown blames the wrong provider.
  TMPF=$(mktemp); T=$(mktemp -d)
  extract_cost_funcs "$TMPF"
  printf '{"prompt_tokens":10,"completion_tokens":1}\n' > "$T/agent-output.log"
  bash -c "
    AGENT_LOG='$T/agent-output.log'; STATE_DIR='$T'; ROLE=worker; ITERATION=1
    MODEL=primary-model; PROVIDER_PROFILE=primary
    FALLBACK_USED=1; FALLBACK_MODEL=backup-model; FALLBACK_PROVIDER=backup
    source '$TMPF'; record_cost
  " 2> /dev/null
  run jq -r '.entries[0].model' "$T/cost.json"
  assert_output "backup-model"
  rm -rf "$TMPF" "$T"
}

@test "cost summary: prints nothing when there is no accumulator" {
  TMPF=$(mktemp); T=$(mktemp -d)
  summary_func "$TMPF"
  run bash -c "BOUCLE_WORKSPACE='$T'; source '$TMPF'; boucle_cost_summary 7"
  assert_success
  assert_output ""
  rm -rf "$TMPF" "$T"
}

@test "cost summary: groups by role and totals" {
  TMPF=$(mktemp); T=$(mktemp -d); mkdir -p "$T/.boucle-state/7"
  summary_func "$TMPF"
  cat > "$T/.boucle-state/7/cost.json" <<'JSON'
{"entries":[
 {"role":"worker","iteration":1,"prompt_tokens":100,"completion_tokens":10,"cost_usd":0.01},
 {"role":"worker","iteration":2,"prompt_tokens":200,"completion_tokens":20,"cost_usd":0.02},
 {"role":"reviewer","iteration":1,"prompt_tokens":50,"completion_tokens":5,"cost_usd":0.005}
]}
JSON
  run bash -c "BOUCLE_WORKSPACE='$T'; source '$TMPF'; boucle_cost_summary 7"
  assert_success
  assert_output --partial "### Cost"
  assert_output --partial "| worker | 2 | 300 | 30 |"
  assert_output --partial "**350**"
  rm -rf "$TMPF" "$T"
}

@test "cost summary: tokens only, no dollar column, when nothing is priced" {
  TMPF=$(mktemp); T=$(mktemp -d); mkdir -p "$T/.boucle-state/7"
  summary_func "$TMPF"
  cat > "$T/.boucle-state/7/cost.json" <<'JSON'
{"entries":[{"role":"worker","iteration":1,"prompt_tokens":100,"completion_tokens":10,"cost_usd":null}]}
JSON
  run bash -c "BOUCLE_WORKSPACE='$T'; source '$TMPF'; boucle_cost_summary 7"
  assert_success
  assert_output --partial "| Role | Runs | Prompt | Completion |"
  refute_output --partial "Cost |"
  refute_output --partial "$"
  rm -rf "$TMPF" "$T"
}

@test "cost summary: a partially-priced set is flagged as a lower bound" {
  TMPF=$(mktemp); T=$(mktemp -d); mkdir -p "$T/.boucle-state/7"
  summary_func "$TMPF"
  cat > "$T/.boucle-state/7/cost.json" <<'JSON'
{"entries":[
 {"role":"worker","iteration":1,"prompt_tokens":100,"completion_tokens":10,"cost_usd":0.01},
 {"role":"e2e","iteration":1,"prompt_tokens":50,"completion_tokens":5,"cost_usd":null}
]}
JSON
  run bash -c "BOUCLE_WORKSPACE='$T'; source '$TMPF'; boucle_cost_summary 7"
  assert_success
  assert_output --partial "lower bound"
  rm -rf "$TMPF" "$T"
}

@test "cost: the MR description embeds the breakdown on runs that ship code" {
  run grep -q 'cost_block=$(boucle_cost_summary "$BOUCLE_ISSUE"' lib/boucle-ci/worker.sh
  assert_success
}

@test "cost: jcode's [Tokens] upload/download format is parsed (issue #119)" {
  # ollama-cloud transcripts carry usage as "[Tokens] upload: N download: M",
  # not JSON — the JSON-only extractor recorded n/a on every boucle.dev run
  # while the transcript held 15 usage lines.
  TMPF=$(mktemp); LOG=$(mktemp)
  extract_cost_funcs "$TMPF"
  printf '[Tokens] upload: 21628 download: 327\n[Tokens] upload: 38450 download: 149\n' > "$LOG"
  run bash -c "source '$TMPF'; extract_token_usage '$LOG' prompt_tokens"
  assert_output "60078"
  run bash -c "source '$TMPF'; extract_token_usage '$LOG' completion_tokens"
  assert_output "476"
  rm -f "$TMPF" "$LOG"
}

@test "cost: download never trails the bracket — the lone token matches (issue #119)" {
  # 'download' sits AFTER 'upload: N' on the same line, so a bracket-anchored
  # download grep ([Tokens]\s+download:) matches nothing. The download side
  # must grep the word alone.
  TMPF=$(mktemp); LOG=$(mktemp)
  extract_cost_funcs "$TMPF"
  printf '[Tokens] upload: 37649 download: 155\n' > "$LOG"
  run bash -c "source '$TMPF'; extract_token_usage '$LOG' output_tokens"
  assert_output "155"
  rm -f "$TMPF" "$LOG"
}

@test "cost: JSON and jcode formats on one log are BOTH summed" {
  TMPF=$(mktemp); LOG=$(mktemp)
  extract_cost_funcs "$TMPF"
  printf '{"usage":{"prompt_tokens": 5, "completion_tokens": 2}}\n[Tokens] upload: 3 download: 1\n' > "$LOG"
  run bash -c "source '$TMPF'; extract_token_usage '$LOG' prompt_tokens"
  assert_output "8"
  run bash -c "source '$TMPF'; extract_token_usage '$LOG' completion_tokens"
  assert_output "3"
  rm -f "$TMPF" "$LOG"
}

@test "metrics summary: all-n/a tokens publish null, not a fake zero (issue #119)" {
  # The summary's `tonumber? // 0` coerced "n/a" runs into tokens:0 —
  # indistinguishable from "these runs consumed nothing".
  TMPF=$(mktemp); T=$(mktemp -d)
  awk '/^boucle_metrics_hydrate_health\(\) \{/,/^\}/' lib/boucle.sh > "$TMPF"
  awk '/^boucle_metrics_row\(\) \{/,/^\}/' lib/boucle.sh >> "$TMPF"
  mkdir -p "$T/.boucle-state/9"
  printf '{"timestamp":"t","role":"e2e","iteration":1,"exit_code":0,"prompt_chars":10,"tokens":"n/a","cost_usd":"n/a","model":"m","provider":"p","skills":[],"skills_evidence":"not-invoked","arm":"full","setup_fail":"","swarm_spawns":0}\n' \
    > "$T/.boucle-state/9/health.jsonl"
  run bash -c "BOUCLE_WORKSPACE='$T'; BOUCLE_PROJECT_ID=acme/site; BOUCLE_METRICS_ENABLED=false; source '$TMPF'; boucle_metrics_row 9 done"
  assert_success
  assert_output --partial '"tokens":null'
  refute_output --partial '"tokens":0'
  rm -rf "$TMPF" "$T"
}

# ── Per-issue cost in the done note (#452) ────────────────────────────────
#
# `bin/boucle done` runs in the HUMAN's checkout, where
# `.boucle-state/<iid>/cost.json` does not exist: the durable source is the
# issue's own row on boucle/metrics. These tests pin the reader, not the
# fetch — the fetch is stubbed, the branch is exercised by boucle-done.bats.

note_funcs() {
  awk '/^boucle_thousands\(\) \{/,/^}/' lib/boucle.sh > "$1"
  awk '/^boucle_cost_note_line\(\) \{/,/^}/' lib/boucle.sh >> "$1"
}

@test "cost note: reports the issue's tokens, cost and run count from its metrics row" {
  TMPF=$(mktemp); ROWS=$(mktemp)
  note_funcs "$TMPF"
  cat > "$ROWS" <<'JSONL'
{"timestamp":"2026-12-02T10:00:00Z","issue":"7","terminal":"done","runs":6,"tokens":1234567,"cost_usd":1.2345,"coverage":"complete"}
JSONL
  run bash -c "
    source '$TMPF'
    boucle_metrics_fetch_to() { cp '$ROWS' \"\$1\"; }
    boucle_cost_note_line 7"
  assert_success
  assert_output "Cost: 1,234,567 tokens across 6 agent runs — \$1.2345."
  rm -f "$TMPF" "$ROWS"
}

@test "cost note: only the LAST row of the issue counts (a re-publish wins)" {
  TMPF=$(mktemp); ROWS=$(mktemp)
  note_funcs "$TMPF"
  cat > "$ROWS" <<'JSONL'
{"timestamp":"2026-12-02T10:00:00Z","issue":"7","runs":1,"tokens":10,"cost_usd":0.1,"coverage":"complete"}
{"timestamp":"2026-12-02T10:00:00Z","issue":"7","runs":4,"tokens":900,"cost_usd":0.9,"coverage":"complete"}
JSONL
  run bash -c "
    source '$TMPF'
    boucle_metrics_fetch_to() { cp '$ROWS' \"\$1\"; }
    boucle_cost_note_line 7"
  assert_output --partial "900 tokens across 4 agent runs"
  rm -f "$TMPF" "$ROWS"
}

@test "cost note: an unpriced row reports the tokens and calls the cost unmeasured" {
  # A null cost and a zero cost are different facts: an unpriced model MUST
  # NOT render as $0.00.
  TMPF=$(mktemp); ROWS=$(mktemp)
  note_funcs "$TMPF"
  cat > "$ROWS" <<'JSONL'
{"timestamp":"2026-12-02T10:00:00Z","issue":"7","runs":2,"tokens":5000,"cost_usd":null,"coverage":"partial"}
JSONL
  run bash -c "
    source '$TMPF'
    boucle_metrics_fetch_to() { cp '$ROWS' \"\$1\"; }
    boucle_cost_note_line 7"
  assert_success
  assert_output --partial "5,000 tokens across 2 agent runs"
  assert_output --partial "cost not measured"
  refute_output --partial '$0.00'
  rm -f "$TMPF" "$ROWS"
}

@test "cost note: a row with no collected run says so instead of inventing a figure" {
  TMPF=$(mktemp); ROWS=$(mktemp)
  note_funcs "$TMPF"
  cat > "$ROWS" <<'JSONL'
{"timestamp":"2026-12-02T10:00:00Z","issue":"7","runs":null,"tokens":null,"cost_usd":null,"coverage":"no-data","telemetry_gap":["no_health_data"]}
JSONL
  run bash -c "
    source '$TMPF'
    boucle_metrics_fetch_to() { cp '$ROWS' \"\$1\"; }
    boucle_cost_note_line 7"
  assert_success
  assert_output --partial "unknown"
  assert_output --partial "no collected run"
  refute_output --partial '$0.00'
  rm -f "$TMPF" "$ROWS"
}

@test "cost note: a measured zero cost renders as a zero, not as unmeasured" {
  TMPF=$(mktemp); ROWS=$(mktemp)
  note_funcs "$TMPF"
  cat > "$ROWS" <<'JSONL'
{"timestamp":"2026-12-02T10:00:00Z","issue":"7","runs":1,"tokens":10,"cost_usd":0,"coverage":"complete"}
JSONL
  run bash -c "
    source '$TMPF'
    boucle_metrics_fetch_to() { cp '$ROWS' \"\$1\"; }
    boucle_cost_note_line 7"
  assert_success
  assert_output --partial "— \$0."
  refute_output --partial "not measured"
  rm -f "$TMPF" "$ROWS"
}

@test "cost note: an issue with no row says so instead of borrowing another issue's" {
  TMPF=$(mktemp); ROWS=$(mktemp)
  note_funcs "$TMPF"
  cat > "$ROWS" <<'JSONL'
{"timestamp":"2026-12-02T10:00:00Z","issue":"8","runs":6,"tokens":1234567,"cost_usd":1.2345,"coverage":"complete"}
JSONL
  run bash -c "
    source '$TMPF'
    boucle_metrics_fetch_to() { cp '$ROWS' \"\$1\"; }
    boucle_cost_note_line 7"
  assert_success
  assert_output --partial "issue #7 has no row on"
  refute_output --partial "1,234,567"
  rm -f "$TMPF" "$ROWS"
}

@test "cost note: an unreadable branch states why and never kills a set -e caller" {
  # The close must not fail because a figure is missing: this runs under
  # `set -euo pipefail`, the caller's contract.
  TMPF=$(mktemp)
  note_funcs "$TMPF"
  run bash -c "
    set -euo pipefail
    source '$TMPF'
    boucle_metrics_fetch_to() { printf '%s' 'boucle/metrics is unreachable'; return 1; }
    boucle_cost_note_line 7
    echo AFTER"
  assert_success
  assert_output --partial "Cost: unknown — boucle/metrics is unreachable."
  assert_output --partial "AFTER"
  rm -f "$TMPF"
}

@test "cost note: a truncated metrics line costs that row, not the read" {
  TMPF=$(mktemp); ROWS=$(mktemp)
  note_funcs "$TMPF"
  {
    printf '%s\n' '{"timestamp":"2026-12-02T10:00:00Z","issue":"7","runs":1,"tokens":10,"cost_usd":0.1}'
    printf '%s\n' '{"timestamp":"2026-12-02T11:00:00Z","issue":"8","runs":2,"tokens":2'
  } > "$ROWS"
  run bash -c "
    source '$TMPF'
    boucle_metrics_fetch_to() { cp '$ROWS' \"\$1\"; }
    boucle_cost_note_line 7"
  assert_success
  assert_output --partial "10 tokens across 1 agent run"
  rm -f "$TMPF" "$ROWS"
}

@test "cost note: no iid renders nothing" {
  TMPF=$(mktemp); note_funcs "$TMPF"
  run bash -c "source '$TMPF'; boucle_cost_note_line ''"
  assert_success
  assert_output ""
  rm -f "$TMPF"
}

@test "cost note: digit grouping" {
  TMPF=$(mktemp); note_funcs "$TMPF"
  run bash -c "source '$TMPF'; boucle_thousands 1234567"
  assert_output "1,234,567"
  run bash -c "source '$TMPF'; boucle_thousands 1000"
  assert_output "1,000"
  run bash -c "source '$TMPF'; boucle_thousands 999"
  assert_output "999"
  run bash -c "source '$TMPF'; boucle_thousands n/a"
  assert_output ""
  rm -f "$TMPF"
}

@test "cost fetch: a disabled metrics branch says why and returns 1 without exiting" {
  TMPF=$(mktemp); T=$(mktemp -d)
  awk '/^boucle_metrics_enabled\(\) \{/,/^}/' lib/boucle.sh > "$TMPF"
  awk '/^boucle_metrics_fetch_to\(\) \{/,/^}/' lib/boucle.sh >> "$TMPF"
  run bash -c "
    set -euo pipefail
    source '$TMPF'
    reason=\$(BOUCLE_METRICS_ENABLED=false boucle_metrics_fetch_to '$T/out' 2> '$T/err') || true
    printf 'REASON=%s\n' \"\$reason\"
    echo AFTER"
  assert_success
  assert_output --partial "REASON=metrics are disabled (BOUCLE_METRICS_ENABLED)"
  assert_output --partial "AFTER"
  run cat "$T/err"
  assert_output --partial "[boucle] skip: cost telemetry"
  rm -rf "$TMPF" "$T"
}

@test "cost fetch: a checkout with no origin remote says so instead of dying" {
  TMPF=$(mktemp); T=$(mktemp -d)
  awk '/^boucle_metrics_enabled\(\) \{/,/^}/' lib/boucle.sh > "$TMPF"
  awk '/^boucle_metrics_fetch_to\(\) \{/,/^}/' lib/boucle.sh >> "$TMPF"
  run bash -c "
    set -euo pipefail
    cd '$T'
    source '$TMPF'
    boucle_metrics_fetch_to '$T/out' || echo STATUS=\$?
  "
  assert_success
  assert_output --partial "not a git repository"
  rm -rf "$TMPF" "$T"
}

# ── Monthly summary the board shows (#452) ────────────────────────────────

doctor_cost_func() {
  awk '/^doctor_cost_summary\(\) \{/,/^}/' lib/boucle-ci/doctor.sh > "$1"
}

@test "cost summary: sums this month's rows and stores one compact line" {
  TMPF=$(mktemp); ROWS=$(mktemp); WRITES=$(mktemp)
  doctor_cost_func "$TMPF"
  cat > "$ROWS" <<'JSONL'
{"timestamp":"2026-12-02T10:00:00Z","issue":"7","runs":2,"tokens":1000,"cost_usd":0.5,"coverage":"complete"}
{"timestamp":"2026-12-03T10:00:00Z","issue":"8","runs":1,"tokens":2000,"cost_usd":0.25,"coverage":"complete"}
{"timestamp":"2026-11-30T10:00:00Z","issue":"6","runs":1,"tokens":99999,"cost_usd":99,"coverage":"complete"}
{"timestamp":"2026-12-03T11:00:00Z","event":"heartbeat"}
JSONL
  run bash -c "
    source '$TMPF'
    boucle_metrics_fetch_to() { cp '$ROWS' \"\$1\"; }
    forge_ci_var_get() { echo ''; }
    forge_ci_var_set() { printf '%s=[%s]\n' \"\$1\" \"\$2\" >> '$WRITES'; }
    doctor_cost_summary 2026-12"
  assert_success
  assert_output --partial "2 issue(s), 3000 tokens, \$0.75"
  run cat "$WRITES"
  assert_output "BOUCLE_COST_SUMMARY=[2026-12|2|3000|0.75|0]"
  rm -f "$TMPF" "$ROWS" "$WRITES"
}

@test "cost summary: a month with no row stores an EMPTY summary (the board omits the line)" {
  # Not a zero: a month nobody measured must not render as $0.00, and a
  # previous month's figure must not survive the rollover.
  TMPF=$(mktemp); ROWS=$(mktemp); WRITES=$(mktemp)
  doctor_cost_func "$TMPF"
  printf '%s\n' '{"timestamp":"2026-11-02T10:00:00Z","issue":"7","runs":2,"tokens":1000,"cost_usd":0.5,"coverage":"complete"}' > "$ROWS"
  run bash -c "
    source '$TMPF'
    boucle_metrics_fetch_to() { cp '$ROWS' \"\$1\"; }
    forge_ci_var_get() { echo '2026-11|1|1000|0.5|0'; }
    forge_ci_var_set() { printf '%s=[%s]\n' \"\$1\" \"\$2\" >> '$WRITES'; }
    doctor_cost_summary 2026-12"
  assert_success
  assert_output --partial "no metrics row yet"
  run cat "$WRITES"
  assert_output "BOUCLE_COST_SUMMARY=[]"
  rm -f "$TMPF" "$ROWS" "$WRITES"
}

@test "cost summary: an unchanged summary is not rewritten" {
  TMPF=$(mktemp); ROWS=$(mktemp); WRITES=$(mktemp)
  doctor_cost_func "$TMPF"
  printf '%s\n' '{"timestamp":"2026-12-02T10:00:00Z","issue":"7","runs":2,"tokens":1000,"cost_usd":0.5,"coverage":"complete"}' > "$ROWS"
  run bash -c "
    source '$TMPF'
    boucle_metrics_fetch_to() { cp '$ROWS' \"\$1\"; }
    forge_ci_var_get() { echo '2026-12|1|1000|0.5|0'; }
    forge_ci_var_set() { echo UNEXPECTED_WRITE >> '$WRITES'; }
    doctor_cost_summary 2026-12"
  assert_success
  assert_output --partial "unchanged — not rewritten"
  run cat "$WRITES"
  assert_output ""
  rm -f "$TMPF" "$ROWS" "$WRITES"
}

@test "cost summary: an unreadable branch writes nothing (the stored figure stands)" {
  TMPF=$(mktemp); WRITES=$(mktemp)
  doctor_cost_func "$TMPF"
  run bash -c "
    source '$TMPF'
    boucle_metrics_fetch_to() { printf '%s' 'boucle/metrics is unreachable'; return 1; }
    forge_ci_var_get() { echo '2026-12|1|1000|0.5|0'; }
    forge_ci_var_set() { echo UNEXPECTED_WRITE >> '$WRITES'; }
    doctor_cost_summary 2026-12 2> /dev/null"
  assert_success
  assert_output --partial "not computed"
  run cat "$WRITES"
  assert_output ""
  rm -f "$TMPF" "$WRITES"
}

@test "cost summary: an unpriced row keeps the token figure and marks the total a lower bound" {
  TMPF=$(mktemp); ROWS=$(mktemp); WRITES=$(mktemp)
  doctor_cost_func "$TMPF"
  cat > "$ROWS" <<'JSONL'
{"timestamp":"2026-12-02T10:00:00Z","issue":"7","runs":2,"tokens":1000,"cost_usd":0.5,"coverage":"complete"}
{"timestamp":"2026-12-03T10:00:00Z","issue":"8","runs":1,"tokens":2000,"cost_usd":null,"coverage":"partial"}
JSONL
  run bash -c "
    source '$TMPF'
    boucle_metrics_fetch_to() { cp '$ROWS' \"\$1\"; }
    forge_ci_var_get() { echo ''; }
    forge_ci_var_set() { printf '%s=[%s]\n' \"\$1\" \"\$2\" >> '$WRITES'; }
    doctor_cost_summary 2026-12"
  assert_success
  assert_output --partial "lower bound"
  run cat "$WRITES"
  assert_output "BOUCLE_COST_SUMMARY=[2026-12|2|3000|0.5|1]"
  rm -f "$TMPF" "$ROWS" "$WRITES"
}

@test "cost summary: a wholly unpriced month yields no cost figure at all" {
  TMPF=$(mktemp); ROWS=$(mktemp); WRITES=$(mktemp)
  doctor_cost_func "$TMPF"
  printf '%s\n' '{"timestamp":"2026-12-02T10:00:00Z","issue":"7","runs":2,"tokens":1000,"cost_usd":null,"coverage":"partial"}' > "$ROWS"
  run bash -c "
    source '$TMPF'
    boucle_metrics_fetch_to() { cp '$ROWS' \"\$1\"; }
    forge_ci_var_get() { echo ''; }
    forge_ci_var_set() { printf '%s=[%s]\n' \"\$1\" \"\$2\" >> '$WRITES'; }
    doctor_cost_summary 2026-12"
  assert_success
  run cat "$WRITES"
  assert_output "BOUCLE_COST_SUMMARY=[2026-12|1|1000||1]"
  rm -f "$TMPF" "$ROWS" "$WRITES"
}

@test "cost summary: two rows for one issue count one issue (a re-publish is not a delivery)" {
  TMPF=$(mktemp); ROWS=$(mktemp); WRITES=$(mktemp)
  doctor_cost_func "$TMPF"
  cat > "$ROWS" <<'JSONL'
{"timestamp":"2026-12-01T10:00:00Z","issue":"7","runs":1,"tokens":10,"cost_usd":0.1,"coverage":"partial"}
{"timestamp":"2026-12-02T10:00:00Z","issue":"7","runs":3,"tokens":90,"cost_usd":0.9,"coverage":"complete"}
JSONL
  run bash -c "
    source '$TMPF'
    boucle_metrics_fetch_to() { cp '$ROWS' \"\$1\"; }
    forge_ci_var_get() { echo ''; }
    forge_ci_var_set() { printf '%s=[%s]\n' \"\$1\" \"\$2\" >> '$WRITES'; }
    doctor_cost_summary 2026-12"
  assert_success
  run cat "$WRITES"
  assert_output "BOUCLE_COST_SUMMARY=[2026-12|1|90|0.9|0]"
  rm -f "$TMPF" "$ROWS" "$WRITES"
}

@test "cost summary: the doctor computes it on every sweep, before the cadence early return" {
  # A transition-triggered render happens in a webhook job and reads the
  # variable, so a monitor pass — the one that returns early — must still
  # leave it fresh. The call therefore sits above the adaptive-cadence gate.
  run bash -c "
    call=\$(grep -n 'doctor_cost_summary || true' lib/boucle-ci/doctor.sh | cut -d: -f1 | head -1)
    cadence=\$(grep -n 'Adaptive cadence' lib/boucle-ci/doctor.sh | cut -d: -f1 | head -1)
    [ -n \"\$call\" ] || { echo NO_CALL; exit 1; }
    [ -n \"\$cadence\" ] || { echo NO_CADENCE; exit 1; }
    [ \"\$call\" -lt \"\$cadence\" ] && echo ORDERED
  "
  assert_success
  assert_output --partial "ORDERED"
}
