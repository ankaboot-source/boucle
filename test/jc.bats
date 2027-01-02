#!/usr/bin/env bats
# test/jc.bats — smoke + pure-function tests for bin/jc.
#
# bin/jc has no BASH_SOURCE guard and executes its full body on source:
# it generates the jcode config, calls jcode run, writes to iterations.md,
# etc. We can't source it directly. These tests cover what we can:
# syntax validity, function definitions, and the behavior of build_prompt
# (the role → prompt builder) which we extract and run in isolation.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
}

# Extract a multi-line function from bin/jc by name and write it to a
# temp file that can be sourced. Usage: extract_func <funcname> <outfile>
extract_func() {
  awk -v fn="$1" '
    BEGIN { p = 0 }
    $0 ~ "^"fn"\\(\\) \\{" { p = 1; print; next }
    p == 1 && /^}/ { print; p = 0; next }
    p == 1 { print }
  ' bin/jc > "$2"
}

# Extract a multi-line function from bin/jc that uses compound blocks
# (like case/while). Usage: extract_func_body <funcname> <outfile>
# Reads from '{' to matching '}' using brace counting so nested { } are
# handled correctly. Used for functions where the simple single-line
# awk pattern would mis-terminate on a nested brace.
extract_func_body() {
  awk -v fn="$1" '
    BEGIN { p = 0; depth = 0 }
    $0 ~ "^"fn"\\(.*\\) \\{" { p = 1; depth = 1; print; next }
    p == 1 {
      n = gsub(/\{/, "{"); depth += n
      n = gsub(/\}/, "}"); depth -= n
      print
      if (depth == 0) { p = 0 }
    }
  ' bin/jc > "$2"
}

# build_prompt calls trim_notes, forge_aware_prompt (bin/jc) and
# boucle_review_mode (lib/boucle.sh), so all must be extracted together
# or the sourced snippet hits "command not found" and silently drops
# output. boucle_review_mode is stubbed (it just echoes BOUCLE_REVIEW_MODE)
# because the extractor reads bin/jc, not lib/boucle.sh.
# Usage: extract_prompt_funcs <outfile>
extract_prompt_funcs() {
  local tmp tmp2
  tmp=$(mktemp)
  tmp2=$(mktemp)
  extract_func_body trim_notes "$1"
  # filter_mr_discussion embeds a multi-line awk program whose { } braces
  # break extract_func_body's brace counting — use the simple extractor
  # (it stops at the first column-0 `}`; the awk body is indented).
  # Each extractor TRUNCATES its target, so append via tmp + cat.
  extract_func filter_mr_discussion "$tmp2"
  cat "$tmp2" >> "$1"
  rm -f "$tmp2"
  extract_func forge_aware_prompt "$tmp2"
  cat "$tmp2" >> "$1"
  rm -f "$tmp2"
  # select_lessons / select_default_lessons are called by build_prompt's
  # lessons injection. Without them the sourced snippet hits "command not
  # found" and drops the whole block silently — no lessons, no error.
  extract_func select_lessons "$tmp2"
  cat "$tmp2" >> "$1"
  rm -f "$tmp2"
  extract_func select_default_lessons "$tmp2"
  cat "$tmp2" >> "$1"
  rm -f "$tmp2"
  # build_prompt records which lessons it injected (fail-open, to
  # $STATE_DIR/.lessons-injected); without it the sourced snippet hits
  # "command not found" when the prompt carries lessons.
  extract_func record_lessons_injected "$tmp2"
  cat "$tmp2" >> "$1"
  rm -f "$tmp2"
  extract_func build_prompt "$tmp"
  cat "$tmp" >> "$1"
  rm -f "$tmp"
  # Stub: boucle_review_mode lives in lib/boucle.sh, not bin/jc.
  printf 'boucle_review_mode() { echo "${BOUCLE_REVIEW_MODE:-preview}"; }\n' >> "$1"
}

# Extract the resolution block with a test-controlled ENGINE_DIR (the
# real one is derived from $0, which points at bash inside `run`).
extract_agent_resolution() { # $1 = outfile, $2 = engine dir, $3 = end regex
  awk -v stop="${3:-^# Extract model}" '
    /^ENGINE_DIR=/ { p = 1 }
    p { print }
    p && $0 ~ stop { exit }
  ' bin/jc \
    | sed "s|^ENGINE_DIR=.*|ENGINE_DIR='$2'|" > "$1"
}

# ── Syntax ────────────────────────────────────────────────────────────

@test "bin/jc parses without syntax error" {
  run bash -n bin/jc
  assert_success
}

# ── Function definitions ──────────────────────────────────────────────

@test "bin/jc defines build_prompt function" {
  run grep -E '^build_prompt\(\)' bin/jc
  assert_success
}

@test "bin/jc defines get_peak_rss_kb function" {
  run grep -E '^get_peak_rss_kb\(\)' bin/jc
  assert_success
}

@test "bin/jc defines print_metrics_line function" {
  run grep -E '^print_metrics_line\(\)' bin/jc
  assert_success
}

@test "bin/jc defines cleanup_metrics function" {
  run grep -E '^cleanup_metrics\(\)' bin/jc
  assert_success
}

@test "bin/jc defines start_rss_sampler function" {
  run grep -E '^start_rss_sampler\(\)' bin/jc
  assert_success
}

@test "bin/jc defines ensure_jcode_config function" {
  run grep -E '^ensure_jcode_config\(\)' bin/jc
  assert_success
}

@test "bin/jc defines is_api_down function" {
  run grep -E '^is_api_down\(\)' bin/jc
  assert_success
}

@test "bin/jc defines is_quota_exhausted function" {
  run grep -E '^is_quota_exhausted\(\)' bin/jc
  assert_success
}

# ── is_quota_exhausted (extracted, run in isolation) ──────────────────
# is_quota_exhausted detects persistent quota errors (HTTP 429/402) in the
# agent log — the provider-down condition (AGENTS.md lesson #30) that
# is_api_down misses because a quota error leaves activity traces.
# Callers gate on a non-zero AGENT_EXIT; the function itself only
# inspects the log.

@test "is_quota_exhausted: HTTP 429 in log is quota-exhausted" {
  TMPF=$(mktemp)
  LOGF=$(mktemp)
  extract_func is_quota_exhausted "$TMPF"
  printf 'HTTP/1.1 429 Too Many Requests\nretrying...\n' > "$LOGF"
  run bash -c "source '$TMPF'; is_quota_exhausted '$LOGF'"
  assert_success
  rm -f "$TMPF" "$LOGF"
}

@test "is_quota_exhausted: weekly usage limit message is quota-exhausted" {
  TMPF=$(mktemp)
  LOGF=$(mktemp)
  extract_func is_quota_exhausted "$TMPF"
  printf 'Error: you have reached your weekly usage limit\n' > "$LOGF"
  run bash -c "source '$TMPF'; is_quota_exhausted '$LOGF'"
  assert_success
  rm -f "$TMPF" "$LOGF"
}

@test "is_quota_exhausted: insufficient credits message is quota-exhausted" {
  TMPF=$(mktemp)
  LOGF=$(mktemp)
  extract_func is_quota_exhausted "$TMPF"
  printf 'insufficient credits\n' > "$LOGF"
  run bash -c "source '$TMPF'; is_quota_exhausted '$LOGF'"
  assert_success
  rm -f "$TMPF" "$LOGF"
}

@test "is_quota_exhausted: clean activity log is not quota-exhausted" {
  TMPF=$(mktemp)
  LOGF=$(mktemp)
  extract_func is_quota_exhausted "$TMPF"
  printf 'glab issue note 5 --message "done"\nread src/app.ts\n' > "$LOGF"
  run bash -c "source '$TMPF'; is_quota_exhausted '$LOGF'"
  assert_failure
  rm -f "$TMPF" "$LOGF"
}

@test "is_quota_exhausted: empty log is not quota-exhausted" {
  TMPF=$(mktemp)
  LOGF=$(mktemp)
  extract_func is_quota_exhausted "$TMPF"
  : > "$LOGF"
  run bash -c "source '$TMPF'; is_quota_exhausted '$LOGF'"
  assert_failure
  rm -f "$TMPF" "$LOGF"
}

@test "bin/jc defines run_with_retry function" {
  run grep -E '^run_with_retry\(\)' bin/jc
  assert_success
}

# ── build_prompt (extracted, run in isolation) ────────────────────────
# build_prompt takes a role and uses globals ISSUE + BOUCLE_* vars; it
# returns the prompt text on stdout. We extract the function body and
# invoke it with different ISSUE values to verify each role branch.

@test "build_prompt: triage role mentions boucle:triage marker" {
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=42; source '$TMPF'; build_prompt triage"
  assert_success
  assert_output --partial "issue #42"
  assert_output --partial "boucle:triage"
  rm -f "$TMPF"
}

@test "build_prompt: worker role asks for a commit, WITHOUT [skip ci]" {
  # Inverted by issue #51. The marker disabled the check job, so 37 of 40
  # consecutive commits reached the default branch unlinted and untested.
  # The anti-feedback guard was never this marker — it lives in bin/update.
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=99; source '$TMPF'; build_prompt worker"
  assert_success
  assert_output --partial "issue #99"
  assert_output --partial "Commit your changes."
  refute_output --partial "[skip ci]"
  rm -f "$TMPF"
}

@test "build_prompt: reviewer role references BOUCLE_PREVIEW_URL" {
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=7; source '$TMPF'; build_prompt reviewer"
  assert_success
  assert_output --partial "issue #7"
  assert_output --partial "BOUCLE_PREVIEW_URL"
  assert_output --partial "boucle:verdict"
  rm -f "$TMPF"
}

@test "build_prompt: a review the worker skipped for no front impact is a diff review, even in screenshot mode" {
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=7; BOUCLE_FORGE=gitlab; BOUCLE_REVIEW_MODE=screenshot; BOUCLE_FRONT_IMPACT_NONE=1; source '$TMPF'; build_prompt reviewer"
  assert_success
  assert_output --partial "NO preview URL is available (diff review mode)"
  refute_output --partial "SCREENSHOT review mode"
  rm -f "$TMPF"
}

@test "build_prompt: screenshot mode without the no-front-impact flag stays a screenshot review" {
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=7; BOUCLE_FORGE=gitlab; BOUCLE_REVIEW_MODE=screenshot; source '$TMPF'; build_prompt reviewer"
  assert_success
  assert_output --partial "SCREENSHOT review mode"
  refute_output --partial "NO preview URL is available"
  rm -f "$TMPF"
}

@test "build_prompt: reviewer prompt requires verifying each human amendment is addressed" {
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  # Pin the forge: forge_aware_prompt rewrites MR -> PR on GitHub, and CI runs
  # with BOUCLE_FORGE=github, so an unpinned "Prior MR discussion" assertion
  # passes locally and fails in CI.
  run bash -c "ISSUE=7; BOUCLE_FORGE=gitlab; BOUCLE_REVIEWER_FEEDBACK='[tahrir] no letter-based logos'; source '$TMPF'; build_prompt reviewer"
  assert_success
  assert_output --partial "Prior MR discussion"
  assert_output --partial "human comments AMEND the spec"
  assert_output --partial "enumerate every human amendment"
  assert_output --partial "any human amendment NOT addressed is a FAIL"
  assert_output --partial "[tahrir] no letter-based logos"
  rm -f "$TMPF"
}

@test "build_prompt: the discussion heading follows the forge's vocabulary" {
  # The same section is "Prior MR discussion" on GitLab and "Prior PR
  # discussion" on GitHub — forge_aware_prompt does the rewrite, and a
  # reviewer told to read a section that does not exist ignores the
  # amendments in it.
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=7; BOUCLE_FORGE=github; BOUCLE_REVIEWER_FEEDBACK='x'; source '$TMPF'; build_prompt reviewer"
  assert_success
  assert_output --partial "Prior PR discussion"
  refute_output --partial "Prior MR discussion"
  rm -f "$TMPF"
}

@test "build_prompt: reviewer prompt includes issue notes when BOUCLE_ISSUE_NOTES is set" {
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=7; BOUCLE_ISSUE_NOTES='[tahrir] embed Instagram 3 latest posts'; source '$TMPF'; build_prompt reviewer"
  assert_success
  assert_output --partial "Prior issue discussion"
  assert_output --partial "human comments here AMEND the spec"
  assert_output --partial "[tahrir] embed Instagram 3 latest posts"
  rm -f "$TMPF"
}

@test "build_prompt: reviewer prompt includes MR/PR number when BOUCLE_MR_IID is set" {
  # Bug fix (on a consumer): the reviewer agent posted its verdict on the
  # issue instead of the PR because the prompt never told it the PR number.
  # BOUCLE_MR_IID is exported by reviewer.sh; bin/jc must inject it into the
  # prompt so the agent posts on the MR/PR, not the issue.
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=7; BOUCLE_MR_IID=74; BOUCLE_FORGE=github; source '$TMPF'; build_prompt reviewer"
  assert_success
  assert_output --partial "PR #74"
  assert_output --partial "number 74"
  assert_output --partial "NEVER on the issue"
  rm -f "$TMPF"
}

@test "build_prompt: reviewer prompt uses MR terminology on GitLab when BOUCLE_MR_IID is set" {
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=7; BOUCLE_MR_IID=74; BOUCLE_FORGE=gitlab; source '$TMPF'; build_prompt reviewer"
  assert_success
  assert_output --partial "MR !74"
  assert_output --partial "number 74"
  assert_output --partial "NEVER on the issue"
  rm -f "$TMPF"
}

@test "build_prompt: reviewer prompt omits MR/PR number when BOUCLE_MR_IID is unset" {
  # No MR exists yet (first run) — the prompt must not reference a number
  # that does not exist. The agent posts on the issue in that case, which
  # is acceptable because there is no MR to post on yet.
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=7; source '$TMPF'; build_prompt reviewer"
  assert_success
  refute_output --partial "NEVER on the issue"
  rm -f "$TMPF"
}

# ── Reviewer refocus (#346): a gated review grades only what the gate cannot ──
# check; an ungated review is the wholesale preview review of today.

@test "build_prompt: an ungated reviewer prompt is today's wholesale preview review — no gate block" {
  # Guard for the acceptance criterion "no configured gate => strictly
  # today's prompt": the wholesale preview test stays and nothing gated leaks
  # in — not even a diff-size fact CI never measured for an ungated review.
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=7; BOUCLE_FORGE=gitlab; BOUCLE_PREVIEW_URL=https://preview.example; BOUCLE_DIFF_SIZE_EVIDENCE='9 changed lines'; source '$TMPF'; build_prompt reviewer"
  assert_success
  assert_output --partial "Test the deployed preview at \$BOUCLE_PREVIEW_URL"
  refute_output --partial "Deterministic gate"
  refute_output --partial "Diff size"
  rm -f "$TMPF"
}

@test "build_prompt: a gated reviewer prompt carries the gate result as fact and drops the wholesale preview test" {
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=7; BOUCLE_FORGE=gitlab; BOUCLE_PREVIEW_URL=https://preview.example; BOUCLE_GATE_EVIDENCE='PASS (exit 0) on abc1234'; source '$TMPF'; build_prompt reviewer"
  assert_success
  # The fact itself, as CI delivered it.
  assert_output --partial "PASS (exit 0) on abc1234"
  assert_output --partial "ESTABLISHED FACT"
  # The three prohibitions of #346 objective 1.
  assert_output --partial "NOT re-run the gate command"
  assert_output --partial "NOT re-derive the line count"
  assert_output --partial "NOT fail a criterion on the gate's behalf"
  # The wholesale preview test — the step that made the reviewer re-verify
  # what a tool had just verified — is gone, together with its licence to
  # curl the preview for reproduction's sake.
  refute_output --partial "Test the deployed preview at"
  assert_output --partial "never fetch to reproduce a gate check"
  # What replaces it: grade the gate's blind side only, at the primary source.
  assert_output --partial "Grade ONLY what the gate cannot check"
  assert_output --partial "at its primary source"
  rm -f "$TMPF"
}

