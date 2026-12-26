#!/usr/bin/env bats
# test/diff-size.bats — mechanical diff-size limit (#345).
#
# The size limit is a deterministic oracle: after the worker pushes and
# before any deploy/MR/review, CI counts the changed lines of the branch
# (three-dot `git diff --numstat`, exclusions applied) and compares them to
# BOUCLE_MAX_DIFF_LINES. Default 0 = disabled (behaviour unchanged). On
# overflow the reviewer is NOT invoked: a machine note carries count, limit
# and per-file breakdown, the issue is routed back to triage (which splits
# the spec), and the branch commits stay intact. A human comment whose
# first line is `limit: <n>` or `limit: off` raises/lifts the limit for
# that issue.
#
# A synthetic git repo drives the real helpers and the CLI; the worker
# stage block is extracted and driven with a stubbed gate, mirroring
# test/worker-build-gate.bats.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  bats_require_minimum_version 1.5.0

  REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  FIX="$BATS_TEST_TMPDIR/repo"
  build_repo "$FIX"
  write_gate_harness
}

build_repo() {
  local dir="$1"
  git init -q -b main "$dir"
  git -C "$dir" config user.email bot@boucle.local
  git -C "$dir" config user.name up-bot
  printf '# project\n' > "$dir/README.md"
  git -C "$dir" add README.md
  git -C "$dir" commit -qm "init"
  git -C "$dir" checkout -q -b feature
}

# make_lines <path> <count> — write <count> lines to <path>.
make_lines() {
  local path="$1" count="$2" i
  mkdir -p "$(dirname "$path")"
  : > "$path"
  for ((i = 1; i <= count; i++)); do
    printf 'line %s\n' "$i" >> "$path"
  done
}

commit_all() {
  git -C "$FIX" add -A
  git -C "$FIX" commit -qm "$1"
}

# Gate harness: sources the real lib/diff-size.sh and stubs the forge/CI
# collaborators. Each stub appends a machine-readable call record to $OUT so
# tests assert observable side effects (note posted, label written, triage
# chained — never the reviewer).
write_gate_harness() {
  cat > "$BATS_TEST_TMPDIR/gate.sh" << 'EOS'
#!/usr/bin/env bash
set -uo pipefail
# shellcheck source=/dev/null
. "$DIFF_SIZE_LIB"
BOUCLE_ISSUE=42
forge_issue_notes() {
  echo "notes:$1" >> "$OUT"
  printf '%s' "$NOTES_JSON"
}
forge_issue_note() {
  echo "note:$1" >> "$OUT"
  printf '%s' "$2" > "$NOTE_OUT"
  return "${NOTE_RC:-0}"
}
set_boucle_label() {
  echo "label:$1:$2:$3" >> "$OUT"
}
chain_to_role() {
  echo "chain:$1:$2:${3:-}" >> "$OUT"
}
boucle_health_outcome() {
  echo "outcome:$1:$2:$3:$4" >> "$OUT"
}
rc=0
boucle_diff_size_gate "$BASE_REF" "$HEAD_REF" 2 > "$STDOUT_OUT" 2> "$STDERR_OUT" || rc=$?
echo "$rc" > "$RC_OUT"
EOS
}

# run_gate <workdir> <base> <head> <notes_json> [ENV=value ...]
run_gate() {
  local workdir="$1" base="$2" head="$3" notes="$4"
  shift 4
  : > "$BATS_TEST_TMPDIR/log"
  : > "$BATS_TEST_TMPDIR/note"
  : > "$BATS_TEST_TMPDIR/rc"
  : > "$BATS_TEST_TMPDIR/stdout"
  : > "$BATS_TEST_TMPDIR/stderr"
  (
    cd "$workdir" || return 1
    env \
      DIFF_SIZE_LIB="$REPO/lib/diff-size.sh" \
      NOTES_JSON="$notes" \
      BASE_REF="$base" \
      HEAD_REF="$head" \
      OUT="$BATS_TEST_TMPDIR/log" \
      NOTE_OUT="$BATS_TEST_TMPDIR/note" \
      RC_OUT="$BATS_TEST_TMPDIR/rc" \
      STDOUT_OUT="$BATS_TEST_TMPDIR/stdout" \
      STDERR_OUT="$BATS_TEST_TMPDIR/stderr" \
      "$@" bash "$BATS_TEST_TMPDIR/gate.sh"
  ) || true
}

