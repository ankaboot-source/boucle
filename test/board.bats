#!/usr/bin/env bats
# Status board (#36)
#
# Boucle's state is fully legible — it lives in labels — but only if you
# know which labels to filter on and you go looking. Nothing answered
# "what is waiting on me?".

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
}

board_funcs() {
  awk '/^boucle_board_render\(\) \{/,/^}/' lib/boucle.sh > "$1"
  awk '/^boucle_board_upsert\(\) \{/,/^}/' lib/boucle.sh >> "$1"
  # The lines the renderer calls. Extracted so a render test exercises the
  # real formatter instead of swallowing "command not found" on stderr.
  awk '/^boucle_board_intake_line\(\) \{/,/^}/' lib/boucle.sh >> "$1"
  awk '/^boucle_thousands\(\) \{/,/^}/' lib/boucle.sh >> "$1"
  awk '/^boucle_board_cost_line\(\) \{/,/^}/' lib/boucle.sh >> "$1"
}

stub_forge() {
  cat <<'STUB'
# The board reads a SINGLE atomic snapshot (forge_issue_list_all) and
# partitions it client-side, so a transition between two per-label queries
# can no longer split one issue across two sections (a consumer).
forge_issue_list_all() {
  case "$1" in
    opened)
      echo '[
        {"iid":12,"title":"Add a pricing page","updated_at":"2026-08-10T09:00:00Z","labels":[{"name":"boucle:approval"}]},
        {"iid":15,"title":"Fix the nav","updated_at":"2026-08-10T11:00:00Z","labels":[{"name":"boucle:working"}]}
      ]'
      ;;
    *) echo '[]' ;;
  esac
}
STUB
}

@test "board: groups issues under the four sections" {
  TMPF=$(mktemp); board_funcs "$TMPF"
  run bash -c "$(stub_forge); source '$TMPF'; boucle_board_render"
  assert_success
  assert_output --partial "Waiting on you"
  assert_output --partial "| #12 | Add a pricing page | approval |"
  assert_output --partial "In flight"
  assert_output --partial "| #15 | Fix the nav | working |"
  rm -f "$TMPF"
}

@test "board: triage and todo issues appear in In flight" {
  # An issue boucle has acknowledged (boucle:triage) or queued for the worker
  # (boucle:todo) is in flight from the human's perspective — boucle has it.
  # Omitting them makes the board silently hide active work (#69 regression).
  TMPF=$(mktemp); board_funcs "$TMPF"
  run bash -c "
    source '$TMPF'
    forge_issue_list_all() {
      case \"\$1\" in
        opened)
          echo '[{\"iid\":69,\"title\":\"Fix current step indicator\",\"updated_at\":\"2026-08-18T09:00:00Z\",\"labels\":[{\"name\":\"boucle:triage\"}]},{\"iid\":42,\"title\":\"Add a pricing page\",\"updated_at\":\"2026-08-18T08:00:00Z\",\"labels\":[{\"name\":\"boucle:todo\"}]}]'
          ;;
        *) echo '[]' ;;
      esac
    }
    boucle_board_render
  "
  assert_success
  assert_output --partial "| #69 | Fix current step indicator | triage |"
  assert_output --partial "| #42 | Add a pricing page | todo |"
  rm -f "$TMPF"
}

@test "board: an empty section says so instead of rendering an empty table" {
  TMPF=$(mktemp); board_funcs "$TMPF"
  run bash -c "$(stub_forge); source '$TMPF'; boucle_board_render"
  assert_success
  assert_output --partial "_Nothing._"
  rm -f "$TMPF"
}

@test "board: carries a machine-readable marker" {
  TMPF=$(mktemp); board_funcs "$TMPF"
  run bash -c "$(stub_forge); source '$TMPF'; boucle_board_render"
  assert_output --partial "<!-- boucle:board v=1 -->"
  rm -f "$TMPF"
}