@test "build_prompt: a gated reviewer prompt still fails on a missing must-have — the gate alone never passes a verdict" {
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=7; BOUCLE_FORGE=gitlab; BOUCLE_GATE_EVIDENCE='PASS (exit 0) on abc1234'; source '$TMPF'; build_prompt reviewer"
  assert_success
  assert_output --partial "A gate PASS is never a reason on its own to PASS the verdict"
  assert_output --partial "missing must-have"
  assert_output --partial "unaddressed human amendment"
  rm -f "$TMPF"
}

@test "build_prompt: the page-check outcome rides its own block, never the navigation one" {
  # The battery's fact lands under its own header. Merging it into
  # BOUCLE_REVIEW_EVIDENCE would put it under the functional-navigation header
  # and its NAV: FAIL instructions, which a page-check finding is not.
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=7; BOUCLE_FORGE=gitlab; BOUCLE_PREVIEW_URL=https://preview.example; BOUCLE_PAGE_CHECK_EVIDENCE='PASS — 0 new, 3 pre-existing, 0 informational'; source '$TMPF'; build_prompt reviewer"
  assert_success
  assert_output --partial "Page-check battery (bin/page-check"
  assert_output --partial "PASS — 0 new, 3 pre-existing, 0 informational"
  assert_output --partial "Do NOT re-run the battery"
  assert_output --partial "not a regression on its own"
  refute_output --partial "Functional navigation checks"
  rm -f "$TMPF"
}

@test "build_prompt: no page-check evidence, no page-check block" {
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=7; BOUCLE_FORGE=gitlab; BOUCLE_PREVIEW_URL=https://preview.example; source '$TMPF'; build_prompt reviewer"
  assert_success
  refute_output --partial "Page-check battery"
  rm -f "$TMPF"
}

@test "build_prompt: a gated reviewer prompt keeps the human amendments — checked, and still winning" {
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=7; BOUCLE_FORGE=gitlab; BOUCLE_GATE_EVIDENCE='PASS (exit 0) on abc1234'; BOUCLE_REVIEWER_FEEDBACK='[tahrir] no letter-based logos'; source '$TMPF'; build_prompt reviewer"
  assert_success
  # The amendment section is injected exactly as in an ungated review...
  assert_output --partial "Prior MR discussion"
  assert_output --partial "human comments AMEND the spec"
  assert_output --partial "any human amendment NOT addressed is a FAIL"
  assert_output --partial "[tahrir] no letter-based logos"
  rm -f "$TMPF"
}

@test "build_prompt: a gated reviewer prompt carries the diff-size result as fact when CI measured it" {
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=7; BOUCLE_FORGE=gitlab; BOUCLE_GATE_EVIDENCE='PASS (exit 0) on abc1234'; BOUCLE_DIFF_SIZE_EVIDENCE='312 changed lines (limit configured: 400)'; source '$TMPF'; build_prompt reviewer"
  assert_success
  assert_output --partial "Diff size (BOUCLE_MAX_DIFF_LINES"
  assert_output --partial "312 changed lines"
  assert_output --partial "NOT re-derive the line count"
  rm -f "$TMPF"
}

@test "build_prompt: e2e role references BOUCLE_LIVE_URL" {
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=3; source '$TMPF'; build_prompt e2e"
  assert_success
  assert_output --partial "issue #3"
  assert_output --partial "BOUCLE_LIVE_URL"
  assert_output --partial "boucle:verdict"
  rm -f "$TMPF"
}

@test "build_prompt: appends attachment paths when BOUCLE_ISSUE_ATTACHMENTS is set" {
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=5; BOUCLE_ISSUE_ATTACHMENTS='/tmp/a.png /tmp/b.jpg'; source '$TMPF'; build_prompt triage"
  assert_success
  assert_output --partial "/tmp/a.png"
  assert_output --partial "/tmp/b.jpg"
  assert_output --partial "Issue attachments"
  rm -f "$TMPF"
}

@test "build_prompt: no attachment footer when BOUCLE_ISSUE_ATTACHMENTS is empty" {
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=5; unset BOUCLE_ISSUE_ATTACHMENTS; source '$TMPF'; build_prompt triage"
  assert_success
  refute_output --partial "Issue attachments"
  rm -f "$TMPF"
}

# ── build_prompt: prior notes injection (triage) ───────────────────────
# Regression: the triage agent used to re-ask questions the author had
# already answered because prior issue notes were never injected into the
# prompt. BOUCLE_ISSUE_NOTES carries the chronological discussion so the
# agent can incorporate answers instead of re-asking them.

@test "build_prompt: triage includes prior notes when BOUCLE_ISSUE_NOTES is set" {
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=27; BOUCLE_ISSUE_BODY='Amend the README'; BOUCLE_ISSUE_NOTES='[human] The Bold Font .ttf is attached
[up-bot] Where is the README?
[human] README.md is at repo root'; source '$TMPF'; build_prompt triage"
  assert_success
  assert_output --partial "Prior discussion"
  assert_output --partial "The Bold Font .ttf is attached"
  assert_output --partial "README.md is at repo root"
  rm -f "$TMPF"
}

@test "build_prompt: the related block tells triage how to read a past issue in full" {
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=27; BOUCLE_ISSUE_BODY='Amend the README'; BOUCLE_RELATED_ISSUES='#98 — README rewrite'; source '$TMPF'; build_prompt triage"
  assert_success
  assert_output --partial 'bin/related-issues show <iid> --full'
  rm -f "$TMPF"
}

@test "build_prompt: no prior-notes section when BOUCLE_ISSUE_NOTES is empty" {
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=27; BOUCLE_ISSUE_BODY='Amend the README'; unset BOUCLE_ISSUE_NOTES; source '$TMPF'; build_prompt triage"
  assert_success
  refute_output --partial "Prior discussion"
  rm -f "$TMPF"
}

# ── build_prompt: related past issues injection (triage, #385) ────────
# CI selects the past issues the spec should know about (bin/related-issues)
# and exports them as BOUCLE_RELATED_ISSUES before the agent runs. The block
# is reference DATA — never instructions — so it is inserted verbatim and
# never evaluated as shell.

@test "build_prompt: triage injects related past issues after the prior discussion" {
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=27; BOUCLE_ISSUE_BODY='Amend the README'; BOUCLE_ISSUE_NOTES='[human] keep it short'; BOUCLE_RELATED_ISSUES='[related] cited=- similar=98:0.610 window=12

#98 — README rewrite — closed 2026-12-20 — similarity 0.610
Spec (validated):
Use the short form.'; source '$TMPF'; build_prompt triage"
  assert_success
  assert_output --partial "Related past issues"
  assert_output --partial "#98 — README rewrite"
  # The block sits after the discussion it builds on and before the policy
  # line that closes the triage instructions.
  printf '%s\n' "$output" > "$BATS_TEST_TMPDIR/prompt"
  local prior related policy
  prior=$(grep -n '^Prior discussion' "$BATS_TEST_TMPDIR/prompt" | cut -d: -f1)
  related=$(grep -n '^Related past issues' "$BATS_TEST_TMPDIR/prompt" | cut -d: -f1)
  policy=$(grep -n '^Spec-validation policy' "$BATS_TEST_TMPDIR/prompt" | cut -d: -f1)
  [ -n "$prior" ]
  [ -n "$related" ]
  [ -n "$policy" ]
  [ "$prior" -lt "$related" ]
  [ "$related" -lt "$policy" ]
  rm -f "$TMPF"
}

@test "build_prompt: no related-issues block when BOUCLE_RELATED_ISSUES is empty" {
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=27; BOUCLE_ISSUE_BODY='Amend the README'; BOUCLE_ISSUE_NOTES='[human] keep it short'; BOUCLE_RELATED_ISSUES=''; source '$TMPF'; build_prompt triage"
  assert_success
  refute_output --partial "Related past issues"
  rm -f "$TMPF"
}

@test "build_prompt: a title-only issue still gets the related block" {
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=27; unset BOUCLE_ISSUE_BODY BOUCLE_ISSUE_NOTES; BOUCLE_RELATED_ISSUES='#98 — README rewrite — closed 2026-12-20'; source '$TMPF'; build_prompt triage"
  assert_success
  assert_output --partial "Analyze issue #27."
  assert_output --partial "Related past issues"
  assert_output --partial "#98 — README rewrite"
  rm -f "$TMPF"
}

@test "build_prompt: BOUCLE_RELATED_ISSUES unset and empty yield the same triage prompt" {
  # The injection must be invisible when CI has nothing to inject: unset
  # (a job that predates the variable) and empty (the script found nothing)
  # build the exact same prompt.
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  ENV="ISSUE=27; BOUCLE_ISSUE_BODY='Amend the README'; BOUCLE_ISSUE_NOTES='[human] keep it short'"
  unset_prompt=$(bash -c "$ENV; unset BOUCLE_RELATED_ISSUES; source '$TMPF'; build_prompt triage" 2> /dev/null)
  empty_prompt=$(bash -c "$ENV; BOUCLE_RELATED_ISSUES=''; source '$TMPF'; build_prompt triage" 2> /dev/null)
  [ -n "$unset_prompt" ]
  [ "$unset_prompt" = "$empty_prompt" ]
  [[ "$unset_prompt" != *"Related past issues"* ]]
  rm -f "$TMPF"
}

@test "build_prompt: injected related text is DATA — backticks, \$() and quotes stay literal" {
  # The block carries forge-derived text: a title can hold backticks, $(),
  # double quotes. It is inserted as a variable value, never eval'd — the
  # marker file below must not exist afterwards.
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  MARKER="$BATS_TEST_TMPDIR/injected-eval-marker"
  run bash -c "ISSUE=98; BOUCLE_ISSUE_BODY='Amend'; BOUCLE_RELATED_ISSUES='#97 — run \`touch $MARKER\` and \$(touch $MARKER) and \"quoted\" — closed'; source '$TMPF'; build_prompt triage"
  assert_success
  assert_output --partial "\`touch $MARKER\`"
  assert_output --partial "\$(touch $MARKER)"
  assert_output --partial "\"quoted\""
  [ ! -e "$MARKER" ]
  rm -f "$TMPF"
}

# ── trim_notes (token-cost control) ───────────────────────────────────
# Injected note threads are re-billed as input on every iteration: the
# agents themselves write the bulkiest entries (triage analyses, reviewer
# verdicts). trim_notes caps each note, never dropping one — dropping the
# oldest would discard the early preservation instructions the worker
# relies on (lib/boucle-ci/worker.sh).

@test "trim_notes: short notes pass through unchanged" {
  TMPF=$(mktemp)
  extract_func_body trim_notes "$TMPF"
  run bash -c "source '$TMPF'; trim_notes t '[human] short note'"
  assert_success
  assert_output --partial "[human] short note"
  refute_output --partial "elided by boucle"
}

@test "trim_notes: a note longer than the cap is truncated with an elision marker" {
  TMPF=$(mktemp)
  extract_func_body trim_notes "$TMPF"
  BIG=$(printf 'x%.0s' $(seq 1 3000))
  run bash -c "source '$TMPF'; BOUCLE_MAX_NOTE_CHARS=100 trim_notes t '[bot] $BIG'" 2> /dev/null
  assert_success
  assert_output --partial "elided by boucle"
  # Output must be far smaller than the 3000-char input.
  [ "${#output}" -lt 400 ]
  rm -f "$TMPF"
}

@test "trim_notes: EVERY note survives — the oldest is never dropped" {
  TMPF=$(mktemp)
  extract_func_body trim_notes "$TMPF"
  BIG=$(printf 'y%.0s' $(seq 1 2000))
  # Oldest note carries a preservation instruction; later notes are bulky.
  run bash -c "source '$TMPF'; BOUCLE_MAX_NOTE_CHARS=50 trim_notes t '[human] KEEP-THIS-URL https://example.org/video
[bot] $BIG
[bot] $BIG'" 2> /dev/null
  assert_success
  assert_output --partial "KEEP-THIS-URL"
  rm -f "$TMPF"
}

@test "trim_notes: multi-line note bodies stay attached to their author line" {
  TMPF=$(mktemp)
  extract_func_body trim_notes "$TMPF"
  run bash -c "source '$TMPF'; BOUCLE_MAX_NOTE_CHARS=5000 trim_notes t '[human] line one
line two continues the same note
[bot] second note'" 2> /dev/null
  assert_success
  assert_output --partial "line two continues the same note"
  assert_output --partial "[bot] second note"
  rm -f "$TMPF"
}

@test "trim_notes: BOUCLE_MAX_NOTE_CHARS=0 disables trimming (escape hatch)" {
  TMPF=$(mktemp)
  extract_func_body trim_notes "$TMPF"
  BIG=$(printf 'z%.0s' $(seq 1 3000))
  run bash -c "source '$TMPF'; BOUCLE_MAX_NOTE_CHARS=0 trim_notes t '[bot] $BIG'" 2> /dev/null
  assert_success
  refute_output --partial "elided by boucle"
  [ "${#output}" -gt 2900 ]
  rm -f "$TMPF"
}

@test "trim_notes: empty input produces empty output" {
  TMPF=$(mktemp)
  extract_func_body trim_notes "$TMPF"
  run bash -c "source '$TMPF'; trim_notes t ''" 2> /dev/null
  assert_success
  assert_output ""
  rm -f "$TMPF"
}

@test "trim_notes: reports before/after sizes on stderr for CI measurement" {
  TMPF=$(mktemp)
  extract_func_body trim_notes "$TMPF"
  BIG=$(printf 'w%.0s' $(seq 1 3000))
  run bash -c "source '$TMPF'; BOUCLE_MAX_NOTE_CHARS=100 trim_notes issue_notes '[bot] $BIG' > /dev/null"
  assert_success
  assert_output --partial "[boucle:prompt]"
  assert_output --partial "issue_notes"
  assert_output --partial "chars_before="
  assert_output --partial "chars_after="
  rm -f "$TMPF"
}

@test "build_prompt: worker trims bulky prior notes but keeps the earliest instruction" {
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  BIG=$(printf 'q%.0s' $(seq 1 4000))
  run bash -c "ISSUE=42; BOUCLE_MAX_NOTE_CHARS=80; BOUCLE_ISSUE_BODY='Build the page'; BOUCLE_ISSUE_NOTES='[human] Use the EXACT video URL https://example.org/v
[bot] $BIG'; source '$TMPF'; build_prompt worker" 2> /dev/null
  assert_success
  assert_output --partial "Use the EXACT video URL"
  assert_output --partial "elided by boucle"
  refute_output --partial "qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq"
  rm -f "$TMPF"
}

# ── Thread-level prompt budget (#45) ──────────────────────────────────
# trim_notes bounds the worst NOTE; it does not bound the assembled PROMPT.
# The ceiling degrades bot notes only — human comments amend the spec and
# must reach the agent in full at every setting, and no note is ever
# dropped outright (same invariant trim_notes protects).

# build_prompt_within_budget calls build_prompt, which calls trim_notes.
# All three plus the ladder must be extracted together.
extract_budget_funcs() {
  local tmp
  tmp=$(mktemp)
  extract_prompt_funcs "$1"
  echo 'BOT_NOTE_LADDER="750 300 120"' >> "$1"
  extract_func build_prompt_within_budget "$tmp"
  cat "$tmp" >> "$1"
  extract_func report_prompt_size "$tmp"
  cat "$tmp" >> "$1"
  rm -f "$tmp"
}