gate_rc() { cat "$BATS_TEST_TMPDIR/rc"; }
log_file() { printf '%s' "$BATS_TEST_TMPDIR/log"; }
note_file() { printf '%s' "$BATS_TEST_TMPDIR/note"; }
stderr_file() { printf '%s' "$BATS_TEST_TMPDIR/stderr"; }

# ── Disabled / under / over (acceptance) ───────────────────────────────

@test "diff-size gate: BOUCLE_MAX_DIFF_LINES=0 is inert (no git/forge call)" {
  make_lines "$FIX/big.txt" 520
  commit_all "feat: big change"

  run_gate "$FIX" main feature '[]' BOUCLE_MAX_DIFF_LINES=0
  [ "$(gate_rc)" = "0" ]
  [ ! -s "$(log_file)" ]
  [ ! -s "$(note_file)" ]
}

@test "diff-size gate: 380 changed lines against limit 400 proceeds to review" {
  make_lines "$FIX/app.txt" 380
  commit_all "feat: under limit"

  run_gate "$FIX" main feature '[]' BOUCLE_MAX_DIFF_LINES=400
  [ "$(gate_rc)" = "0" ]
  ! grep -qE '^(note|label|chain|outcome):' "$(log_file)"
  grep -qF 'within limit' "$BATS_TEST_TMPDIR/stdout"
}

@test "diff-size gate: 520 changed lines against limit 400 blocks review and routes to triage" {
  make_lines "$FIX/big.txt" 500
  make_lines "$FIX/small.txt" 20
  commit_all "feat: oversized change"
  local head_before
  head_before=$(git -C "$FIX" rev-parse HEAD)

  run_gate "$FIX" main feature '[]' BOUCLE_MAX_DIFF_LINES=400
  [ "$(gate_rc)" = "1" ]

  # The machine note carries the count, the limit and the per-file breakdown.
  grep -qF '**520 changed lines** against a limit of **400**' "$(note_file)"
  grep -qF '`big.txt` — 500 line(s) (+500/-0)' "$(note_file)"
  grep -qF '`small.txt` — 20 line(s) (+20/-0)' "$(note_file)"
  grep -qF '<!-- boucle:diff-size v=1 status=overflow lines=520 limit=400 -->' "$(note_file)"
  # Biggest file first.
  [ "$(grep -n 'big.txt' "$(note_file)" | head -1 | cut -d: -f1)" -lt "$(grep -n 'small.txt' "$(note_file)" | head -1 | cut -d: -f1)" ]

  # Routed back to triage (empty role), never to the reviewer.
  grep -qF 'label:42:boucle:triage:boucle::status::bot' "$(log_file)"
  grep -qF 'chain:42::' "$(log_file)"
  ! grep -q 'reviewer' "$(log_file)"

  # Branch and its commits are preserved.
  [ "$(git -C "$FIX" rev-parse HEAD)" = "$head_before" ]
  run git -C "$FIX" log --oneline main..feature
  assert_output --partial "feat: oversized change"
}

@test "diff-size gate: a failed overflow note fails loudly and never reroutes silently" {
  make_lines "$FIX/big.txt" 520
  commit_all "feat: oversized change"

  run_gate "$FIX" main feature '[]' BOUCLE_MAX_DIFF_LINES=400 NOTE_RC=1
  [ "$(gate_rc)" = "2" ]
  grep -qF 'note:42' "$(log_file)"
  ! grep -qE '^(label|chain):' "$(log_file)"
  grep -qF 'NOT re-routing' "$(stderr_file)"
}

# ── Exclusions ─────────────────────────────────────────────────────────

@test "diff-size: default excludes drop lockfiles and matched basenames from the count" {
  make_lines "$FIX/package-lock.json" 200
  make_lines "$FIX/sub/dir/yarn.lock" 100
  make_lines "$FIX/src/app.js" 12
  commit_all "feat: generated + source"

  run bash -c 'cd "$1" && . "$2" && boucle_diff_size_count main feature' _ "$FIX" "$REPO/lib/diff-size.sh"
  assert_success
  assert_output "12"
}