@test "board: an unchanged body produces zero writes" {
  TMPF=$(mktemp); board_funcs "$TMPF"
  run bash -c "
    $(stub_forge)
    source '$TMPF'
    forge_issue_get() { jq -n --arg d \"\$(boucle_board_render)\" '{description:\$d}'; }
    forge_issue_update() { echo 'UNEXPECTED WRITE'; }
    forge_issue_create() { echo 'UNEXPECTED CREATE'; }
    forge_issue_list_by_label() {
      if [ \"\$1\" = 'boucle:board' ]; then echo '[{\"iid\":99}]'; else echo '[]'; fi
    }
    boucle_board_upsert
  "
  assert_success
  assert_output --partial "unchanged — no write"
  refute_output --partial "UNEXPECTED"
  rm -f "$TMPF"
}

@test "board: a changed body is written in place, never commented" {
  TMPF=$(mktemp); board_funcs "$TMPF"
  run bash -c "
    $(stub_forge)
    source '$TMPF'
    forge_issue_get() { echo '{\"description\":\"stale\"}'; }
    forge_issue_update() { echo \"UPDATE \$1 \$2\"; }
    forge_issue_list_by_label() {
      if [ \"\$1\" = 'boucle:board' ]; then echo '[{\"iid\":99}]'; else echo '[]'; fi
    }
    boucle_board_upsert
  "
  assert_success
  assert_output --partial "UPDATE 99 description"
  rm -f "$TMPF"
}

@test "board: created on first run, then reused (idempotent)" {
  TMPF=$(mktemp); board_funcs "$TMPF"
  run bash -c "
    $(stub_forge)
    source '$TMPF'
    forge_issue_list_by_label() { echo '[]'; }
    forge_issue_create() { echo 77; }
    boucle_board_upsert
  "
  assert_success
  assert_output --partial "status board created as #77"
  rm -f "$TMPF"
}

@test "board: BOUCLE_BOARD_ENABLED=false disables it entirely" {
  TMPF=$(mktemp); board_funcs "$TMPF"
  run bash -c "
    source '$TMPF'
    forge_issue_list_all() { echo 'UNEXPECTED'; }
    forge_issue_list_by_label() { echo 'UNEXPECTED'; }
    BOUCLE_BOARD_ENABLED=false boucle_board_upsert
  "
  assert_success
  assert_output ""
  rm -f "$TMPF"
}

@test "board: never posts a comment" {
  # CONTEXT.md §8 already warns that no-op label writes pollute the event
  # history; a board that comments would be worse.
  run bash -c "awk '/^boucle_board_upsert\(\) \{/,/^}/' lib/boucle.sh | grep -c forge_issue_note"
  assert_output "0"
}

@test "board: the board issue is never dispatched" {
  # Creating it fires an issue webhook like any other; without the guard
  # the loop would start working on itself.
  run grep -q 'never dispatched' lib/boucle-ci/dispatch.sh
  assert_success
}

@test "board: the doctor refreshes it at the end of the sweep" {
  run grep -q 'boucle_board_upsert || true' lib/boucle-ci/doctor.sh
  assert_success
}

@test "board: bin/setup registers the boucle:board label" {
  run grep -q 'merging board; do' bin/setup
  assert_success
}

@test "board: set_boucle_label refreshes the board on a real transition" {
  # The board must refresh on the TRANSITION (webhook-reliable), not only on
  # the doctor sweep (lesson #97). set_boucle_label is the single transition
  # function, so hooking it there covers every future transition by
  # construction. This test asserts the board is refreshed when the label
  # actually changes.
  TMPF=$(mktemp); board_funcs "$TMPF"
  awk '/^set_boucle_label\(\) \{/,/^}/' lib/boucle.sh >> "$TMPF"
  run bash -c "
    source '$TMPF'
    # Current labels do NOT contain the new label → the transition guard fires.
    forge_issue_labels_get() { echo 'boucle:todo,boucle::status::bot'; }
    forge_issue_labels_set() { echo \"SET \$1 \$2\"; }
    forge_issue_list_all() { echo '[]'; }
    forge_issue_list_by_label() {
      if [ \"\$1\" = 'boucle:board' ]; then echo '[]'; else echo '[]'; fi
    }
    forge_issue_create() { echo 99; }
    forge_issue_get() { echo '{\"description\":\"stale\"}'; }
    forge_issue_update() { echo \"UPDATE \$1 \$2\"; }
    boucle_notify() { :; }
    forge_issue_assign() { :; }
    resolve_reporter_id() { echo ''; }
    boucle_mono_user() { return 1; }
    set_boucle_label 42 'boucle:working' 'boucle::status::bot'
  "
  assert_success
  assert_output --partial "status board created as #99"
  rm -f "$TMPF"
}

@test "board: set_boucle_label does NOT refresh the board when the label is unchanged" {
  # A no-op label write (comment, edit, doctor re-apply) must NOT trigger a
  # board refresh — the guard is "did the label actually change?". This test
  # asserts the board is left untouched when the new label is already present.
  TMPF=$(mktemp); board_funcs "$TMPF"
  awk '/^set_boucle_label\(\) \{/,/^}/' lib/boucle.sh >> "$TMPF"
  run bash -c "
    source '$TMPF'
    # Current labels ALREADY contain the new label → the transition guard does
    # not fire, so no board refresh.
    forge_issue_labels_get() { echo 'boucle:working,boucle::status::bot'; }
    forge_issue_labels_set() { echo \"SET \$1 \$2\"; }
    forge_issue_list_all() { echo 'UNEXPECTED'; }
    forge_issue_list_by_label() { echo 'UNEXPECTED'; }
    forge_issue_create() { echo 'UNEXPECTED CREATE'; }
    forge_issue_update() { echo 'UNEXPECTED UPDATE'; }
    boucle_notify() { :; }
    forge_issue_assign() { :; }
    resolve_reporter_id() { echo ''; }
    boucle_mono_user() { return 1; }
    set_boucle_label 42 'boucle:working' 'boucle::status::bot'
  "
  assert_success
  refute_output --partial "status board"
  refute_output --partial "UNEXPECTED"
  rm -f "$TMPF"
}

@test "board: an issue appears in only ONE section even with two state labels" {
  # Regression for an incident on a consumer: issue #73 appeared in BOTH
  # "Waiting on you" (boucle:approval) and "In flight" (boucle:merging)
  # because the old render issued one forge call per label and a transition
  # fired between two calls. The single-snapshot render partitions
  # client-side and deduplicates: an issue carrying two state labels lands
  # in the FIRST matching section only (human-waiting > in-flight).
  TMPF=$(mktemp); board_funcs "$TMPF"
  run bash -c "
    source '$TMPF'
    # Issue #73 carries BOTH boucle:approval AND boucle:merging — the
    # contradictory state the old race produced. It must appear in
    # \"Waiting on you\" (approval) only, never in \"In flight\".
    forge_issue_list_all() {
      echo '[{\"iid\":73,\"title\":\"Enhance How boucle works messages\",\"updated_at\":\"2026-08-19T12:00:00Z\",\"labels\":[{\"name\":\"boucle:approval\"},{\"name\":\"boucle:merging\"}]}]'
    }
    boucle_board_render
  "
  assert_success
  assert_output --partial "| #73 | Enhance How boucle works messages | approval |"
  refute_output --partial "| #73 | Enhance How boucle works messages | merging |"
  rm -f "$TMPF"
}

# ── Trigger health lines (silent-dead-token incident) ─────────────────────

@test "board: renders a DEAD trigger warning when the token no longer matches" {
  TMPF=$(mktemp); board_funcs "$TMPF"
  run bash -c "$(stub_forge); source '$TMPF'
    boucle_trigger_health() { echo 'missing'; }
    boucle_board_render"
  assert_success
  assert_output --partial "Trigger health — DEAD"
  assert_output --partial "Re-create the trigger token"
  rm -f "$TMPF"
}

@test "board: renders an OK line when the trigger token matches" {
  TMPF=$(mktemp); board_funcs "$TMPF"
  run bash -c "$(stub_forge); source '$TMPF'
    boucle_trigger_health() { echo 'ok'; }
    boucle_board_render"
  assert_success
  assert_output --partial "Trigger health — OK"
  refute_output --partial "DEAD"
  rm -f "$TMPF"
}

@test "board: omits the trigger-health line when the status is unknown (fail open)" {
  TMPF=$(mktemp); board_funcs "$TMPF"
  run bash -c "$(stub_forge); source '$TMPF'
    boucle_trigger_health() { echo 'unknown'; }
    boucle_board_render"
  assert_success
  refute_output --partial "Trigger health"
  rm -f "$TMPF"
}

@test "board: GitLab string labels still populate the sections" {
  # The GitLab /issues endpoint returns .labels as an array of STRINGS, while
  # GitHub returns objects ({"name":...}). A map(.name) that only handles the
  # object shape aborts on strings, and the surrounding 2>/dev/null turns the
  # failure into a silently EMPTY board — every section "Nothing.".
  TMPF=$(mktemp); board_funcs "$TMPF"
  run bash -c "
    source '$TMPF'
    forge_issue_list_all() {
      case \"\$1\" in
        opened)
          echo '[{\"iid\":432,\"title\":\"Réponses formulaire\",\"updated_at\":\"2026-12-09T15:44:48Z\",\"labels\":[\"boucle:approval\",\"size:s\"]}]'
          ;;
        *) echo '[]' ;;
      esac
    }
    boucle_board_render
  "
  assert_success
  assert_output --partial "| #432 |"
  assert_output --partial "| approval |"
  rm -f "$TMPF"
}

@test "board: recurring count reads GitLab string labels too" {
  TMPF=$(mktemp); board_funcs "$TMPF"
  run bash -c "
    source '$TMPF'
    forge_issue_list_all() {
      case \"\$1\" in
        opened)
          echo '[{\"iid\":77,\"title\":\"Flaky probe\",\"updated_at\":\"2026-12-10T08:00:00Z\",\"labels\":[\"boucle:recurring\",\"bug\"]}]'
          ;;
        *) echo '[]' ;;
      esac
    }
    boucle_board_render
  "
  assert_success
  assert_output --partial "1 recurring issue(s) in flight"
  rm -f "$TMPF"
}

@test "board: the State column names the section state, not the status marker" {
  # A live issue carries both its state label (boucle:approval) and the status
  # marker (boucle::status::human). Filtering the displayed label with
  # `select($sect_short | index(.))` rebinds `.` to the section array, so the
  # marker survived the filter and the column read ":status::human" instead of
  # "approval". Bind the label first (`. as $l | $sect | index($l)`).
  TMPF=$(mktemp); board_funcs "$TMPF"
  run bash -c "
    source '$TMPF'
    forge_issue_list_all() {
      case \"\$1\" in
        opened)
          echo '[{\"iid\":432,\"title\":\"Réponses formulaire\",\"updated_at\":\"2026-12-09T15:44:48Z\",\"labels\":[\"boucle::status::human\",\"boucle:approval\",\"size:s\"]}]'
          ;;
        *) echo '[]' ;;
      esac
    }
    boucle_board_render
  "
  assert_success
  assert_output --partial "| #432 |"
  assert_output --partial "| approval |"
  refute_output --partial ":status::human | 2026"
  rm -f "$TMPF"
}

# ── Monthly cost line (#452) ──────────────────────────────────────────────
#
# The doctor sums boucle/metrics into the forge variable BOUCLE_COST_SUMMARY;
# the board only prints it. A figure recomputed on a render would change the
# body on every label transition, and every board edit is a forge write that
# wakes the doctor's adaptive cadence.

@test "board: renders the monthly cost line from the stored summary" {
  TMPF=$(mktemp); board_funcs "$TMPF"
  run bash -c "
    $(stub_forge)
    source '$TMPF'
    # Keyed on the variable name: a renderer reading the wrong variable (or
    # recomputing) must not pass by accident.
    forge_ci_var_get() {
      case \"\$1\" in
        BOUCLE_COST_SUMMARY) echo '2026-12|4|1234567|1.2345|0' ;;
        *) echo '' ;;
      esac
    }
    boucle_board_render
  "
  assert_success
  assert_output --partial "💰 Cost (2026-12, 4 issues): 1,234,567 tokens — \$1.2345"
  refute_output --partial "lower bound"
  rm -f "$TMPF"
}