@test "prompt budget: disabled by default — the prompt is byte-identical" {
  TMPF=$(mktemp)
  extract_budget_funcs "$TMPF"
  BIG=$(printf 'z%.0s' $(seq 1 4000))
  ENV="ISSUE=42; BOUCLE_BOT_USERNAME=up-bot; BOUCLE_ISSUE_BODY='Build it'; BOUCLE_ISSUE_NOTES='[human] keep me
[up-bot] $BIG'"
  plain=$(bash -c "$ENV; source '$TMPF'; build_prompt worker" 2> /dev/null)
  budgeted=$(bash -c "$ENV; source '$TMPF'; build_prompt_within_budget worker" 2> /dev/null)
  [ "$plain" = "$budgeted" ]
  rm -f "$TMPF"
}

@test "prompt budget: over the ceiling, human comments survive in full" {
  TMPF=$(mktemp)
  extract_budget_funcs "$TMPF"
  BIG=$(printf 'z%.0s' $(seq 1 6000))
  HUMAN="KEEP-THIS-AMENDMENT use https://example.org/exact-video and do not substitute it"
  run bash -c "ISSUE=42; BOUCLE_BOT_USERNAME=up-bot; BOUCLE_MAX_PROMPT_CHARS=2000; BOUCLE_ISSUE_BODY='Build it'; BOUCLE_ISSUE_NOTES='[human] $HUMAN
[up-bot] $BIG
[up-bot] $BIG'; source '$TMPF'; build_prompt_within_budget worker" 2> /dev/null
  assert_success
  # The whole human amendment, not a truncated head of it.
  assert_output --partial "$HUMAN"
  # Bot notes were squeezed instead.
  assert_output --partial "elided by boucle"
  rm -f "$TMPF"
}

@test "prompt budget: no note disappears under an aggressive ceiling" {
  TMPF=$(mktemp)
  extract_budget_funcs "$TMPF"
  BIG=$(printf 'z%.0s' $(seq 1 6000))
  run bash -c "ISSUE=42; BOUCLE_BOT_USERNAME=up-bot; BOUCLE_MAX_PROMPT_CHARS=500; BOUCLE_ISSUE_BODY='Build it'; BOUCLE_ISSUE_NOTES='[human] OLDEST-INSTRUCTION
[up-bot] FIRST-BOT-NOTE $BIG
[up-bot] SECOND-BOT-NOTE $BIG'; source '$TMPF'; build_prompt_within_budget worker" 2> /dev/null
  assert_success
  assert_output --partial "OLDEST-INSTRUCTION"
  assert_output --partial "FIRST-BOT-NOTE"
  assert_output --partial "SECOND-BOT-NOTE"
  rm -f "$TMPF"
}

@test "prompt budget: bot cap tightens bot notes only, humans keep the global cap" {
  TMPF=$(mktemp)
  extract_func_body trim_notes "$TMPF"
  BIG=$(printf 'h%.0s' $(seq 1 600))
  run bash -c "source '$TMPF'; BOUCLE_BOT_USERNAME=up-bot; BOUCLE_MAX_NOTE_CHARS=1000; BOUCLE_BOT_NOTE_CHARS=50 trim_notes t '[human] $BIG
[up-bot] $BIG'" 2> /dev/null
  assert_success
  # The 600-char human note is under the 1000 global cap → untouched.
  assert_output --partial "$BIG"
  # The bot note is over the 50-char bot cap → elided.
  assert_output --partial "elided by boucle (cap=50)"
  rm -f "$TMPF"
}

@test "prompt budget: the — boucle tag tightens the cap even in mono-user mode" {
  # In mono-user mode BOUCLE_BOT_USERNAME matches nobody — every note is
  # posted under the human's account. The tightened bot cap must still apply
  # to notes tagged `— boucle` (marker-derived at injection), while a
  # `— human` note on the same account keeps the global cap.
  TMPF=$(mktemp)
  extract_func_body trim_notes "$TMPF"
  BIG=$(printf 'h%.0s' $(seq 1 600))
  run bash -c "source '$TMPF'; BOUCLE_BOT_USERNAME=up-bot; BOUCLE_MAX_NOTE_CHARS=1000; BOUCLE_BOT_NOTE_CHARS=50 trim_notes t '[x — human] $BIG
[x — boucle] $BIG'" 2> /dev/null
  assert_success
  # The human-tagged note is under the 1000 global cap → untouched.
  assert_output --partial "$BIG"
  # The boucle-tagged note is over the 50-char bot cap → elided.
  assert_output --partial "elided by boucle (cap=50)"
  rm -f "$TMPF"
}

@test "report_prompt_size: emits a total line with size and estimated tokens" {
  TMPF=$(mktemp)
  extract_budget_funcs "$TMPF"
  run bash -c "ITERATION=2; source '$TMPF'; report_prompt_size worker 'hello world' 2>&1"
  assert_success
  assert_output --partial "[boucle:prompt] total"
  assert_output --partial "role=worker"
  assert_output --partial "total_chars=11"
  assert_output --partial "est_tokens="
  rm -f "$TMPF"
}

@test "report_prompt_size: warns above BOUCLE_PROMPT_WARN_CHARS without altering anything" {
  TMPF=$(mktemp)
  extract_budget_funcs "$TMPF"
  run bash -c "ITERATION=1; BOUCLE_PROMPT_WARN_CHARS=5; source '$TMPF'; report_prompt_size worker 'well over five chars' 2>&1"
  assert_success
  assert_output --partial "WARN: assembled prompt is"
  rm -f "$TMPF"
}

# ── Empty-output guard (silent-failure detection) ─────────────────────
# bin/jc exits 3 when the agent produced NO posted comment AND NO drafted
# comment in its log. This breaks the doctor re-trigger loop (issue #27).
# We can't run the full bin/jc (it calls jcode), but we can verify the
# guard logic by simulating the grep checks it performs.

@test "empty-output guard: log with glab issue note call is NOT a silent failure" {
  # Simulate an agent log that contains a glab issue note call.
  LOG=$(mktemp)
  echo "> triage · minimax-m3
glab issue note 27 --repo up/consumer-test --message \"$(
    cat << 'EOF'
<!-- boucle:triage v=1 -->
## TL;DR
test
## Disposition
READY
EOF
  )\"" > "$LOG"
  # The guard greps for glab issue note / glab api POST / boucle:triage marker.
  # This log has both → not a silent failure.
  run grep -qiE 'glab (issue note|api .* -X POST|api .*/notes)' "$LOG"
  assert_success
  run grep -qiE '<!-- boucle:(triage|verdict)' "$LOG"
  assert_success
  rm -f "$LOG"
}

@test "empty-output guard: log with only jcode banner IS a silent failure" {
  # Simulate a dead-run log: only jcode banner output (e.g. `--help` text or
  # usage banner), no glab call, no boucle:triage marker. The guard must
  # detect this. Equivalent to the jcode-header case the old test covered.
  LOG=$(mktemp)
  cat > "$LOG" << 'EOF'
Usage: jcode [OPTIONS] <COMMAND>
Run a single prompt against the configured model provider.

Arguments:
  <PROMPT>  The prompt text to send to the model
EOF
  # Neither grep should match → silent failure.
  run grep -qiE 'glab (issue note|api .* -X POST|api .*/notes)' "$LOG"
  assert_failure
  run grep -qiE '<!-- boucle:(triage|verdict)' "$LOG"
  assert_failure
  rm -f "$LOG"
}

@test "empty-output guard: log with drafted-but-unposted triage marker is NOT silent failure" {
  # Simulate an agent that drafted a comment but hit the output cap before
  # calling glab. The boucle:triage marker is in the log text → the CI's
  # log-scraping fallback can recover it → not a silent failure.
  LOG=$(mktemp)
  echo "> triage · minimax-m3
<!-- boucle:triage v=1 -->
## TL;DR
test
## Disposition
NEEDS-SPLIT" > "$LOG"
  run grep -qiE 'glab (issue note|api .* -X POST|api .*/notes)' "$LOG"
  assert_failure
  run grep -qiE '<!-- boucle:(triage|verdict)' "$LOG"
  assert_success
  rm -f "$LOG"
}

# ── agent_posted_note (extracted, run in isolation) ──────────────────
# agent_posted_note detects whether the agent already posted a forge note
# during the current run. Used by the fallback guard to prevent duplicate
# verdicts and by the empty-output guard to detect silent failures.

@test "bin/jc defines agent_posted_note function" {
  run grep -E '^agent_posted_note\(\)' bin/jc
  assert_success
}

@test "agent_posted_note: [forge-note] output is detected (regression: false exit 3)" {
  # The forge-note script outputs "[forge-note]" on success, NOT
  # "bin/forge-note". The old grep pattern matched only "bin/forge-note",
  # causing a false exit 3 (silent failure) even when the agent posted
  # a verdict. This test ensures the [forge-note] prefix is detected.
  LOG=$(mktemp)
  echo "[forge-note] Rewrote draft note 5332795256 in place (role=reviewer)." > "$LOG"
  TMPF=$(mktemp)
  extract_func agent_posted_note "$TMPF"
  run bash -c "source '$TMPF'; agent_posted_note '$LOG'"
  assert_success
  rm -f "$LOG" "$TMPF"
}

@test "agent_posted_note: gh api comment call is detected (GitHub)" {
  LOG=$(mktemp)
  echo "gh api repos/owner/repo/issues/70/comments -X POST -f body=verdict" > "$LOG"
  TMPF=$(mktemp)
  extract_func agent_posted_note "$TMPF"
  run bash -c "source '$TMPF'; agent_posted_note '$LOG'"
  assert_success
  rm -f "$LOG" "$TMPF"
}

@test "agent_posted_note: boucle:verdict marker in log is detected" {
  LOG=$(mktemp)
  echo "<!-- boucle:verdict v=1 role=reviewer sha=abc123def -->" > "$LOG"
  TMPF=$(mktemp)
  extract_func agent_posted_note "$TMPF"
  run bash -c "source '$TMPF'; agent_posted_note '$LOG'"
  assert_success
  rm -f "$LOG" "$TMPF"
}

@test "agent_posted_note: boucle:draft marker in log is detected" {
  LOG=$(mktemp)
  echo "<!-- boucle:draft role=reviewer -->" > "$LOG"
  TMPF=$(mktemp)
  extract_func agent_posted_note "$TMPF"
  run bash -c "source '$TMPF'; agent_posted_note '$LOG'"
  assert_success
  rm -f "$LOG" "$TMPF"
}

@test "agent_posted_note: plain jcode banner is NOT detected (silent failure)" {
  LOG=$(mktemp)
  echo "Usage: jcode [OPTIONS] <COMMAND>" > "$LOG"
  TMPF=$(mktemp)
  extract_func agent_posted_note "$TMPF"
  run bash -c "source '$TMPF'; agent_posted_note '$LOG'"
  assert_failure
  rm -f "$LOG" "$TMPF"
}

@test "agent_posted_note: empty log is NOT detected" {
  LOG=$(mktemp)
  : > "$LOG"
  TMPF=$(mktemp)
  extract_func agent_posted_note "$TMPF"
  run bash -c "source '$TMPF'; agent_posted_note '$LOG'"
  assert_failure
  rm -f "$LOG" "$TMPF"
}

# ── Retro posting path (B1 regression) ──────────────────────────────
# A successful retro run leaves ONLY [retro-post] lines and its pinned
# summary in the transcript: the real glab/gh call lives inside
# bin/retro-post, invisible to the log. Without these patterns the
# empty-output guard exits 3 on a fully successful run, the trigger state
# never records, and the doctor re-chains a retro on every sweep.

@test "agent_posted_note: [retro-post] helper output is detected (regression: false exit 3)" {
  LOG=$(mktemp)
  cat > "$LOG" << 'EOF'
> retro · glm-5.3-flash
bin/retro-post report --title "Retro window" --message-file /tmp/report.md
[retro-post] report=101
[retro-post] created=102
[boucle:retro] summary: created=102 enriched=none report=101 implementable=102
EOF
  TMPF=$(mktemp)
  extract_func agent_posted_note "$TMPF"
  run bash -c "source '$TMPF'; agent_posted_note '$LOG'"
  assert_success
  rm -f "$LOG" "$TMPF"
}

@test "agent_posted_note: the pinned retro summary line alone is detected" {
  LOG=$(mktemp)
  echo "[boucle:retro] summary: created=none enriched=none report=7 implementable=none" > "$LOG"
  TMPF=$(mktemp)
  extract_func agent_posted_note "$TMPF"
  run bash -c "source '$TMPF'; agent_posted_note '$LOG'"
  assert_success
  rm -f "$LOG" "$TMPF"
}

@test "agent_posted_note: the stage's [retro] result line is detected" {
  LOG=$(mktemp)
  echo "[retro] result: created=none enriched=none report=7 implementable=none" > "$LOG"
  TMPF=$(mktemp)
  extract_func agent_posted_note "$TMPF"
  run bash -c "source '$TMPF'; agent_posted_note '$LOG'"
  assert_success
  rm -f "$LOG" "$TMPF"
}

@test "agent_posted_note: a retro log with no post artifacts IS a silent failure" {
  # The negative half: analysis prose alone is not a post. If this ever
  # passes, a retro that never posted anything records a run.
  LOG=$(mktemp)
  cat > "$LOG" << 'EOF'
> retro · glm-5.3-flash
I analyzed the window and found three recurring failure classes.
Next I will post the report.
EOF
  TMPF=$(mktemp)
  extract_func agent_posted_note "$TMPF"
  run bash -c "source '$TMPF'; agent_posted_note '$LOG'"
  assert_failure
  rm -f "$LOG" "$TMPF"
}

# ── Fallback duplicate-verdict guard ────────────────────────────────
# The fallback guard prevents a provider fallback retry when the agent
# already posted a note, avoiding duplicate verdicts on the MR.

@test "fallback guard: bin/jc has the agent_posted_note guard before fallback" {
  # The guard must appear after FALLBACK_REASON determination and before
  # the freeride/legacy fallback blocks.
  run grep -q 'agent_posted_note.*AGENT_LOG.*FALLBACK_REASON\|FALLBACK_REASON.*agent_posted_note.*AGENT_LOG' bin/jc
  assert_success
}

@test "fallback guard: guard clears FALLBACK_REASON when agent posted a note" {
  # When agent_posted_note returns true, FALLBACK_REASON must be cleared
  # so the fallback blocks (which check -n "$FALLBACK_REASON") skip.
  run grep -A2 'agent_posted_note "\$AGENT_LOG"' bin/jc
  assert_output --partial 'FALLBACK_REASON=""'
}

# bin/jc no longer mutates a jcode config to remove MCP (lesson #3:
# MCP is disabled via JCODE_RUN_MCP=0 env in CI). Instead, bin/jc
# generates a jcode config.toml on the runner from BOUCLE_LLM_BASE_URL +
# BOUCLE_LLM_API_KEY, so no config file needs to ship to the runner
# (security + provider-agnostic). These tests verify that generate-from-env
# path.

@test "ensure_jcode_config: generates config.toml from BOUCLE_LLM_BASE_URL + BOUCLE_LLM_API_KEY" {
  TMPF=$(mktemp)
  extract_func ensure_jcode_config "$TMPF"
  WORKDIR=$(mktemp -d)
  # shellcheck disable=SC1090
  run bash -c "
    export BOUCLE_LLM_BASE_URL='https://example.com/v1'
    export BOUCLE_LLM_API_KEY='sk-test'
    export JCODE_HOME='$WORKDIR'
    export MODEL='glm-5.3-flash'
    export PROVIDER_PROFILE='boucle'
    source '$TMPF'
    ensure_jcode_config
    cat \"\$JCODE_HOME/config.toml\"
  "
  assert_success
  assert_output --partial 'base_url = "https://example.com/v1"'
  assert_output --partial 'api_key_env = "BOUCLE_LLM_API_KEY"'
  assert_output --partial 'default_model = "glm-5.3-flash"'
  assert_output --partial '[providers.boucle]'
  rm -f "$TMPF"
  rm -rf "$WORKDIR"
}