@test "diff-size: BOUCLE_MAX_DIFF_EXCLUDE replaces the default list (none excludes nothing)" {
  make_lines "$FIX/package-lock.json" 200
  make_lines "$FIX/notes.txt" 30
  commit_all "feat: lockfile + notes"

  run env BOUCLE_MAX_DIFF_EXCLUDE='*.txt' bash -c 'cd "$1" && . "$2" && boucle_diff_size_count main feature' _ "$FIX" "$REPO/lib/diff-size.sh"
  assert_success
  assert_output "200"

  run env BOUCLE_MAX_DIFF_EXCLUDE=none bash -c 'cd "$1" && . "$2" && boucle_diff_size_count main feature' _ "$FIX" "$REPO/lib/diff-size.sh"
  assert_success
  assert_output "230"

  run env BOUCLE_MAX_DIFF_EXCLUDE=off bash -c 'cd "$1" && . "$2" && boucle_diff_size_count main feature' _ "$FIX" "$REPO/lib/diff-size.sh"
  assert_success
  assert_output "230"
}

@test "diff-size gate: a large excluded file does not trigger overflow" {
  make_lines "$FIX/package-lock.json" 1000
  make_lines "$FIX/app.js" 30
  commit_all "feat: lockfile churn + small change"

  run_gate "$FIX" main feature '[]' BOUCLE_MAX_DIFF_LINES=400
  [ "$(gate_rc)" = "0" ]
  ! grep -qE '^(note|label|chain):' "$(log_file)"
}

@test "diff-size: binary files count 0 lines" {
  dd if=/dev/zero of="$FIX/blob.bin" bs=1024 count=8 2> /dev/null
  make_lines "$FIX/app.txt" 5
  commit_all "feat: binary + text"

  run bash -c 'cd "$1" && . "$2" && boucle_diff_size_count main feature' _ "$FIX" "$REPO/lib/diff-size.sh"
  assert_success
  assert_output "5"
}

# ── Human override (limit: <n> / limit: off) ───────────────────────────

@test "diff-size: override parser reads only a non-agent note's first line, newest first" {
  local notes
  notes='[
    {"system":false,"body":"limit: 600\nexplanation"},
    {"system":false,"body":"limit: off\n\n<!-- boucle:agent -->"},
    {"system":false,"body":"please review"},
    {"system":false,"body":"limit: off"},
    {"system":false,"body":"limit: 100"}
  ]'
  run bash -c '. "$1"; boucle_diff_size_override "$2"' _ "$REPO/lib/diff-size.sh" "$notes"
  assert_success
  assert_output "600"

  # A bot note is ignored even when it starts with `limit: off`.
  notes='[
    {"system":false,"body":"limit: off\n\n<!-- boucle:agent -->"},
    {"system":false,"body":"limit: off\nbecause the split lands later"},
    {"system":false,"body":"limit: 100"}
  ]'
  run bash -c '. "$1"; boucle_diff_size_override "$2"' _ "$REPO/lib/diff-size.sh" "$notes"
  assert_success
  assert_output "off"

  # Case-insensitive, trimmed.
  notes='[{"system":false,"body":"  LIMIT:  900  \n"}]'
  run bash -c '. "$1"; boucle_diff_size_override "$2"' _ "$REPO/lib/diff-size.sh" "$notes"
  assert_success
  assert_output "900"

  # A `limit:` buried mid-comment is not an override.
  notes='[{"system":false,"body":"I could set limit: 900 in the middle"}]'
  run bash -c '. "$1"; boucle_diff_size_override "$2"; echo DONE' _ "$REPO/lib/diff-size.sh" "$notes"
  assert_success
  assert_output "DONE"
}

@test "diff-size: a per-issue override can only raise or lift an enabled global limit" {
  run env BOUCLE_MAX_DIFF_LINES=0 bash -c '. "$1"; boucle_diff_size_effective_limit "$2"' _ "$REPO/lib/diff-size.sh" '[{"system":false,"body":"limit: 9999"}]'
  assert_success
  assert_output "0"

  run env BOUCLE_MAX_DIFF_LINES=400 bash -c '. "$1"; boucle_diff_size_effective_limit "$2"' _ "$REPO/lib/diff-size.sh" '[{"system":false,"body":"limit: 600"}]'
  assert_success
  assert_output "600"

  run env BOUCLE_MAX_DIFF_LINES=400 bash -c '. "$1"; boucle_diff_size_effective_limit "$2"' _ "$REPO/lib/diff-size.sh" '[{"system":false,"body":"limit: off"}]'
  assert_success
  assert_output "0"

  run env BOUCLE_MAX_DIFF_LINES=400 bash -c '. "$1"; boucle_diff_size_effective_limit "$2"' _ "$REPO/lib/diff-size.sh" '[{"system":false,"body":"limit: 0"}]'
  assert_success
  assert_output "0"
}