@test "board: an empty cost summary omits the line entirely" {
  # An absent figure is not a zero: a month nobody measured MUST NOT render
  # as `$0.00`.
  TMPF=$(mktemp); board_funcs "$TMPF"
  run bash -c "
    $(stub_forge)
    source '$TMPF'
    forge_ci_var_get() { echo ''; }
    boucle_board_render
  "
  assert_success
  refute_output --partial "💰 Cost"
  refute_output --partial '$0.00'
  rm -f "$TMPF"
}

@test "board: a month with no issue counted renders no line (never a zero)" {
  TMPF=$(mktemp); board_funcs "$TMPF"
  run bash -c "
    $(stub_forge)
    source '$TMPF'
    forge_ci_var_get() { echo '2026-12|0|||0'; }
    boucle_board_render
  "
  assert_success
  refute_output --partial "💰 Cost"
  refute_output --partial '$0'
  rm -f "$TMPF"
}

@test "board: an unpriced row makes the monthly total a lower bound" {
  TMPF=$(mktemp); board_funcs "$TMPF"
  run bash -c "
    $(stub_forge)
    source '$TMPF'
    forge_ci_var_get() { echo '2026-12|3|1000|0.42|1'; }
    boucle_board_render
  "
  assert_success
  assert_output --partial "1,000 tokens — \$0.42 (lower bound: 1 of 3 issues unpriced)"
  rm -f "$TMPF"
}