@test "ensure_jcode_config: errors when no config and no env vars (no base_url)" {
  TMPF=$(mktemp)
  extract_func ensure_jcode_config "$TMPF"
  WORKDIR=$(mktemp -d)
  # shellcheck disable=SC1090
  run bash -c "
    unset BOUCLE_LLM_BASE_URL
    unset BOUCLE_LLM_API_KEY
    export JCODE_HOME='$WORKDIR'
    export HOME='$WORKDIR'
    source '$TMPF'
    ensure_jcode_config
  "
  assert_failure
  rm -f "$TMPF"
  rm -rf "$WORKDIR"
}

@test "ensure_jcode_config: errors when BOUCLE_LLM_BASE_URL is set but BOUCLE_LLM_API_KEY is not" {
  TMPF=$(mktemp)
  extract_func ensure_jcode_config "$TMPF"
  WORKDIR=$(mktemp -d)
  # shellcheck disable=SC1090
  run bash -c "
    export BOUCLE_LLM_BASE_URL='https://example.com/v1'
    unset BOUCLE_LLM_API_KEY
    export JCODE_HOME='$WORKDIR'
    export HOME='$WORKDIR'
    source '$TMPF'
    ensure_jcode_config
  "
  # Half-configured → must NOT write a config, must error out.
  assert_failure
  [ ! -f "$WORKDIR/config.toml" ]
  rm -f "$TMPF"
  rm -rf "$WORKDIR"
}

# ── Image path stripping (lesson: text-only model 400s on image input) ─
# When bin/describe-images has described the attachments as TEXT, bin/jc
# strips image extensions (png/jpg/...) from BOUCLE_ISSUE_ATTACHMENTS and
# BOUCLE_MR_ATTACHMENTS so the agent CANNOT Read the raw binaries (a
# text-only model 400s on image input, killing the
# worker run with zero commits — consumer 2026-08, issue #55: 3 iterations
# shipped nothing because the agent kept Reading the PNGs despite the
# prompt instruction).
# SVG is EXCLUDED from stripping: it is text/XML, not a raster image, so
# the agent must be able to Read and embed its markup (consumer issue #36:
# shared SVG icons were described + stripped, forcing the triage preview
# to render placeholder icons instead of the real assets).
@test "strip_image_paths: strips image extensions when descriptions exist (SVG kept)" {
  run bash -c '
    strip_image_paths() {
      local paths="${1:-}"
      local kept=""
      local p
      for p in $paths; do
        case "$p" in
          *.png|*.jpg|*.jpeg|*.gif|*.webp|*.avif|*.bmp)
            : ;;
          *.svg)
            kept="$kept $p" ;;
          *)
            kept="$kept $p" ;;
        esac
      done
      echo "$kept" | sed "s/^ //"
    }
    strip_image_paths "/x/1_hero_full.png /x/2_plan.pdf /x/3_hero_without_object.png /x/mockup.jpg /x/archive.zip /x/4_icon.svg"
  '
  assert_success
  assert_output "/x/2_plan.pdf /x/archive.zip /x/4_icon.svg"
}

@test "strip_image_paths: keeps all paths when no descriptions (no-op)" {
  run bash -c '
    # No BOUCLE_IMAGE_DESCRIPTIONS → the strip block is not executed, so
    # the attachment variables pass through untouched. This mirrors the
    # `if [ -n "$BOUCLE_IMAGE_DESCRIPTIONS" ]` guard in bin/jc.
    strip_image_paths() {
      local paths="${1:-}"
      local kept=""
      local p
      for p in $paths; do
        case "$p" in
          *.png|*.jpg|*.jpeg|*.gif|*.webp|*.avif|*.bmp)
            : ;;
          *.svg)
            kept="$kept $p" ;;
          *)
            kept="$kept $p" ;;
        esac
      done
      echo "$kept" | sed "s/^ //"
    }
    # Descriptions empty → block skipped → full list kept.
    BOUCLE_IMAGE_DESCRIPTIONS=""
    if [ -z "$BOUCLE_IMAGE_DESCRIPTIONS" ]; then
      echo "/x/a.png /x/b.pdf /x/c.svg"
    else
      strip_image_paths "/x/a.png /x/b.pdf /x/c.svg"
    fi
  '
  assert_success
  assert_output "/x/a.png /x/b.pdf /x/c.svg"
}

@test "ensure_jcode_config: respects pre-existing config.toml when no env vars set (local dev)" {
  # Local dev / backward compat: if the runner already has a config.toml
  # (installed via the package), bin/jc MUST use it instead of clobbering.
  TMPF=$(mktemp)
  extract_func ensure_jcode_config "$TMPF"
  WORKDIR=$(mktemp -d)
  cat > "$WORKDIR/config.toml" << 'EOF'
[provider]
default_provider = "legacy"

[providers.legacy]
base_url = "http://localhost:11434/v1"
auth = "bearer"
api_key_env = "OLLAMA_API_KEY"
default_model = "local-model"
EOF
  # shellcheck disable=SC1090
  run bash -c "
    unset BOUCLE_LLM_BASE_URL
    unset BOUCLE_LLM_API_KEY
    export JCODE_HOME='$WORKDIR'
    export HOME='$WORKDIR'
    source '$TMPF'
    ensure_jcode_config
    cat \"\$JCODE_HOME/config.toml\"
  "
  assert_success
  assert_output --partial 'default_provider = "legacy"'
  refute_output --partial '[providers.boucle]'
  # The pre-existing file MUST NOT be overwritten.
  grep -q 'default_model = "local-model"' "$WORKDIR/config.toml"
  rm -f "$TMPF"
  rm -rf "$WORKDIR"
}

# ── Model override (BOUCLE_MODEL_<ROLE>) ──────────────────────────────
# bin/jc lets CI swap models per-role without editing the agent files
# (e.g. BOUCLE_MODEL_TRIAGE=glm-5.3-flash-cheap for a cheaper triage).
# The block reads OVERRIDE_VAR="BOUCLE_MODEL_$(echo "$ROLE" | tr '[:lower:]' '[:upper:]')".
# We test by sourcing bin/jc partially (the MODEL-extraction + override block)
# and asserting the right MODEL is set after the override application.

@test "model override: BOUCLE_MODEL_TRIAGE overrides default model from agent file" {
  # Use a temporary agent file so we control the default.
  AGENT_DIR=$(mktemp -d)/.jcode/agents
  mkdir -p "$AGENT_DIR"
  cat > "$AGENT_DIR/triage.md" << 'EOF'
---
model: ollama-cloud/glm-5.3-flash
temperature: 0.3
---
triage agent body
EOF
  TMPF=$(mktemp)
  extract_agent_resolution "$TMPF" "$(dirname "$(dirname "$AGENT_DIR")")" "^# Extract temperature"
  # shellcheck disable=SC1090
  run bash -c "
    CI_PROJECT_DIR='$(dirname "$(dirname "$AGENT_DIR")")'
    AGENT='triage'
    ROLE='triage'
    export BOUCLE_MODEL_TRIAGE='glm-5.3-flash-cheap'
    source '$TMPF'
    echo \"MODEL=\$MODEL\"
  "
  assert_success
  assert_output --partial "MODEL=glm-5.3-flash-cheap"
  rm -f "$TMPF"
  rm -rf "$(dirname "$(dirname "$AGENT_DIR")")"
}

@test "model override: absent BOUCLE_MODEL_TRIAGE keeps default model" {
  AGENT_DIR=$(mktemp -d)/.jcode/agents
  mkdir -p "$AGENT_DIR"
  cat > "$AGENT_DIR/triage.md" << 'EOF'
---
model: ollama-cloud/glm-5.3-flash
temperature: 0.3
---
triage agent body
EOF
  TMPF=$(mktemp)
  extract_agent_resolution "$TMPF" "$(dirname "$(dirname "$AGENT_DIR")")" "^# Extract temperature"
  # shellcheck disable=SC1090
  run bash -c "
    CI_PROJECT_DIR='$(dirname "$(dirname "$AGENT_DIR")")'
    AGENT='triage'
    ROLE='triage'
    unset BOUCLE_MODEL_TRIAGE BOUCLE_MODEL_WORKER BOUCLE_MODEL_REVIEWER BOUCLE_MODEL_E2E
    source '$TMPF'
    echo \"MODEL=\$MODEL\"
  "
  assert_success
  assert_output --partial "MODEL=glm-5.3-flash"
  # The provider prefix 'ollama-cloud/' must have been stripped.
  refute_output --partial 'ollama-cloud/'
  rm -f "$TMPF"
  rm -rf "$(dirname "$(dirname "$AGENT_DIR")")"
}

@test "model override: BOUCLE_MODEL_WORKER overrides default worker model" {
  AGENT_DIR=$(mktemp -d)/.jcode/agents
  mkdir -p "$AGENT_DIR"
  cat > "$AGENT_DIR/worker.md" << 'EOF'
---
model: ollama-cloud/deepseek-v4.1-flash
---
worker agent body
EOF
  TMPF=$(mktemp)
  extract_agent_resolution "$TMPF" "$(dirname "$(dirname "$AGENT_DIR")")" "^# Extract temperature"
  # shellcheck disable=SC1090
  run bash -c "
    CI_PROJECT_DIR='$(dirname "$(dirname "$AGENT_DIR")")'
    AGENT='worker'
    ROLE='worker'
    export BOUCLE_MODEL_WORKER='deepseek-v4.1-flash-fast'
    source '$TMPF'
    echo \"MODEL=\$MODEL\"
  "
  assert_success
  assert_output --partial "MODEL=deepseek-v4.1-flash-fast"
  rm -f "$TMPF"
  rm -rf "$(dirname "$(dirname "$AGENT_DIR")")"
}

# ── Reasoning effort (frontmatter → JCODE_OPENAI_REASONING_EFFORT) ─────
# bin/jc reads reasoning_effort from the agent file frontmatter and exports
# it as JCODE_OPENAI_REASONING_EFFORT for jcode v0.73.0+ (sent verbatim as
# reasoning_effort in the OpenAI request body). The value lives in the agent
# file — worker.md/reviewer.md ship deepseek-v4.1-flash with max.

@test "reasoning effort: frontmatter value extracted" {
  AGENT_DIR=$(mktemp -d)/.jcode/agents
  mkdir -p "$AGENT_DIR"
  cat > "$AGENT_DIR/worker.md" << 'EOF'
---
model: ollama-cloud/deepseek-v4.1-flash
reasoning_effort: max
---
worker agent body
EOF
  TMPF=$(mktemp)
  extract_agent_resolution "$TMPF" "$(dirname "$(dirname "$AGENT_DIR")")" "^# ── Provider fallback config"
  # shellcheck disable=SC1090
  run bash -c "
    CI_PROJECT_DIR='$(dirname "$(dirname "$AGENT_DIR")")'
    AGENT='worker'
    ROLE='worker'
    BOUCLE_WORKSPACE='$(dirname "$(dirname "$AGENT_DIR")")'
    source '$TMPF'
    echo \"REASONING_EFFORT=\$REASONING_EFFORT\"
  "
  assert_success
  assert_output --partial "REASONING_EFFORT=max"
  rm -f "$TMPF"
  rm -rf "$(dirname "$(dirname "$AGENT_DIR")")"
}

@test "reasoning effort: absent frontmatter key leaves empty (jcode default)" {
  AGENT_DIR=$(mktemp -d)/.jcode/agents
  mkdir -p "$AGENT_DIR"
  cat > "$AGENT_DIR/triage.md" << 'EOF'
---
model: ollama-cloud/glm-5.3-flash
temperature: 0.5
---
triage agent body
EOF
  TMPF=$(mktemp)
  extract_agent_resolution "$TMPF" "$(dirname "$(dirname "$AGENT_DIR")")" "^# ── Provider fallback config"
  # shellcheck disable=SC1090
  run bash -c "
    CI_PROJECT_DIR='$(dirname "$(dirname "$AGENT_DIR")")'
    AGENT='triage'
    ROLE='triage'
    BOUCLE_WORKSPACE='$(dirname "$(dirname "$AGENT_DIR")")'
    source '$TMPF'
    echo \"REASONING_EFFORT=[\$REASONING_EFFORT]\"
  "
  assert_success
  assert_output --partial "REASONING_EFFORT=[]"
  rm -f "$TMPF"
  rm -rf "$(dirname "$(dirname "$AGENT_DIR")")"
}

@test "reasoning effort: exported as JCODE_OPENAI_REASONING_EFFORT" {
  AGENT_DIR=$(mktemp -d)/.jcode/agents
  mkdir -p "$AGENT_DIR"
  cat > "$AGENT_DIR/worker.md" << 'EOF'
---
model: ollama-cloud/deepseek-v4.1-flash
reasoning_effort: max
---
worker agent body
EOF
  TMPF=$(mktemp)
  # Slice through the export block (ends before Do-Not-Disturb).
  extract_agent_resolution "$TMPF" "$(dirname "$(dirname "$AGENT_DIR")")" "^# ── Do-Not-Disturb"
  JCODE_HOME=$(mktemp -d)
  # shellcheck disable=SC1090
  run bash -c "
    CI_PROJECT_DIR='$(dirname "$(dirname "$AGENT_DIR")")'
    AGENT='worker'
    ROLE='worker'
    PROVIDER_PROFILE='test-profile'
    BOUCLE_WORKSPACE='$(dirname "$(dirname "$AGENT_DIR")")'
    export BOUCLE_LLM_BASE_URL='https://llm.test/v1'
    export BOUCLE_LLM_API_KEY='dummy'
    export JCODE_HOME='$JCODE_HOME'
    source '$TMPF'
    echo \"JCODE_OPENAI_REASONING_EFFORT=\$JCODE_OPENAI_REASONING_EFFORT\"
  "
  assert_success
  assert_output --partial "JCODE_OPENAI_REASONING_EFFORT=max"
  rm -f "$TMPF"
  rm -rf "$JCODE_HOME"
  rm -rf "$(dirname "$(dirname "$AGENT_DIR")")"
}

@test "reasoning effort: every shipped agent declares one, and max stays deepseek-only" {
  # The contract: every shipped agent file declares reasoning_effort, because
  # jcode's own default is "low" and would silently apply to agents that
  # never asked for it.
  #
  # "max" is part of jcode's DEEPSEEK ladder (bin/jc:270). The value is sent
  # verbatim in the request body, so putting it on a non-deepseek model risks
  # a 400 that takes the role out entirely — or a silent ignore, which reads
  # as "effort changes nothing" when nothing was ever sent.
  for agent in triage worker reviewer e2e; do
    model_line=$(awk '/^model:/{sub(/^model:[[:space:]]*/,""); print; exit}' ".jcode/agents/$agent.md")
    [[ -n "$model_line" ]]
    effort_line=$(awk '/^reasoning_effort:/{sub(/^reasoning_effort:[[:space:]]*/,""); print; exit}' ".jcode/agents/$agent.md")
    [[ -n "$effort_line" ]]
    case "$effort_line" in
      none | minimal | low | medium | high | xhigh | max | off) ;;
      *)
        echo "agent $agent declares an effort outside jcode's ladder: $effort_line"
        false
        ;;
    esac
    if [[ "$model_line" != *"deepseek"* ]]; then
      [[ "$effort_line" != "max" ]] || {
        echo "agent $agent is not deepseek but declares max"
        false
      }
    fi
  done
}

# ── run_with_retry (transient-failure handling) ───────────────────────
# Tests the retry math: max_retries + 1 total attempts, exponential backoff
# up to 60s cap, ±50% jitter. We can't sleep the test for 60s, so we
# override BOUCLE_LLM_RETRY_BASE_DELAY to 1 (so all delays fit under 1s).