@test "diff-size gate: human reply starting with 'limit: off' lifts the limit (reviewer proceeds)" {
  make_lines "$FIX/big.txt" 520
  commit_all "feat: oversized change"

  local notes='[{"system":false,"body":"limit: off\nI accept this size"},{"system":false,"body":"limit: off\n\n<!-- boucle:agent -->"}]'
  run_gate "$FIX" main feature "$notes" BOUCLE_MAX_DIFF_LINES=400
  [ "$(gate_rc)" = "0" ]
  ! grep -qE '^(note|label|chain):' "$(log_file)"
  grep -qF 'limit lifted' "$BATS_TEST_TMPDIR/stdout"
}

@test "diff-size gate: human reply 'limit: <n>' sets the per-issue cap (bot notes ignored)" {
  make_lines "$FIX/big.txt" 520
  commit_all "feat: oversized change"

  # Raised to 600 → 520 is within.
  run_gate "$FIX" main feature '[{"system":false,"body":"limit: 600"}]' BOUCLE_MAX_DIFF_LINES=400
  [ "$(gate_rc)" = "0" ]
  ! grep -qE '^(note|label|chain):' "$(log_file)"

  # Lowered to 100 → overflow.
  run_gate "$FIX" main feature '[{"system":false,"body":"limit: 100"}]' BOUCLE_MAX_DIFF_LINES=400
  [ "$(gate_rc)" = "1" ]
  grep -qF 'limit of **100**' "$(note_file)"

  # A bot note starting with `limit: off` is ignored → overflow stays.
  run_gate "$FIX" main feature '[{"system":false,"body":"limit: off\n\n<!-- boucle:agent -->"}]' BOUCLE_MAX_DIFF_LINES=400
  [ "$(gate_rc)" = "1" ]
  grep -qF 'limit of **400**' "$(note_file)"
}

# ── Live capture repos ────────────────────────────────────────────────

@test "diff-size: bin/diff-size prints the total then per-file counts, excluded paths omitted" {
  make_lines "$FIX/a.txt" 30
  make_lines "$FIX/b.txt" 10
  make_lines "$FIX/package-lock.json" 100
  commit_all "feat: two source files + lockfile"

  run bash -c 'cd "$1" && "$2" main feature' _ "$FIX" "$REPO/bin/diff-size"
  assert_success
  [ "${lines[0]}" = "total: 40" ]
  [ "${lines[1]}" = "$(printf '30\ta.txt')" ]
  [ "${lines[2]}" = "$(printf '10\tb.txt')" ]
  refute_output --partial "package-lock.json"
}

@test "diff-size: bin/diff-size rejects bad usage with exit 2 and git failures with exit 1" {
  run "$REPO/bin/diff-size"
  assert_failure 2

  run bash -c 'cd "$1" && "$2" main no-such-ref' _ "$FIX" "$REPO/bin/diff-size"
  assert_failure 1
}

# ── Worker stage wiring ───────────────────────────────────────────────

extract_worker_gate() {
  awk '
    /# ── Diff-size limit \(#345\)/ { p = 1 }
    /# ── Deploy \(gated by deploy\/review mode\)/ { exit }
    p { print }
  ' "$REPO/lib/boucle-ci/worker.sh"
}

@test "worker.sh: diff-size gate runs after push and before deploy/MR/review" {
  local worker="$REPO/lib/boucle-ci/worker.sh" push gate deploy review
  push=$(grep -nF 'git push --force origin "$BRANCH"' "$worker" | head -1 | cut -d: -f1)
  gate=$(grep -nF 'boucle_diff_size_gate "origin/$BOUCLE_DEFAULT_BRANCH" "HEAD" "$ITERATION"' "$worker" | head -1 | cut -d: -f1)
  deploy=$(grep -nF '# ── Deploy (gated by deploy/review mode)' "$worker" | head -1 | cut -d: -f1)
  review=$(grep -nF 'set_boucle_label "$BOUCLE_ISSUE" "boucle:review" "boucle::status::bot"' "$worker" | head -1 | cut -d: -f1)
  [ -n "$push" ] && [ -n "$gate" ] && [ -n "$deploy" ] && [ -n "$review" ]
  [ "$gate" -gt "$push" ]
  [ "$gate" -lt "$deploy" ]
  [ "$gate" -lt "$review" ]
}