@test "board: a wholly unmeasured month prints no dollars" {
  TMPF=$(mktemp); board_funcs "$TMPF"
  run bash -c "
    $(stub_forge)
    source '$TMPF'
    forge_ci_var_get() { echo '2026-12|2|1000||2'; }
    boucle_board_render
  "
  assert_success
  assert_output --partial "cost not measured (2 of 2 issues unpriced)"
  refute_output --partial '$0.00'
  rm -f "$TMPF"
}

@test "board: a malformed cost summary renders no line" {
  TMPF=$(mktemp); board_funcs "$TMPF"
  run bash -c "
    $(stub_forge)
    source '$TMPF'
    forge_ci_var_get() { echo 'not-a-summary'; }
    boucle_board_render
  "
  assert_success
  refute_output --partial "💰 Cost"
  rm -f "$TMPF"
}

@test "board: an unchanged cost summary renders a byte-identical body" {
  # The body is written by byte comparison and the doctor's adaptive cadence
  # wakes on a body change: two renders of the same stored value MUST be the
  # same bytes, or every transition would rewrite the board.
  TMPF=$(mktemp); board_funcs "$TMPF"
  run bash -c "
    $(stub_forge)
    source '$TMPF'
    forge_ci_var_get() { echo '2026-12|4|1234567|1.2345|0'; }
    a=\$(boucle_board_render)
    b=\$(boucle_board_render)
    if [ \"\$a\" = \"\$b\" ]; then echo IDENTICAL; else echo DIFFERENT; fi
  "
  assert_success
  assert_output --partial "IDENTICAL"
  rm -f "$TMPF"
}

@test "board: the cost line only prints — it never fetches, sums or writes" {
  # The invariant the whole design rests on (#452): the doctor computes, the
  # variable carries, the renderer prints. A fetch here edits the board on
  # every render and re-wakes the doctor each time.
  run bash -c "awk '/^boucle_board_cost_line\(\) \{/,/^}/' lib/boucle.sh | grep -cE 'git |jq |forge_'"
  assert_output "0"
}