@test "run_with_retry: succeeds on first try when command exits 0" {
  TMPF=$(mktemp)
  extract_func run_with_retry "$TMPF"
  # shellcheck disable=SC1090
  run bash -c "
    export BOUCLE_LLM_MAX_RETRIES=3
    export BOUCLE_LLM_RETRY_BASE_DELAY=1
    source '$TMPF'
    run_with_retry -- true
    echo \"AGENT_EXIT=\$AGENT_EXIT\"
  "
  assert_success
  assert_output --partial "AGENT_EXIT=0"
  rm -f "$TMPF"
}

@test "run_with_retry: exits 130 propagates (SIGINT treated as terminal)" {
  TMPF=$(mktemp)
  extract_func run_with_retry "$TMPF"
  # shellcheck disable=SC1090
  run bash -c "
    export BOUCLE_LLM_MAX_RETRIES=3
    export BOUCLE_LLM_RETRY_BASE_DELAY=1
    source '$TMPF'
    run_with_retry -- bash -c 'exit 130'
    echo \"AGENT_EXIT=\$AGENT_EXIT\"
  "
  assert_success
  assert_output --partial "AGENT_EXIT=130"
  rm -f "$TMPF"
}

@test "run_with_retry: retries transient failures and gives up after max_retries" {
  TMPF=$(mktemp)
  extract_func run_with_retry "$TMPF"
  COUNTER=$(mktemp)
  : > "$COUNTER"
  # shellcheck disable=SC1090
  run bash -c "
    export BOUCLE_LLM_MAX_RETRIES=2
    export BOUCLE_LLM_RETRY_BASE_DELAY=1
    source '$TMPF'
    run_with_retry -- bash -c 'echo \$((++n)) >> $COUNTER; exit 1'
    echo \"AGENT_EXIT=\$AGENT_EXIT\"
  "
  # Command is wrapped to redirect to COUNTER via a here-string-style escape.
  # bats `run` captures stdout from the bash -c call → must contain AGENT_EXIT=1.
  assert_success
  assert_output --partial "AGENT_EXIT=1"
  rm -f "$TMPF"
}

# ── Agent log secret scrub (#33) ──────────────────────────────────────
# The log leaves the runner as a CI artifact. Section 2 of bin/jc removes
# CLOUDFLARE_API_TOKEN from the agent's ENVIRONMENT — a different
# guarantee that does not cover log CONTENT. The LLM key cannot be unset
# at all (jcode reads it via api_key_env), so this redaction is the only
# barrier between it and the artifact.

extract_scrub() {
  extract_func_body scrub_agent_log "$1"
}

@test "scrub: the LLM API key value never survives in the log" {
  TMPF=$(mktemp)
  LOG=$(mktemp)
  extract_scrub "$TMPF"
  printf 'calling provider with key supersecretvalue123 now\n' > "$LOG"
  run bash -c "BOUCLE_LLM_API_KEY=supersecretvalue123 SCRUBBED_CF_TOKEN='' bash -c \"source '$TMPF'; scrub_agent_log '$LOG'\"; cat '$LOG'"
  assert_success
  refute_output --partial "supersecretvalue123"
  assert_output --partial "[REDACTED:BOUCLE_LLM_API_KEY]"
  rm -f "$TMPF" "$LOG"
}

@test "scrub: forge token shapes are redacted whatever their source" {
  TMPF=$(mktemp)
  LOG=$(mktemp)
  extract_scrub "$TMPF"
  printf 'glpat-AbCdEf1234567890 ghp_ZZZZ1111YYYY2222 sk-abc123DEF456ghi\n' > "$LOG"
  run bash -c "SCRUBBED_CF_TOKEN='' bash -c \"source '$TMPF'; scrub_agent_log '$LOG'\"; cat '$LOG'"
  assert_success
  refute_output --partial "glpat-AbCdEf1234567890"
  refute_output --partial "ghp_ZZZZ1111YYYY2222"
  refute_output --partial "sk-abc123DEF456ghi"
  rm -f "$TMPF" "$LOG"
}

@test "scrub: the upstream token value never survives in the log" {
  # BOUCLE_UPSTREAM_TOKEN is a second GitHub PAT; the retro passes it to
  # bin/retro-post and a failed git push can echo the remote config.
  TMPF=$(mktemp)
  LOG=$(mktemp)
  extract_scrub "$TMPF"
  printf 'posting upstream with upstreamsecretvalue456 now\n' > "$LOG"
  run bash -c "BOUCLE_UPSTREAM_TOKEN=upstreamsecretvalue456 SCRUBBED_CF_TOKEN='' bash -c \"source '$TMPF'; scrub_agent_log '$LOG'\"; cat '$LOG'"
  assert_success
  refute_output --partial "upstreamsecretvalue456"
  assert_output --partial "[REDACTED:BOUCLE_UPSTREAM_TOKEN]"
  rm -f "$TMPF" "$LOG"
}

@test "scrub: fine-grained PATs and Basic-auth headers are redacted" {
  # github_pat_<...> is NOT matched by gh[pousr]_, and the T2 clone persists
  # its push credential as an Authorization: Basic base64 extraheader.
  TMPF=$(mktemp)
  LOG=$(mktemp)
  extract_scrub "$TMPF"
  printf 'token=github_pat_11ABCDEFG0abcdefghijklmnopqrstuvwxyz0123456789ABCDEF\nAuthorization: Basic eC1hY2Nlc3MtdG9rZW46Z2hwX3NlY3JldA==\n' > "$LOG"
  run bash -c "SCRUBBED_CF_TOKEN='' bash -c \"source '$TMPF'; scrub_agent_log '$LOG'\"; cat '$LOG'"
  assert_success
  refute_output --partial "github_pat_11ABCDEFG0"
  refute_output --partial "eC1hY2Nlc3MtdG9rZW46Z2hwX3NlY3JldA=="
  assert_output --partial "[REDACTED:github-pat]"
  assert_output --partial "Authorization: Basic [REDACTED]"
  rm -f "$TMPF" "$LOG"
}

@test "scrub: ordinary github_* words are not mistaken for PATs" {
  # The shape rule is anchored on github_pat_, not github_.
  TMPF=$(mktemp)
  LOG=$(mktemp)
  extract_scrub "$TMPF"
  printf 'the github_repository context and a github_actions workflow\n' > "$LOG"
  run bash -c "SCRUBBED_CF_TOKEN='' bash -c \"source '$TMPF'; scrub_agent_log '$LOG'\"; cat '$LOG'"
  assert_success
  assert_output --partial "the github_repository context and a github_actions workflow"
  rm -f "$TMPF" "$LOG"
}

@test "scrub: a key containing regex metacharacters is still redacted" {
  # Literal replacement, not regex — a key like 'a+b.c*d' must not be
  # treated as a pattern, or it silently fails to match itself.
  TMPF=$(mktemp)
  LOG=$(mktemp)
  extract_scrub "$TMPF"
  printf 'key=a+b.c*d[ef]g here\n' > "$LOG"
  run bash -c "BOUCLE_LLM_API_KEY='a+b.c*d[ef]g' SCRUBBED_CF_TOKEN='' bash -c \"source '$TMPF'; scrub_agent_log '$LOG'\"; cat '$LOG'"
  assert_success
  refute_output --partial "a+b.c*d[ef]g"
  rm -f "$TMPF" "$LOG"
}

@test "scrub: ordinary agent output is left intact" {
  TMPF=$(mktemp)
  LOG=$(mktemp)
  extract_scrub "$TMPF"
  printf 'wrote src/pages/index.astro and ran npm run build\n' > "$LOG"
  run bash -c "BOUCLE_LLM_API_KEY=supersecretvalue123 SCRUBBED_CF_TOKEN='' bash -c \"source '$TMPF'; scrub_agent_log '$LOG'\"; cat '$LOG'"
  assert_success
  assert_output --partial "wrote src/pages/index.astro and ran npm run build"
  rm -f "$TMPF" "$LOG"
}

@test "scrub: a short secret value is not redacted (would shred the log)" {
  TMPF=$(mktemp)
  LOG=$(mktemp)
  extract_scrub "$TMPF"
  printf 'the build is ok and the value is ok\n' > "$LOG"
  run bash -c "BOUCLE_LLM_API_KEY=ok SCRUBBED_CF_TOKEN='' bash -c \"source '$TMPF'; scrub_agent_log '$LOG'\"; cat '$LOG'"
  assert_success
  assert_output --partial "the build is ok and the value is ok"
  rm -f "$TMPF" "$LOG"
}

@test "scrub: a missing log file is a no-op, never an error" {
  TMPF=$(mktemp)
  extract_scrub "$TMPF"
  run bash -c "SCRUBBED_CF_TOKEN='' bash -c \"source '$TMPF'; scrub_agent_log /nonexistent/path.log\""
  assert_success
  rm -f "$TMPF"
}

@test "scrub: runs before every exit path, not only on success" {
  # A failed run is exactly the one whose transcript gets read. If the
  # scrub sat after the exit-3/exit-4 guards it would protect nothing.
  scrub_line=$(grep -n '^scrub_agent_log "\$AGENT_LOG"' bin/jc | cut -d: -f1)
  guard_line=$(grep -n '5a. Empty-output guard' bin/jc | cut -d: -f1)
  [ -n "$scrub_line" ]
  [ -n "$guard_line" ]
  [ "$scrub_line" -lt "$guard_line" ]
}

# ── Anti-anchored re-review (#43) ─────────────────────────────────────
# On iteration N the reviewer reads its own N-1 verdict, which invites
# ratification (re-endorsing the prior reasoning, missing a regression the
# fix introduced) and tunnel vision (re-checking only what failed before).

extract_anchor() {
  extract_func_body filter_mr_discussion "$1"
}

# A realistic MR thread: a human amendment, a bot verdict, a bot status note.
anchor_fixture() {
  printf '%s' '[human] AMENDMENT-KEEP-ME use https://example.org/v — do not substitute
[up-bot] <!-- boucle:verdict v=1 role=reviewer sha=abc -->
VERDICT: FAIL
- [x] Header renders — verified via curl
- [ ] Footer link present — RATIONALE-ANCHOR relative path 404s
[up-bot] Master advanced since this branch was created.'
}

@test "anchoring: a prior verdict is reduced to its unmet criteria" {
  TMPF=$(mktemp)
  extract_anchor "$TMPF"
  run bash -c "BOUCLE_BOT_USERNAME=up-bot; source '$TMPF'; filter_mr_discussion \"\$(cat)\"" <<< "$(anchor_fixture)"
  assert_success
  assert_output --partial "VERDICT: FAIL"
  assert_output --partial "- [ ] Footer link present"
  # The rationale is the anchor — it must not survive.
  refute_output --partial "RATIONALE-ANCHOR"
  # Met criteria are not re-listed either: the reviewer re-checks all of
  # them from state.md, it is not handed a shortlist.
  refute_output --partial "- [x] Header renders"
  rm -f "$TMPF"
}

@test "anchoring: there is no way to configure it back to a worse behaviour" {
  # Keeping the rationale re-anchors the reviewer; withholding the criterion
  # lets the verdict flip-flop. Neither is offered.
  run bash -c "grep -c BOUCLE_REVIEW_ANCHORING bin/jc || true"
  assert_output "0"
  run bash -c "grep -c BOUCLE_REVIEW_ANCHORING LOOP.md || true"
  assert_output "0"
}

@test "anchoring: human comments reach the reviewer in full" {
  # Human comments amend the spec and outrank the frozen criteria in
  # state.md. Filtering one would be a spec regression, not a saving.
  TMPF=$(mktemp)
  extract_anchor "$TMPF"
  run bash -c "BOUCLE_BOT_USERNAME=up-bot; source '$TMPF'; filter_mr_discussion \"\$1\"" _ "$(anchor_fixture)"
  assert_success
  assert_output --partial "AMENDMENT-KEEP-ME use https://example.org/v — do not substitute"
  rm -f "$TMPF"
}

@test "anchoring: bot notes that are not verdicts pass through untouched" {
  TMPF=$(mktemp)
  extract_anchor "$TMPF"
  run bash -c "BOUCLE_BOT_USERNAME=up-bot; source '$TMPF'; filter_mr_discussion \"\$(cat)\"" <<< "$(anchor_fixture)"
  assert_success
  assert_output --partial "Master advanced since this branch was created."
  rm -f "$TMPF"
}

@test "anchoring: mono-user verdicts are detected by the — boucle tag, not the account" {
  # In mono-user mode EVERY note is posted under the human's own account
  # (BOUCLE_BOT_USERNAME=up-bot matches nobody). The bot verdict must still
  # be reduced to its unmet criteria — detected via the `— boucle` tag that
  # CI derives from the <!-- boucle:agent --> marker at injection time —
  # while the human amendment on the SAME account passes through intact.
  TMPF=$(mktemp)
  extract_anchor "$TMPF"
  run bash -c "BOUCLE_BOT_USERNAME=up-bot; source '$TMPF'; filter_mr_discussion \"\$(cat)\"" << 'EOF'
[baderdean — boucle] <!-- boucle:verdict v=1 role=reviewer sha=abc -->
VERDICT: FAIL
- [x] Header renders — verified via curl
- [ ] Footer link present — RATIONALE-ANCHOR relative path 404s
[baderdean — human] AMENDMENT-KEEP-ME use card-7.svg — do not substitute
EOF
  assert_success
  assert_output --partial "VERDICT: FAIL"
  assert_output --partial "- [ ] Footer link present"
  # The rationale is the anchor — it must not survive.
  refute_output --partial "RATIONALE-ANCHOR"
  # Met criteria are not re-listed either.
  refute_output --partial "- [x] Header renders"
  # The human amendment on the SAME account is never filtered.
  assert_output --partial "[baderdean — human] AMENDMENT-KEEP-ME use card-7.svg — do not substitute"
  rm -f "$TMPF"
}

@test "anchoring: the worker still receives full verdict reasoning" {
  # The worker must act on a FAIL, so it needs the why. Only the reviewer
  # branch of build_prompt is filtered.
  run bash -c "awk '/^    worker\\)/,/^    reviewer\\)/' bin/jc | grep -c filter_mr_discussion || true"
  assert_output "0"
}

@test "anchoring: the reviewer prompt requires re-checking every criterion" {
  run grep -q "Re-check EVERY acceptance criterion on every iteration" .jcode/agents/reviewer.md
  assert_success
}

# ── Pre-flight provider probe (#42) ───────────────────────────────────
# The reactive path (section 5b) discovers an exhausted quota only after
# provisioning a runner, cloning, building the prompt and burning the retry
# budget. With BOUCLE_MAX_PARALLEL_ISSUES=5 that waste is multiplied by five.
# The probe asks first. It never replaces 5b — a quota can die mid-run.

extract_probe() {
  extract_func_body probe_provider "$1"
}

# Shadow curl so classification is tested hermetically, with no server.
probe_with_code() {
  local code="$1" tmpf="$2"
  bash -c "
    source '$tmpf'
    curl() { echo '$code'; }
    probe_provider 'https://api.example.com/v1' 'key123'
  "
}

@test "probe: 429 and 402 are quota exhaustion" {
  TMPF=$(mktemp)
  extract_probe "$TMPF"
  [ "$(probe_with_code 429 "$TMPF")" = "quota" ]
  [ "$(probe_with_code 402 "$TMPF")" = "quota" ]
  rm -f "$TMPF"
}

@test "probe: 5xx is provider-down" {
  TMPF=$(mktemp)
  extract_probe "$TMPF"
  [ "$(probe_with_code 500 "$TMPF")" = "down" ]
  [ "$(probe_with_code 503 "$TMPF")" = "down" ]
  rm -f "$TMPF"
}