@test "worker gate block: overflow returns early before deploy/review (reviewer never chained)" {
  local script="$BATS_TEST_TMPDIR/worker-gate.sh"
  {
    cat << 'EOF'
#!/usr/bin/env bash
set -uo pipefail
BOUCLE_ISSUE=42
BOUCLE_DEFAULT_BRANCH=main
BRANCH=boucle/42-feature
ITERATION=2
boucle_diff_size_gate() { echo "gate:$1:$2:$3"; return "${GATE_RC:-0}"; }
run_block() {
EOF
    extract_worker_gate
    cat << 'EOF'
}
rc=0
run_block || rc=$?
echo "AFTER:$rc"
EOF
  } > "$script"

  # rc=1 (overflow handled): block returns 0 before anything after it runs.
  run env GATE_RC=1 bash "$script"
  assert_success
  assert_output --partial "gate:origin/main:HEAD:2"
  assert_output --partial "Diff-size overflow"
  assert_output --partial "stopping before deploy/review. Commits preserved on boucle/42-feature."
  assert_output --partial "AFTER:0"
  refute_output --partial "reviewer"

  # rc=0: proceed as today.
  run env GATE_RC=0 bash "$script"
  assert_success
  assert_output --partial "gate:origin/main:HEAD:2"
  assert_output --partial "AFTER:0"
  refute_output --partial "routed back to triage"

  # rc=2 (note post failed): job fails loudly, never continues to deploy/review.
  run env GATE_RC=2 bash "$script"
  assert_failure
  assert_output --partial "FAIL: diff-size gate could not post its overflow note"
  refute_output --partial "AFTER"
}

# ── Stale MR of a split parent ────────────────────────────────────────
# A diff-size overflow past the first iteration leaves the parent's MR open
# on the preserved branch. Closing that MR must not resurrect the parent.

extract_mr_close_case() {
  awk '
    /case "\$CURRENT_BOUCLE" in/ { p = 1 }
    p { print }
    p && /^        esac$/ { exit }
  ' "$REPO/lib/boucle-ci/dispatch.sh"
}

@test "dispatch: closing the stale MR of a split parent is a no-op (worker never re-queued)" {
  local script="$BATS_TEST_TMPDIR/mr-close.sh"
  {
    cat << 'HARNESS'
#!/usr/bin/env bash
set -uo pipefail
MR_IID=77
MR_ISSUE_IID=42
OUT="$OUT_FILE"
forge_issue_labels_get() { printf '%s' "$LABELS_CSV"; }
CURRENT_BOUCLE=$(printf '%s' "$LABELS_CSV" | tr ',' '\n' | grep -E '^boucle:(triage|needs-info|spec-review|todo|working|review|approval|merging|done|human|split|blocked)$' | head -1)
forge_issue_labels_set() { echo "labels-set:$1" >> "$OUT"; }
forge_mr_ref() { printf '!%s' "$1"; }
forge_issue_note() { echo "note:$1" >> "$OUT"; }
boucle_board_upsert() { :; }
chain_to_role() { echo "chain:$1:$2" >> "$OUT"; }
dispatch_noop() { echo "noop" >> "$OUT"; exit 0; }
run_case() {
HARNESS
    extract_mr_close_case
    cat << 'HARNESS'
}
run_case
echo "worker re-run" >> "$OUT"
HARNESS
  } > "$script"
  [ -s "$script" ]

  # boucle:split: the case arm no-ops — nothing after it runs.
  : > "$BATS_TEST_TMPDIR/mr-close.log"
  run env LABELS_CSV="boucle:split,boucle::status::bot" OUT_FILE="$BATS_TEST_TMPDIR/mr-close.log" bash "$script"
  assert_success
  [ "$(cat "$BATS_TEST_TMPDIR/mr-close.log")" = "noop" ]

  # boucle:working: still a rejection — the revert path after the case runs.
  : > "$BATS_TEST_TMPDIR/mr-close.log"
  run env LABELS_CSV="boucle:working,boucle::status::bot" OUT_FILE="$BATS_TEST_TMPDIR/mr-close.log" bash "$script"
  assert_success
  [ "$(cat "$BATS_TEST_TMPDIR/mr-close.log")" = "worker re-run" ]
}

# ── Overflow answered by a human override (triage side) ─────────────
# The worker gate reads an override written BEFORE it runs. One written
# AFTER an overflow arrives while the issue sits at boucle:triage — without
# this path triage would split the spec and ignore the author's decision.