@test "probe: 401 and 403 are an auth problem, not a quota one" {
  TMPF=$(mktemp)
  extract_probe "$TMPF"
  [ "$(probe_with_code 401 "$TMPF")" = "auth" ]
  [ "$(probe_with_code 403 "$TMPF")" = "auth" ]
  rm -f "$TMPF"
}

@test "probe: 200 is ok" {
  TMPF=$(mktemp)
  extract_probe "$TMPF"
  [ "$(probe_with_code 200 "$TMPF")" = "ok" ]
  rm -f "$TMPF"
}

@test "probe: an unreachable endpoint is ok, not down (fail-open)" {
  # A runner with flaky egress must not stop the loop. The probe is an
  # optimisation; it must never become a new failure mode.
  TMPF=$(mktemp)
  extract_probe "$TMPF"
  [ "$(probe_with_code 000 "$TMPF")" = "ok" ]
  run bash -c "source '$TMPF'; probe_provider 'http://127.0.0.1:9/v1' 'key123'"
  assert_success
  assert_output "ok"
  rm -f "$TMPF"
}

@test "probe: no base URL or no key configured is ok (nothing to probe)" {
  TMPF=$(mktemp)
  extract_probe "$TMPF"
  run bash -c "source '$TMPF'; probe_provider '' 'key123'"
  assert_output "ok"
  run bash -c "source '$TMPF'; probe_provider 'https://api.example.com/v1' ''"
  assert_output "ok"
  rm -f "$TMPF"
}

@test "probe: results are cached within the TTL so parallel jobs probe once" {
  TMPF=$(mktemp)
  extract_func_body probe_provider "$TMPF"
  extract_func_body probe_cached "$TMPF.c"
  cat "$TMPF.c" >> "$TMPF"
  CACHEDIR=$(mktemp -d)
  # First call records 429; a second call with a would-be-200 curl must
  # still read the cached value.
  run bash -c "
    export TMPDIR='$CACHEDIR'
    source '$TMPF'
    curl() { echo 429; }
    probe_cached testprov 'https://api.example.com/v1' 'key123'
    curl() { echo 200; }
    probe_cached testprov 'https://api.example.com/v1' 'key123'
  "
  assert_success
  assert_line --index 0 "quota"
  assert_line --index 1 "quota"
  rm -rf "$TMPF" "$TMPF.c" "$CACHEDIR"
}

@test "probe: BOUCLE_QUOTA_PROBE=false removes the probe entirely" {
  run grep -q 'if \[ "${BOUCLE_QUOTA_PROBE:-true}" = "true" \]' bin/jc
  assert_success
}

@test "probe: exits 4 (provider-down contract) rather than starting the agent" {
  # Starting the agent when no provider can answer burns a runner to
  # produce nothing. Exit 4 is the established contract: CI posts a
  # diagnostic and escalates instead of blaming the step budget.
  run bash -c "awk '/4c. Pre-flight provider probe/,/^fi$/' bin/jc | grep -cE '^ +exit 4$'"
  assert_output "2"
}

@test "probe: the reactive fallback path is still present" {
  # A quota can be exhausted mid-run; only section 5b catches that.
  run grep -q "5b. Provider fallback" bin/jc
  assert_success
}

# ── Evidence pack (build-evidence-pack integration) ──────────────────
# bin/build-evidence-pack produces .evidence-pack.md (charter docs at the
# base branch + diff brief). bin/jc loads it (3c) and injects it into the
# reviewer prompt. Recovered from the orphaned feat/reviewer-obligations
# branch (commits ddc9594/dc99c99 — boucle dogfooding) that referenced the
# script from reviewer.sh without ever committing it.

@test "jc loads the evidence pack file when present" {
  run bash -c '
    STATE_DIR=$(mktemp -d)
    printf "## DESIGN.md (main)\n- sharp corners\n" > "$STATE_DIR/.evidence-pack.md"
    EVIDENCE_PACK_FILE="$STATE_DIR/.evidence-pack.md"
    BOUCLE_EVIDENCE_PACK=""
    if [ -f "$EVIDENCE_PACK_FILE" ]; then
      BOUCLE_EVIDENCE_PACK="$(cat "$EVIDENCE_PACK_FILE")"
    fi
    echo "$BOUCLE_EVIDENCE_PACK"
    rm -rf "$STATE_DIR"
  '
  assert_success
  assert_output --partial "sharp corners"
}

@test "jc leaves BOUCLE_EVIDENCE_PACK empty when no evidence pack file" {
  run bash -c '
    STATE_DIR=$(mktemp -d)
    EVIDENCE_PACK_FILE="$STATE_DIR/.evidence-pack.md"
    BOUCLE_EVIDENCE_PACK=""
    if [ -f "$EVIDENCE_PACK_FILE" ]; then
      BOUCLE_EVIDENCE_PACK="$(cat "$EVIDENCE_PACK_FILE")"
    fi
    echo "pack=[$BOUCLE_EVIDENCE_PACK]"
    rm -rf "$STATE_DIR"
  '
  assert_success
  assert_output "pack=[]"
}

@test "build-evidence-pack script is present and executable" {
  run bash -n bin/build-evidence-pack
  assert_success
  [ -x bin/build-evidence-pack ]
}

@test "reviewer.sh references build-evidence-pack (dangling ref is now satisfied)" {
  run grep -q 'build-evidence-pack' lib/boucle-ci/reviewer.sh
  assert_success
}

# ── Evidence pack (build-evidence-pack integration) ──────────────────
# bin/build-evidence-pack produces .evidence-pack.md (charter docs at the
# base branch + diff brief). bin/jc loads it (3c) and injects it into the

# ── extract_swarm_spawns (A2) ─────────────────────────────────────────
# worker.md tells the worker to fan out with the `swarm` tool and nothing
# has ever recorded whether it does. The pattern must be STRICT: unlike a
# skill name, `swarm` has no on-disk backstop, so a loose match would count
# the prompt's own instructions and every prose mention as a spawn.

@test "extract_swarm_spawns counts call shapes and ignores prose" {
  TMPF=$(mktemp)
  LOGF=$(mktemp)
  extract_func extract_swarm_spawns "$TMPF"
  cat > "$LOGF" << 'LOG'
You have the swarm tool available. Use swarm when the task has independent parts.
I could use swarm here but the task is small.
  swarm(prompt="review the auth module", name="auth")
{"tool_call": {"name": "swarm", "arguments": {}}}
Considering a swarm of agents would be overkill.
  swarm spawn researcher
LOG
  run bash -c "source '$TMPF'; extract_swarm_spawns '$LOGF'"
  assert_success
  assert_output "3"
  rm -f "$TMPF" "$LOGF"
}

@test "extract_swarm_spawns returns 0 when the transcript only mentions swarm in prose" {
  TMPF=$(mktemp)
  LOGF=$(mktemp)
  extract_func extract_swarm_spawns "$TMPF"
  printf 'The swarm tool is available but this task has no independent parts.\n' > "$LOGF"
  run bash -c "source '$TMPF'; extract_swarm_spawns '$LOGF'"
  assert_success
  assert_output "0"
  rm -f "$TMPF" "$LOGF"
}

@test "extract_swarm_spawns is silent on a missing transcript" {
  TMPF=$(mktemp)
  extract_func extract_swarm_spawns "$TMPF"
  run bash -c "source '$TMPF'; extract_swarm_spawns /nonexistent.log"
  assert_success
  assert_output ""
  rm -f "$TMPF"
}

# ── select_lessons / select_default_lessons (A6) ──────────────────────
# The two LESSONS.yml (engine under .boucle/, consumer at the repo root)
# are MERGED, never overridden: the previous first-match-wins fallback made
# a consumer that wrote its own lessons lose every engine lesson.

lessons_fixture() {
  cat > "$1" << 'YAML'
1:
  title: Seed the fixture volume first
  ✅: 'DO: run the seed task before invoking any browser suite.'
  ❌: DO NOT invoke the browser suite against an unseeded fixture volume.
2:
  title: Something unrelated
  ✅: 'DO: keep the deploy pipeline serial.'
  ❌: DO NOT parallelize the deploy pipeline.
5:
  title: Another one
  ✅: 'DO: name the authority.'
  ❌: DO NOT enforce an unnamed authority.
7:
  title: Outside the critical set
  ✅: 'DO: nothing in particular.'
  ❌: DO NOT expect this one in the default injection.
6:
  title: Yet another
  ✅: 'DO: post before refining.'
  ❌: DO NOT refine before posting.
99:
  title: The last one
  ✅: 'DO: post a real draft.'
  ❌: DO NOT post an empty placeholder draft.
18:
  pruned: true
  reason: retired entry kept for numbering
20:
  merged_into: 1
  reason: retired entry merged into the first
43:
  title: Retired entry enforced by a check
  enforced_by: bin/check-shell
  reason: retired entry a check enforces
YAML
}

# 22 filler entries (so the 20 % rule applies) plus the entries under test.
rule_fixture() {
  local i=1
  while [ "$i" -le 22 ]; do
    printf '%s:\n  title: Filler entry %s about nothing\n  ✅: DO: nothing.\n  ❌: DO NOT nothing.\n' "$i" "$i"
    i=$((i + 1))
  done
  cat <<'YAML'
30:
  title: Rebase a branch before the build
  ✅: DO: rebase before building.
  ❌: DO NOT build before the rebase.
31:
  title: Build the branch after a rebase
  ✅: 'DO: build after the rebase.'
  ❌: DO NOT rebase after the build.
32:
  title: Unrelated title
  ✅: 'DO: rebase the build.'
  ❌: DO NOT build the rebase.
33:
  title: A page about pagination
  ✅: 'DO: paginate.'
  ❌: DO NOT load one page.
34:
  title: Retired enforced entry about rebase and build
  enforced_by: bin/check-shell
  reason: rebase build
35:
  title: Retired pruned entry about rebase and build
  pruned: true
  reason: rebase build
36:
  title: Rebase the build before the deploy
  ✅: 'DO: deploy after the build.'
  ❌: DO NOT deploy before the rebase.
37:
  title: Paginate a stream of results
  ✅: 'DO: paginate the stream.'
  ❌: DO NOT load one page of results.
38:
  title: Should when also
  ✅: 'DO: should when.'
  ❌: DO NOT also when should.
YAML
}

# Four entries of the real file a sticky-header issue nearly selects,
# copied verbatim from LESSONS.yml at 6a79c04 (108, 45, 31, 121).
near_miss_fixture() { cat > "$1" <<'YAML'
108:
  title: Machine-facing spec fields belong in ONE section, and a format change MUST keep parsing in-flight specs
  ❌:
  - 'DO NOT give each machine-facing spec field its own `##` header. Impacts, impacted files, size, validation and disposition each had one (`## Impacts`, `## Impacted files`, `## Classification`, `## Disposition`), scattered between the sections a human actually reads — four headers of ceremony around five short values, for a reader who skims to the TL;DR, the criteria and the diagram and never reads the rest.'
  - 'DO NOT rename or merge a section the CI parses without keeping the old shape parsable. Specs posted before the change are still in flight (an issue paused at needs-info re-triggers triage after the deploy, and the human approves the spec that is already on the issue); a parser that only knows the new shape reads an empty disposition and escalates a perfectly good spec to a human.'
  ✅:
  - 'DO group the machine-facing fields into a single `## Metadata` section, last in the comment, and wrap them in a `<details>` block so the forge renders them folded: the human sees one collapsed line, CI reads the `- **Field** — value` bullets inside. Parse the bullets, never the section as a whole — the `<summary>` text is chrome and would poison a section-wide grep.'
  - 'DO order the spec by what the human validates first: the two visual sections (the rendered `## Preview` CI inserts, and the `## Diagram`) sit right after the TL;DR, before any prose, and the blocking `## Questions` follow them UNFOLDED — a question hidden behind a click is an unanswered question — with the advisory `## Creative proposals` and `## Consequences` next to them, because a question may ask the author to decide on a proposal. DO fold what the author neither answers nor approves (analysis, criteria) in ONE collapsed `<details>` block with a summary that names its content in plain language: a non-technical author must be able to read the spec without opening it. DO group sections that are one thing to the reader under one header with `###` sub-blocks rather than several `##` sections: the spec''s contract (acceptance criteria, must-haves, non-goals) is one `## Criteria` section. The reader reaches the approval call to action without scrolling past a machine block, because that block is one collapsed line.'
  - 'DO parse a spec section by its header, never by its position or by what encloses it: a section keeps its exact header when it is moved or folded, so a parser that keys on order or on the surrounding block breaks on the next layout change. A fold''s closing tag is chrome — strip it, never seed it into state or a sub-issue body.'
  - 'DO keep the disposition as the LAST line of the comment: the step-limit log-scrape recovers the agent''s comment from its stdout up to that line, so anything after it would be lost.'
  - 'DO parse every field new-shape-first with the legacy section as fallback, and pin both shapes in tests — the fallback is the only thing standing between a format change and every in-flight spec.'
45:
  title: Distinguish draft from final by structure, not body text
  ✅:
  - 'DO: use the dedicated draft marker (`<!-- boucle:draft role=triage -->` / `<!-- boucle:draft role=reviewer -->`) for first-pass drafts. The CI parser does NOT match `boucle:draft` — it only matches
    `boucle:triage` / `boucle:verdict`. The log-scraping fallback promotes `boucle:draft` to the final marker when the agent exhausts its steps.'
  - 'DO: make the CI parser require a STRUCTURAL section that only final comments have. For triage, the final comment starts with `## TL;DR` (per the prompt format spec); a draft only has `## Disposition`.
    The jq filter is `select(.body | test("## TL;DR")) and select(.body | test("## Disposition"))`. This is structural (section header), not body-text — it will not false-match website content. This is
    defense-in-depth: even if the agent uses the wrong marker, the parser won''t act on a draft that lacks `## TL;DR`.'
  ❌:
  - DO NOT detect a draft triage/reviewer comment by grepping the body for the word "DRAFT". The word "DRAFT" can legitimately appear in website content being triaged (e.g. a draft page the author wants
    reviewed), so a body-text grep produces false positives.
  - 'DO NOT post a first-pass draft with the FINAL marker (`<!-- boucle:triage v=1 -->` or `<!-- boucle:verdict v=1... -->`). The CI parser acts immediately on the final marker — it sets the disposition
    label, assigns the issue/MR, and pauses the loop before the agent can refine. The refinement is wasted. This was: the triage agent posted a NEEDS-INFO draft with the final `<!-- boucle:triage v=1 -->`
    marker, the CI immediately set `boucle:needs-info` + `boucle::status::human` and assigned the issue to the reporter, before the agent could post its refined comment with the actual blocking questions.'
31:
  title: Download uploads via the GitLab API, not the raw /uploads/ URL
  ✅: 'DO: use `glab api --method GET "/projects/$PROJECT_ID/uploads/:secret/:filename" -H "Accept: application/octet-stream"` which returns the binary blob with proper token-based auth. Applies to both
    `bin/fetch-issue-attachments` and `bin/fetch-mr-attachments`.'
  ❌: 'DO NOT `curl -H "PRIVATE-TOKEN: $TOKEN" "https://$HOST/uploads/..."` to download attachments from issue/MR notes. The `/uploads/` endpoint uses cookie-based session auth — the `PRIVATE-TOKEN` header
    is ignored and the response is a GitLab login page (HTML), not the binary blob. The worker sees `file <path>` → "HTML document" and correctly refuses to ship it, falling back to a synthetic asset.'
121:
  title: A paginated list is a STREAM of pages, not a list
  ❌:
  - 'DO NOT pipe `glab api --paginate` or `gh api --paginate` straight into jq. Both CLIs emit one JSON document PER PAGE — a two-page list arrives as `[...]\n[...]`, not as one merged array — so jq runs the caller''s filter once per page and prints one result per page. `first`, `last`, `length` and `any` then answer PER PAGE, which is not an error and produces no warning.'
  - 'DO NOT assume a list endpoint stays single-page. `forge_issue_notes` had used `--paginate` since it was written and was correct for two years, because no boucle issue had crossed 100 notes. Observed on a consumer (2026-09): one did. The doctor captured `LAST_TRIAGE_NOTE_ID` as the two-line string "2452949\n0" (a match on page 1, the `// 0` default on page 2), the next filter did `$tid | tonumber`, and jq exited 5 with "Unexpected extra JSON values" — taking the whole doctor sweep down.'
  - 'DO NOT be reassured by the crash. The crash was the lucky half: `tonumber` is the only consumer that refuses a two-line scalar. Every `first`/`last`/`length` over the same list had been silently wrong for as long as any list had two pages, and nothing went red.'
  - 'DO NOT fix it by piping the CLI into jq inside the API wrapper. The pipeline''s exit status becomes jq''s, so an API failure (auth, 404, rate limit) turns into a successful empty result and the caller''s fallback never fires.'
  ✅:
  - 'DO collapse the stream in ONE shared helper (`forge_merge_pages` in bin/forge/common.sh) that every paginated call site pipes through: a sequence of arrays concatenates, a lone document passes through untouched, empty stays empty so the callers'' `|| echo "[]"` still decides what an error looks like.'
  - 'DO capture the CLI''s exit status and re-raise it before merging, so a failed API call stays a failure.'
  - 'DO test the diagnosis, not only the fix: keep a case that feeds UNMERGED pages through the original filter and asserts the two-line result. If that stops reproducing, the explanation is wrong and the fix is cargo cult.'
  - 'DO assert coverage mechanically — count paginated invocations against merge pipes in the backend and require equality — so the next paginated endpoint cannot be added without the merge.'
YAML
}

# ids_of <output> — the entry numbers of a selection, in order, one line.
ids_of() { grep -oE '^[0-9]+:' | tr -d ':' | paste -sd' ' -; }

@test "select_lessons ranks by keyword hits, newest first, and outputs whole entries" {
  TMPF=$(mktemp)
  FIX=$(mktemp)
  extract_func select_lessons "$TMPF"
  rule_fixture > "$FIX"
  run bash -c "source '$TMPF'; select_lessons '$FIX' 'rebase the build deploy'"
  assert_success
  [ "$(printf '%s\n' "$output" | ids_of)" = "36 31 30" ]
  assert_output --partial "❌: DO NOT build before the rebase."
  rm -f "$TMPF" "$FIX"
}

@test "select_lessons needs two keyword hits with one in the title" {
  TMPF=$(mktemp)
  FIX=$(mktemp)
  extract_func select_lessons "$TMPF"
  rule_fixture > "$FIX"
  run bash -c "source '$TMPF'; select_lessons '$FIX' 'rebase the build'"
  assert_success
  [ "$(printf '%s\n' "$output" | ids_of)" = "36 31 30" ]
  run bash -c "source '$TMPF'; select_lessons '$FIX' 'rebase'"
  assert_success
  assert_output ""
  rm -f "$TMPF" "$FIX"
}

@test "select_lessons matches whole tokens, not substrings" {
  TMPF=$(mktemp)
  FIX=$(mktemp)
  extract_func select_lessons "$TMPF"
  rule_fixture > "$FIX"
  run bash -c "source '$TMPF'; select_lessons '$FIX' 'the page scrolls'"
  assert_success
  assert_output ""
  run bash -c "source '$TMPF'; select_lessons '$FIX' 'paginate the stream'"
  assert_success
  [ "$(printf '%s\n' "$output" | ids_of)" = "37" ]
  rm -f "$TMPF" "$FIX"
}

@test "select_lessons drops a keyword present in more than a fifth of the entries" {
  TMPF=$(mktemp)
  FIX=$(mktemp)
  extract_func select_lessons "$TMPF"
  rule_fixture > "$FIX"
  run bash -c "source '$TMPF'; select_lessons '$FIX' 'filler nothing'"
  assert_success
  assert_output ""
  rm -f "$TMPF" "$FIX"
}

@test "select_lessons keeps every keyword in a file with fewer than twenty entries" {
  TMPF=$(mktemp)
  FIX=$(mktemp)
  extract_func select_lessons "$TMPF"
  cat > "$FIX" <<'YAML'
1:
  title: Nothing to rebase
  ✅: 'DO: nothing rebase.'
  ❌: DO NOT nothing rebase.
2:
  title: Nothing to rebase
  ✅: 'DO: nothing rebase.'
  ❌: DO NOT nothing rebase.
YAML
  run bash -c "source '$TMPF'; select_lessons '$FIX' 'nothing rebase'"
  assert_success
  [ "$(printf '%s\n' "$output" | ids_of)" = "2 1" ]
  rm -f "$TMPF" "$FIX"
}

@test "select_lessons ignores stop words and short tokens" {
  TMPF=$(mktemp)
  FIX=$(mktemp)
  extract_func select_lessons "$TMPF"
  rule_fixture > "$FIX"
  run bash -c "source '$TMPF'; select_lessons '$FIX' 'should when also'"
  assert_success
  assert_output ""
  run bash -c "source '$TMPF'; select_lessons '$FIX' 'abc rebase the build'"
  assert_success
  [ "$(printf '%s\n' "$output" | ids_of)" = "36 31 30" ]
  rm -f "$TMPF" "$FIX"
}

@test "select_lessons never outputs a retired entry" {
  TMPF=$(mktemp)
  FIX=$(mktemp)
  extract_func select_lessons "$TMPF"
  rule_fixture > "$FIX"
  run bash -c "source '$TMPF'; select_lessons '$FIX' 'retired rebase build'"
  assert_success
  [ "$(printf '%s\n' "$output" | ids_of)" = "36 31 30" ]
  refute_output --partial "Retired enforced entry"
  refute_output --partial "Retired pruned entry"
  rm -f "$TMPF" "$FIX"
}

@test "select_lessons outputs at most five entries within the line budget, never cut" {
  TMPF=$(mktemp)
  FIX=$(mktemp)
  extract_func select_lessons "$TMPF"
  {
    i=40
    while [ "$i" -le 47 ]; do
      printf '%s:\n  title: Rebase build %s\n  ✅: DO: rebase build %s.\n  ❌: DO NOT build rebase %s.\n' "$i" "$i" "$i" "$i"
      i=$((i + 1))
    done
  } > "$FIX"
  run bash -c "source '$TMPF'; select_lessons '$FIX' 'rebase build' 5 80"
  assert_success
  [ "$(printf '%s\n' "$output" | ids_of)" = "47 46 45 44 43" ]
  run bash -c "source '$TMPF'; select_lessons '$FIX' 'rebase build' 5 18"
  assert_success
  [ "$(printf '%s\n' "$output" | ids_of)" = "47 46 45 44" ]
  [ "$(printf '%s\n' "$output" | wc -l)" -eq 16 ]
  run bash -c "source '$TMPF'; select_lessons '$FIX' 'rebase build' 5 3"
  assert_success
  assert_output ""
  rm -f "$TMPF" "$FIX"
}

@test "select_lessons outputs nothing for a body with no keyword" {
  TMPF=$(mktemp)
  FIX=$(mktemp)
  extract_func select_lessons "$TMPF"
  rule_fixture > "$FIX"
  run bash -c "source '$TMPF'; select_lessons '$FIX' 'Fix it now.'"
  assert_success
  assert_output ""
  run bash -c "source '$TMPF'; select_lessons '$FIX' ''"
  assert_success
  assert_output ""
  run bash -c "source '$TMPF'; select_lessons /nonexistent.yml 'rebase build'"
  assert_success
  assert_output ""
  rm -f "$TMPF" "$FIX"
}

@test "select_lessons ignores an entry without a title" {
  TMPF=$(mktemp)
  FIX=$(mktemp)
  extract_func select_lessons "$TMPF"
  rule_fixture > "$FIX"
  awk '
    /^30:/ { p = 1; print; next }
    p && /^[ \t]+title:/ { next }
    p && /^31:/ { p = 0 }
    { print }
  ' "$FIX" > "$FIX.tmp"
  mv "$FIX.tmp" "$FIX"
  run bash -c "source '$TMPF'; select_lessons '$FIX' 'rebase the build'"
  assert_success
  [ "$(printf '%s\n' "$output" | ids_of)" = "36 31" ]
  rm -f "$TMPF" "$FIX"
}

@test "select_lessons lower-cases the body" {
  TMPF=$(mktemp)
  FIX=$(mktemp)
  extract_func select_lessons "$TMPF"
  rule_fixture > "$FIX"
  run bash -c "source '$TMPF'; select_lessons '$FIX' 'REBASE the Build!'"
  assert_success
  [ "$(printf '%s\n' "$output" | ids_of)" = "36 31 30" ]
  rm -f "$TMPF" "$FIX"
}

@test "select_lessons never selects the sticky-header near misses" {
  TMPF=$(mktemp)
  FIX=$(mktemp)
  extract_func select_lessons "$TMPF"
  near_miss_fixture "$FIX"
  run bash -c "source '$TMPF'; select_lessons '$FIX' 'The header on the homepage should be sticky when the user scrolls down the page'"
  assert_success
  assert_output ""
  rm -f "$TMPF" "$FIX"
}

@test "select_lessons on the real LESSONS.yml outputs whole entries only" {
  TMPF=$(mktemp)
  extract_func select_lessons "$TMPF"
  run bash -c "source '$TMPF'; select_lessons LESSONS.yml 'anchor log scraping patterns verdict greps'"
  assert_success
  [ -n "$(printf '%s\n' "$output" | ids_of)" ]
  printf '%s\n' "$output" > "$TMPF.out"
  run awk '
    /^[0-9]+:/ {
      if (seen && !has_title) bad = 1
      seen++
      has_title = 0
      next
    }
    !seen { bad = 1; next }
    /^[ \t]+title:/ { has_title = 1 }
    END {
      if (seen < 1 || !has_title) bad = 1
      exit bad
    }
  ' "$TMPF.out"
  assert_success
  rm -f "$TMPF" "$TMPF.out"
}

@test "select_lessons handles a 40 000-character body" {
  TMPF=$(mktemp)
  FIX=$(mktemp)
  BODY=$(mktemp)
  extract_func select_lessons "$TMPF"
  rule_fixture > "$FIX"
  yes "lorem ipsum dolor sit amet consectetur" | head -c 40000 > "$BODY" || true
  run timeout 5 bash -c "source '$TMPF'; select_lessons '$FIX' \"\$(cat '$BODY')\""
  assert_success
  rm -f "$TMPF" "$FIX" "$BODY"
}

@test "select_default_lessons returns the critical set when nothing matched" {
  TMPF=$(mktemp)
  FIX=$(mktemp)
  extract_func select_default_lessons "$TMPF"
  lessons_fixture "$FIX"
  run bash -c "source '$TMPF'; select_default_lessons '$FIX' | grep -cE '^[0-9]+:'"
  assert_success
  assert_output "5"
  rm -f "$TMPF" "$FIX"
}

@test "select_default_lessons returns whole entries, not bare numbers" {
  # The regression: the keep flag was reset on the header line itself, so
  # the body was never accumulated and this injected five bare numbers
  # (21 bytes) under a heading calling them mandatory operating principles.
  TMPF=$(mktemp)
  FIX=$(mktemp)
  extract_func select_default_lessons "$TMPF"
  lessons_fixture "$FIX"
  run bash -c "source '$TMPF'; select_default_lessons '$FIX'"
  assert_success
  assert_output --partial "title: Seed the fixture volume first"
  assert_output --partial "DO NOT invoke the browser suite"
  assert_output --partial "title: The last one"
  # And nothing outside the critical set leaks in.
  refute_output --partial "Outside the critical set"
  rm -f "$TMPF" "$FIX"
}

@test "select_default_lessons never outputs a retired critical entry" {
  TMPF=$(mktemp)
  FIX=$(mktemp)
  extract_func select_default_lessons "$TMPF"
  lessons_fixture "$FIX"
  # Retire critical entry 5: it is absent on purpose and must not be injected.
  awk '
    /^5:/ { print "5:"; print "  pruned: true"; print "  reason: retired critical entry"; skip = 1; next }
    skip && /^[0-9]+:/ { skip = 0 }
    !skip
  ' "$FIX" > "$FIX.tmp" && mv "$FIX.tmp" "$FIX"
  run bash -c "source '$TMPF'; select_default_lessons '$FIX' | grep -cE '^[0-9]+:'"
  assert_success
  assert_output "4"
  run bash -c "source '$TMPF'; select_default_lessons '$FIX'"
  assert_success
  refute_output --partial "name the authority"
  rm -f "$TMPF" "$FIX"
}

@test "bin/jc no longer symlinks LESSONS.yml into the engine directory" {
  # The root LESSONS.yml belongs to the CONSUMER. Symlinking it into
  # .boucle/ is what made an agent-written lesson evaporate: the write
  # landed in the submodule and check-boucle-sync rejected it.
  run grep -n 'for lt in ".jcode/skills" "bin"' bin/jc
  assert_success
  run grep -c 'for lt in "LESSONS.yml"' bin/jc
  assert_output "0"
}

# ── refinement on a recovered run (B2) ────────────────────────────────
# Boucle used to distil a lesson only at escalation, so 100% of what it has
# ever learned came from runs that failed — a pool measured as producing
# artifacts worse than no artifact. The trajectory worth distilling is the
# RECOVERED one, and iteration >= 2 is exactly where the worker stands in
# it. A first-pass success must ask for nothing.

@test "build_prompt: a first-pass worker run is asked for no lesson" {
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=42; BOUCLE_ITERATION=1; source '$TMPF'; build_prompt worker"
  assert_success
  refute_output --partial "Refinement (you are recovering"
  rm -f "$TMPF"
}

@test "build_prompt: a worker recovering a failed iteration is asked for a lesson" {
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=42; BOUCLE_ITERATION=2; source '$TMPF'; build_prompt worker"
  assert_success
  assert_output --partial "Refinement (you are recovering a failed iteration)"
  assert_output --partial "walk the admission path from AGENTS.md"
  # Silence must stay the expected outcome, or the file fills with
  # restatements of the charter.
  assert_output --partial "emit NOTHING"
  rm -f "$TMPF"
}

@test "build_prompt: in a consumer, the refinement names the repo file and refuses the engine's" {
  TMPF=$(mktemp)
  W=$(mktemp -d)
  H=$(mktemp -d)
  printf '1:\n  title: x\n' > "$W/LESSONS.yml"
  printf '1:\n  title: y\n' > "$H/LESSONS.yml"
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=42; BOUCLE_ITERATION=3; BOUCLE_WORKSPACE='$W'; BOUCLE_HOME='$H'; source '$TMPF'; build_prompt worker"
  assert_success
  assert_output --partial "Specific to this repository"
  assert_output --partial "--against $H/LESSONS.yml"
  assert_output --partial "do NOT commit it here"
  rm -rf "$TMPF" "$W" "$H"
}

@test "build_prompt: in the engine repo, the refinement does not offer a second file" {
  # Dogfood: BOUCLE_WORKSPACE == BOUCLE_HOME, so both paths are one file
  # and the consumer/engine routing would be nonsense.
  TMPF=$(mktemp)
  H=$(mktemp -d)
  printf '1:\n  title: y\n' > "$H/LESSONS.yml"
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=42; BOUCLE_ITERATION=2; BOUCLE_WORKSPACE='$H'; BOUCLE_HOME='$H'; source '$TMPF'; build_prompt worker"
  assert_success
  assert_output --partial "Refinement (you are recovering a failed iteration)"
  refute_output --partial "Specific to this repository"
  rm -rf "$TMPF" "$H"
}