@test "diff-size: lifted only when a human override note is newer than the newest overflow note" {
  local lib="$REPO/lib/diff-size.sh" notes
  notes='[{"id":12,"system":false,"body":"limit: off\nthanks"},{"id":10,"system":false,"body":"⚠️ overflow <!-- boucle:diff-size v=1 status=overflow lines=520 limit=400 -->"}]'
  run bash -c '. "$1"; boucle_diff_size_lifted "$2"' _ "$lib" "$notes"
  assert_success

  # Override OLDER than the overflow: the gate already applied it.
  notes='[{"id":20,"system":false,"body":"<!-- boucle:diff-size v=1 status=overflow lines=700 limit=600 -->"},{"id":12,"system":false,"body":"limit: 600"}]'
  run bash -c '. "$1"; boucle_diff_size_lifted "$2"' _ "$lib" "$notes"
  assert_failure

  # No overflow at all (an ordinary issue with an early override).
  run bash -c '. "$1"; boucle_diff_size_lifted "$2"' _ "$lib" '[{"id":12,"system":false,"body":"limit: off"}]'
  assert_failure

  # A bot note never lifts.
  notes='[{"id":12,"system":false,"body":"limit: off\n\n<!-- boucle:agent -->"},{"id":10,"system":false,"body":"<!-- boucle:diff-size v=1 status=overflow -->"}]'
  run bash -c '. "$1"; boucle_diff_size_lifted "$2"' _ "$lib" "$notes"
  assert_failure

  # Malformed input is "not lifted" (normal triage path), never a crash.
  run bash -c '. "$1"; boucle_diff_size_lifted "$2"' _ "$lib" 'not json'
  assert_failure
}

extract_triage_lift_block() {
  awk '
    /# ── Diff-size overflow answered by the author \(#345\)/ { p = 1 }
    p { print }
    p && /^  fi$/ { exit }
  ' "$REPO/lib/boucle-ci/triage.sh"
}

@test "triage lift block: an override newer than the overflow re-queues the worker (no split, no agent run)" {
  local script="$BATS_TEST_TMPDIR/triage-lift.sh" log="$BATS_TEST_TMPDIR/lift.log"
  {
    cat << 'HARNESS'
#!/usr/bin/env bash
set -uo pipefail
IID=42
OUT="$OUT_FILE"
forge_issue_notes() { echo "notes:$1" >> "$OUT"; printf '%s' "$NOTES_JSON"; }
boucle_diff_size_lifted() { [ "${LIFTED:-0}" = "1" ]; }
forge_mr_lookup_by_branch() { printf '%s' "$MR_IID"; }
forge_mr_notes() { printf '%s' "$MR_NOTES"; }
boucle_health_outcome() { echo "outcome:$1:$2:$3" >> "$OUT"; }
set_boucle_label() { echo "label:$1:$2:$3" >> "$OUT"; }
chain_to_role() { echo "chain:$1:$2:$3" >> "$OUT"; }
run_lift() {
HARNESS
    extract_triage_lift_block
    cat << 'HARNESS'
}
run_lift
echo "AGENT RUNS" >> "$OUT"
HARNESS
  } > "$script"
  [ -s "$script" ]

  # No MR: the overflow hit the first push → the worker resumes as iteration 2.
  : > "$log"
  run env LIFTED=1 MR_IID="" OUT_FILE="$log" bash "$script"
  assert_success
  assert_output --partial "skipping the split"
  assert_output --partial "re-queueing the worker (iteration 2)"
  grep -qF 'label:42:boucle:todo:boucle::status::bot' "$log"
  grep -qF 'chain:42:worker:BOUCLE_ITERATION=2' "$log"
  ! grep -q 'AGENT RUNS' "$log"

  # An open MR with two reviewer verdicts → iteration 3 (one cycle = one verdict).
  : > "$log"
  run env LIFTED=1 MR_IID=77 MR_NOTES='[{"body":"<!-- boucle:verdict v=1 role=reviewer sha=abc1234 -->"},{"body":"<!-- boucle:verdict v=1 role=reviewer sha=def5678 -->"},{"body":"note"}]' OUT_FILE="$log" bash "$script"
  assert_success
  assert_output --partial "re-queueing the worker (iteration 3)"
  grep -qF 'chain:42:worker:BOUCLE_ITERATION=3' "$log"

  # Not lifted: the block falls through — the agent runs and MUST split.
  : > "$log"
  run env LIFTED=0 OUT_FILE="$log" bash "$script"
  assert_success
  refute_output --partial "skipping the split"
  grep -q 'AGENT RUNS' "$log"
  ! grep -qE '^(label|chain):' "$log"
}