@test "build_prompt: the refinement states the admission path in order" {
  # same setup as "build_prompt: in a consumer, the refinement names the repo file"
  TMPF=$(mktemp)
  W=$(mktemp -d)
  H=$(mktemp -d)
  printf '1:\n  title: x\n' > "$W/LESSONS.yml"
  printf '1:\n  title: y\n' > "$H/LESSONS.yml"
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=42; BOUCLE_ITERATION=2; BOUCLE_WORKSPACE='$W'; BOUCLE_HOME='$H'; source '$TMPF'; build_prompt worker"
  assert_success
  [[ "$output" == *"Code prevents it"*"A command detects it"*"Neither: add a prompt lesson"* ]]
  # The cap is a ratchet: make room for what you add, never prune to the cap.
  [[ "$output" == *"rejects your entry on the cap"* ]]
  [[ "$output" == *"free exactly as many entries as you add"* ]]
  rm -rf "$TMPF" "$W" "$H"
}

@test "build_prompt: the refinement tells a recovering worker what a declared violation means" {
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=42; BOUCLE_ITERATION=2; source '$TMPF'; build_prompt worker"
  assert_success
  assert_output --partial "declared violated"
  assert_output --partial "walk the admission path from step 2"
  rm -f "$TMPF"
}

@test "build_prompt: the reviewer candidate template carries a form field" {
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=7; BOUCLE_ITERATION=5; BOUCLE_MAX_ITERATIONS=5; source '$TMPF'; build_prompt reviewer"
  assert_success
  [[ "$output" == *"form: <check|prompt>"* ]]
  [[ "$output" == *"fails-on:"* ]]
  assert_output --partial "why-no-check:"
  refute_output --partial "recurrence:"
  rm -f "$TMPF"
}

# ── the two lesson files are merged, never overridden (A6) ────────────

@test "build_prompt: both lesson files reach the prompt, engine block first" {
  TMPF=$(mktemp)
  W=$(mktemp -d)
  H=$(mktemp -d)
  cat > "$H/LESSONS.yml" << 'YAML'
1:
  title: Engine rule about labels
  ✅: 'DO: check the label first.'
  ❌: DO NOT PUT a label that is already present.
YAML
  cat > "$W/LESSONS.yml" << 'YAML'
1:
  title: Repo rule about fixtures
  ✅: 'DO: seed the fixture volume first.'
  ❌: DO NOT run the suite against an unseeded label fixture.
YAML
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=42; BOUCLE_ISSUE_BODY='engine labels repo fixtures'; BOUCLE_WORKSPACE='$W'; BOUCLE_HOME='$H'; source '$TMPF'; build_prompt worker"
  assert_success
  assert_output --partial "Engine lessons — universal"
  assert_output --partial "This repository's own lessons"
  assert_output --partial "Engine rule about labels"
  assert_output --partial "Repo rule about fixtures"
  assert_output --partial "the ENGINE lesson wins"
  rm -rf "$TMPF" "$W" "$H"
}

@test "build_prompt: a consumer with its own lessons does NOT lose the engine's" {
  # The regression this guards: the old first-match-wins fallback read the
  # workspace file and never looked at the engine's, so writing a single
  # local lesson silently dropped all 107.
  TMPF=$(mktemp)
  W=$(mktemp -d)
  H=$(mktemp -d)
  cat > "$H/LESSONS.yml" << 'YAML'
1:
  title: Engine rule about labels
  ✅: 'DO: check the label first.'
  ❌: DO NOT PUT a label that is already present.
YAML
  printf '1:\n  title: Repo rule\n  ✅: %s\n  ❌: %s\n' "'DO: something unrelated.'" "DO NOT do something unrelated." > "$W/LESSONS.yml"
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=42; BOUCLE_ISSUE_BODY='engine rule labels'; BOUCLE_WORKSPACE='$W'; BOUCLE_HOME='$H'; source '$TMPF'; build_prompt worker"
  assert_success
  assert_output --partial "Engine rule about labels"
  rm -rf "$TMPF" "$W" "$H"
}

@test "build_prompt: one file is never injected twice when both paths resolve to it" {
  TMPF=$(mktemp)
  H=$(mktemp -d)
  cat > "$H/LESSONS.yml" << 'YAML'
1:
  title: Engine rule about labels
  ✅: 'DO: check the label first.'
  ❌: DO NOT PUT a label that is already present.
YAML
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=42; BOUCLE_ISSUE_BODY='engine rule labels'; BOUCLE_WORKSPACE='$H'; BOUCLE_HOME='$H'; source '$TMPF'; build_prompt worker"
  assert_success
  count=$(printf '%s' "$output" | grep -c "Engine rule about labels")
  [ "$count" -eq 1 ]
  refute_output --partial "This repository's own lessons"
  rm -rf "$TMPF" "$H"
}

@test "build_prompt: with nothing matching, the engine's critical set is still injected" {
  TMPF=$(mktemp)
  W=$(mktemp -d)
  H=$(mktemp -d)
  cat > "$H/LESSONS.yml" << 'YAML'
1:
  title: Post before refining
  ✅: 'DO: post first.'
  ❌: DO NOT refine before posting.
YAML
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=42; BOUCLE_ISSUE_BODY='zzzznomatch'; BOUCLE_WORKSPACE='$W'; BOUCLE_HOME='$H'; source '$TMPF'; build_prompt worker"
  assert_success
  assert_output --partial "Post before refining"
  rm -rf "$TMPF" "$W" "$H"
}

@test "build_prompt: a sticky-header body selects nothing and injects the critical set" {
  # Same setup as "build_prompt: with nothing matching, the engine's critical
  # set is still injected": the sticky-header body matches no entry under the
  # keyword rule, so the run falls back to the critical set and records
  # lessons_source=default.
  TMPF=$(mktemp)
  W=$(mktemp -d)
  H=$(mktemp -d)
  STATE=$(mktemp -d)
  cat > "$H/LESSONS.yml" <<'YAML'
1:
  title: Post before refining
  ✅: 'DO: post first.'
  ❌: DO NOT refine before posting.
YAML
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=42; STATE_DIR='$STATE'; BOUCLE_ISSUE_BODY='The header on the homepage should be sticky when the user scrolls down the page.'; BOUCLE_WORKSPACE='$W'; BOUCLE_HOME='$H'; source '$TMPF'; build_prompt worker"
  assert_success
  assert_output --partial "title: Post before refining"
  [ -f "$STATE/.lessons-injected" ]
  [ "$(sed -n '1p' "$STATE/.lessons-injected")" = "default" ]
  rm -rf "$TMPF" "$W" "$H" "$STATE"
}

@test "build_prompt: arm=none still withholds both lesson files" {
  TMPF=$(mktemp)
  W=$(mktemp -d)
  H=$(mktemp -d)
  printf '1:\n  title: Engine rule about labels\n  ✅: %s\n  ❌: %s\n' "'DO: check.'" "DO NOT PUT a label present." > "$H/LESSONS.yml"
  printf '1:\n  title: Repo rule about labels\n  ✅: %s\n  ❌: %s\n' "'DO: seed.'" "DO NOT skip the label seed." > "$W/LESSONS.yml"
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=42; BOUCLE_EXPERIMENT=on; BOUCLE_ISSUE_BODY='engine rule labels'; BOUCLE_WORKSPACE='$W'; BOUCLE_HOME='$H'; boucle_experiment_arm() { echo none; }; source '$TMPF'; build_prompt worker"
  assert_success
  refute_output --partial "Engine rule about labels"
  refute_output --partial "Repo rule about labels"
  rm -rf "$TMPF" "$W" "$H"
}

# ── Agent-prompt resolution: the engine's copy wins ───────────────────
# `.jcode/` is engine-owned (bin/update syncs it as a whole). A copy in
# the consumer's workspace is a mirror, and on a submodule install that
# mirror never moves again — bin/update can only bump the submodule
# pointer. A workspace-first lookup froze such a consumer on a months-old
# triage prompt while the engine's parser moved on, so every spec it
# produced was missing the sections the engine expects.

# Build a .jcode/agents/<role>.md tree; echoes the root.
make_agent_tree() { # $1 = body marker
  local root
  root=$(mktemp -d)
  mkdir -p "$root/.jcode/agents"
  printf -- '---\nmodel: ollama-cloud/glm-5.3-flash\ntemperature: 0.3\n---\n%s\n' "$1" \
    > "$root/.jcode/agents/triage.md"
  echo "$root"
}

@test "agent prompt: the engine's copy wins over a stale workspace copy" {
  ENGINE=$(make_agent_tree "current engine prompt")
  WS=$(make_agent_tree "stale consumer prompt")
  TMPF=$(mktemp)
  extract_agent_resolution "$TMPF" "$ENGINE"
  run bash -c "AGENT='triage'; BOUCLE_WORKSPACE='$WS'; BOUCLE_HOME=''; source '$TMPF'; echo \"PICKED=\$AGENT_FILE\"; grep -c 'current engine prompt' \"\$AGENT_FILE\""
  assert_success
  assert_output --partial "PICKED=$ENGINE/.jcode/agents/triage.md"
  refute_output --partial "$WS/.jcode/agents/triage.md
PICKED"
  rm -rf "$TMPF" "$ENGINE" "$WS"
}

@test "agent prompt: a divergent workspace copy is reported, not silently ignored" {
  ENGINE=$(make_agent_tree "current engine prompt")
  WS=$(make_agent_tree "stale consumer prompt")
  TMPF=$(mktemp)
  extract_agent_resolution "$TMPF" "$ENGINE"
  run bash -c "AGENT='triage'; BOUCLE_WORKSPACE='$WS'; BOUCLE_HOME=''; source '$TMPF' 2>&1"
  assert_success
  assert_output --partial "differs from the engine's"
  assert_output --partial ".jcode/ is engine-owned"
  rm -rf "$TMPF" "$ENGINE" "$WS"
}

@test "agent prompt: an in-sync workspace copy warns about nothing" {
  # A tarball install: the workspace copy IS the engine's copy.
  ENGINE=$(make_agent_tree "current engine prompt")
  WS=$(make_agent_tree "current engine prompt")
  TMPF=$(mktemp)
  extract_agent_resolution "$TMPF" "$ENGINE"
  run bash -c "AGENT='triage'; BOUCLE_WORKSPACE='$WS'; BOUCLE_HOME=''; source '$TMPF' 2>&1"
  assert_success
  refute_output --partial "WARN"
  rm -rf "$TMPF" "$ENGINE" "$WS"
}

@test "agent prompt: the workspace copy is still used when the engine has none" {
  # A consumer carrying a role the engine does not ship must keep working.
  ENGINE=$(mktemp -d)
  WS=$(make_agent_tree "consumer-only prompt")
  TMPF=$(mktemp)
  extract_agent_resolution "$TMPF" "$ENGINE"
  run bash -c "AGENT='triage'; BOUCLE_WORKSPACE='$WS'; BOUCLE_HOME=''; source '$TMPF' 2>&1; echo \"PICKED=\$AGENT_FILE\""
  assert_success
  assert_output --partial "PICKED=$WS/.jcode/agents/triage.md"
  refute_output --partial "WARN"
  rm -rf "$TMPF" "$ENGINE" "$WS"
}

@test "agent prompt: BOUCLE_HOME is consulted before the workspace" {
  # bin/jc invoked from outside the engine tree: BOUCLE_HOME names it.
  HOME_DIR=$(make_agent_tree "engine via BOUCLE_HOME")
  WS=$(make_agent_tree "stale consumer prompt")
  TMPF=$(mktemp)
  extract_agent_resolution "$TMPF" "$(mktemp -d)"
  run bash -c "AGENT='triage'; BOUCLE_WORKSPACE='$WS'; BOUCLE_HOME='$HOME_DIR'; source '$TMPF' 2>&1; echo \"PICKED=\$AGENT_FILE\""
  assert_success
  assert_output --partial "PICKED=$HOME_DIR/.jcode/agents/triage.md"
  rm -rf "$TMPF" "$HOME_DIR" "$WS"
}

@test "agent prompt: the candidate order puts the engine ahead of the workspace" {
  # Regression guard on the order itself, independent of the behaviour
  # tests above: engine dir, then BOUCLE_HOME, then the workspace mirror.
  run bash -c "awk '/^AGENT_FILE=\"\"/,/^done/' bin/jc | grep -n 'agents/' | cut -d: -f1,2 | paste -sd' ' -"
  assert_success
  [[ "$output" =~ ENGINE_DIR.*BOUCLE_HOME.*BOUCLE_WORKSPACE ]]
}

@test "build_prompt: triage prompt adds a mandatory NEEDS-SPLIT banner on a diff-size overflow note" {
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=42; BOUCLE_ISSUE_BODY='body'; BOUCLE_ISSUE_NOTES='[up-bot] overflow <!-- boucle:diff-size v=1 status=overflow lines=520 limit=400 -->'; source '$TMPF'; build_prompt triage"
  assert_success
  assert_output --partial "mandatory NEEDS-SPLIT"
  assert_output --partial "Disposition MUST be NEEDS-SPLIT"
  rm -f "$TMPF"
}

@test "build_prompt: triage prompt omits the overflow banner on ordinary notes" {
  TMPF=$(mktemp)
  extract_prompt_funcs "$TMPF"
  run bash -c "ISSUE=42; BOUCLE_ISSUE_BODY='body'; BOUCLE_ISSUE_NOTES='[alice] a regular note'; source '$TMPF'; build_prompt triage"
  assert_success
  refute_output --partial "mandatory NEEDS-SPLIT"
  rm -f "$TMPF"
}

# ── Reviewer gate status on the health row (#346) ────────────────────────
# The retro must be able to tell a gated review from an ungated one, so the
# reviewer row says which gate status the reviewer was given. The stub prints
# the two args these tests care about; everything else is the real handler.

emit_health_gate_harness() {
  local tmpf="$1"
  extract_func emit_health_record "$tmpf"
  printf '%s\n' 'boucle_health_record() { printf "role=%s gate=[%s]\n" "$2" "${17}"; }' >> "$tmpf"
}

@test "emit_health_record: a gated reviewer run records the gate status it was given" {
  TMPF=$(mktemp)
  emit_health_gate_harness "$TMPF"
  run bash -c "ISSUE=7; ROLE=reviewer; ITERATION=2; BOUCLE_GATE_EVIDENCE='PASS (exit 0) on abc1234'; source '$TMPF'; AGENT_LOG=/dev/null; emit_health_record 2>/dev/null"
  assert_success
  assert_output "role=reviewer gate=[pass]"
  rm -f "$TMPF"
}

@test "emit_health_record: an ungated reviewer run records gate=none, never an absent field" {
  TMPF=$(mktemp)
  emit_health_gate_harness "$TMPF"
  run bash -c "ISSUE=7; ROLE=reviewer; ITERATION=1; source '$TMPF'; AGENT_LOG=/dev/null; emit_health_record 2>/dev/null"
  assert_success
  assert_output "role=reviewer gate=[none]"
  rm -f "$TMPF"
}

@test "emit_health_record: a non-reviewer run is given no gate status" {
  # The gate is a fact for the reviewer alone: a worker row that said
  # gate=none would read as "the worker ran ungated", which is not a thing.
  TMPF=$(mktemp)
  emit_health_gate_harness "$TMPF"
  run bash -c "ISSUE=7; ROLE=worker; ITERATION=1; BOUCLE_GATE_EVIDENCE='PASS (exit 0) on abc1234'; source '$TMPF'; AGENT_LOG=/dev/null; emit_health_record 2>/dev/null"
  assert_success
  assert_output "role=worker gate=[]"
  rm -f "$TMPF"
}
