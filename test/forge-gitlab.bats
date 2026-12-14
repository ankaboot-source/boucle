#!/usr/bin/env bats
# test/forge-gitlab.bats — tests for the GitLab forge backend's CI-variable
# contract. No dedicated suite existed because most gitlab.sh functions need
# a live forge; forge_ci_var_* are unit-testable with a glab stub.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  bats_require_minimum_version 1.5.0
}

@test "gitlab forge_ci_var_set is unbound-safe when BOUCLE_PROJECT_ID is unset (set -u)" {
  # Issue #120: bin/update runs under `set -u` BEFORE the before_script
  # exports the forge context. The expansion in the args array killed the
  # script (exit 127) before the self-update commit+push — the consumer
  # stayed frozen on an old engine with only the generic "self-update
  # failed" fallback in the trace. The variable write is best-effort:
  # unset context ⇒ skip with a message, never die.
  run bash -c '
    set -u
    unset BOUCLE_PROJECT_ID
    glab() { echo "glab must not run: $*"; return 1; }
    source bin/forge/gitlab.sh
    forge_ci_var_set "BOUCLE_VERSION" "abc123"
  '
  assert_success
  assert_output --partial "skipping"
  refute_output --partial "glab must not run"
}

@test "gitlab forge_ci_var_set falls back to PUT when the POST is rejected (upsert)" {
  # Issue #120: GitLab rejects a POST on an existing key ("key has already
  # been taken") and the plain || true swallowed it, so BOUCLE_VERSION never
  # advanced past its first write and every pipeline re-extracted the
  # engine tarball. The write MUST degrade to a PUT (update). The function
  # silences the glab calls (> /dev/null 2>&1), so the stub records its
  # invocations to a side-effect file for observation.
  tmp=$(mktemp -d)
  LOG="$tmp/calls.log"
  run env TEST_LOG="$LOG" bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    glab() {
      local method="" prev="" a
      for a in "$@"; do
        [ "$prev" = "-X" ] && method="$a"
        prev="$a"
      done
      printf "%s %s\n" "$method" "$*" >> "$TEST_LOG"
      [ "$method" = "POST" ] && return 1 # "key has already been taken"
      return 0
    }
    source bin/forge/gitlab.sh
    forge_ci_var_set "BOUCLE_VERSION" "57378c3"
  '
  assert_success
  run grep -q "^POST .*-X POST /projects/126561/variables " "$LOG"
  assert_success
  run grep -q "^PUT .*-X PUT /projects/126561/variables/BOUCLE_VERSION" "$LOG"
  assert_success
  rm -rf "$tmp"
}

@test "gitlab forge_ci_var_get/list are no-ops without a project id (set -u)" {
  run bash -c '
    set -u
    unset BOUCLE_PROJECT_ID
    glab() { echo "glab must not run: $*"; }
    source bin/forge/gitlab.sh
    forge_ci_var_get "BOUCLE_VERSION"
    forge_ci_var_list
  '
  assert_success
  refute_output --partial "glab must not run"
}

@test "gitlab forge_mr_count_merged_since compares epochs, not strings (S7)" {
  # GitLab can return an offset form (+02:00 / -05:00) and a fractional
  # second. A lexicographic compare turns "08:00-05:00" (13:00Z, AFTER the
  # 09:30Z window start) into an undercount; the epoch compare counts it.
  run bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    glab() {
      printf "[{\"iid\":1,\"merged_at\":\"2026-10-17T08:00:00-05:00\"},{\"iid\":2,\"merged_at\":\"2026-10-17T09:00:00.500Z\"}]\n"
    }
    source bin/forge/common.sh
    source bin/forge/gitlab.sh
    forge_mr_count_merged_since "2026-10-17T09:30:00Z"
  '
  assert_success
  assert_output "1"
}

@test "gitlab forge_mr_count_merged_since: a fractional second still parses" {
  run bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    glab() {
      printf "[{\"iid\":1,\"merged_at\":\"2026-10-17T09:30:00.500Z\"}]\n"
    }
    source bin/forge/common.sh
    source bin/forge/gitlab.sh
    forge_mr_count_merged_since "2026-10-17T09:30:00Z"
  '
  assert_success
  assert_output "1"
}

# ── forge_trigger_token_status (silent-dead-token incident) ───────────────

@test "gitlab forge_trigger_token_status: ok when the list contains our token" {
  run bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    BOUCLE_TRIGGER_TOKEN="glptt-abcdefghijklmnopqrstuvwx"
    glab() { echo "[{\"id\":1,\"token\":\"glptt-abcdefghijklmnopqrstuvwx\",\"description\":\"boucle-loop\"}]"; }
    source bin/forge/gitlab.sh
    forge_trigger_token_status
  '
  assert_success
  assert_output "ok"
}

@test "gitlab forge_trigger_token_status: missing when an unredacted list lacks our token" {
  run bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    BOUCLE_TRIGGER_TOKEN="glptt-abcdefghijklmnopqrstuvwx"
    glab() { echo "[{\"id\":9,\"token\":\"glptt-zzzzzzzzzzzzzzzzzzzzzz\",\"description\":\"other\"}]"; }
    source bin/forge/gitlab.sh
    forge_trigger_token_status
  '
  assert_success
  assert_output "missing"
}

@test "gitlab forge_trigger_token_status: missing list is trusted without a probe" {
  # A fully unredacted listing that lacks our token is proof enough: the
  # end-to-end probe must not run (one network call less per doctor pass).
  run bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    BOUCLE_TRIGGER_TOKEN="glptt-abcdefghijklmnopqrstuvwx"
    glab() { echo "[{\"id\":9,\"token\":\"glptt-zzzzzzzzzzzzzzzzzzzzzz\",\"description\":\"other\"}]"; }
    curl() { echo "PROBE-RAN" >&2; echo "400"; }
    source bin/forge/gitlab.sh
    forge_trigger_token_status
  '
  assert_success
  assert_output "missing"
}

# GitLab lists a trigger token in full only for the user who created it;
# tokens created by someone else (typically the human who installed the
# loop, when the CI runs as the bot) come back shortened to four characters.
# A listing that mixes both shapes is therefore NOT "demonstrably
# unredacted": our token may simply be one of the truncated entries. The
# only trustworthy check is then to exercise the token itself.

@test "gitlab forge_trigger_token_status: ok when a partly redacted list lacks our token and the probe is accepted" {
  run bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    BOUCLE_TRIGGER_TOKEN="glptt-abcdefghijklmnopqrstuvwx"
    glab() { echo "[{\"id\":9,\"token\":\"glptt-zzzzzzzzzzzzzzzzzzzzzz\",\"description\":\"boucle-doctor\"},{\"id\":10,\"token\":\"glpt\",\"description\":\"boucle-loop\"}]"; }
    curl() { printf "{\"message\":{\"base\":[\"Reference not found\"]}}\n400\n"; }
    source bin/forge/gitlab.sh
    forge_trigger_token_status
  '
  assert_success
  assert_output "ok"
}

@test "gitlab forge_trigger_token_status: missing when a partly redacted list lacks our token and the probe is rejected" {
  run bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    BOUCLE_TRIGGER_TOKEN="glptt-abcdefghijklmnopqrstuvwx"
    glab() { echo "[{\"id\":9,\"token\":\"glptt-zzzzzzzzzzzzzzzzzzzzzz\",\"description\":\"boucle-doctor\"},{\"id\":10,\"token\":\"glpt\",\"description\":\"boucle-loop\"}]"; }
    curl() { printf "{\"message\":\"404 Not Found\"}\n404\n"; }
    source bin/forge/gitlab.sh
    forge_trigger_token_status
  '
  assert_success
  assert_output "missing"
}

@test "gitlab forge_trigger_token_status: unknown when a partly redacted list lacks our token and the probe cannot conclude" {
  run bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    BOUCLE_TRIGGER_TOKEN="glptt-abcdefghijklmnopqrstuvwx"
    glab() { echo "[{\"id\":9,\"token\":\"glptt-zzzzzzzzzzzzzzzzzzzzzz\",\"description\":\"boucle-doctor\"},{\"id\":10,\"token\":\"glpt\",\"description\":\"boucle-loop\"}]"; }
    curl() { printf "\n000\n"; }
    source bin/forge/gitlab.sh
    forge_trigger_token_status
  '
  assert_success
  assert_output "unknown"
}

@test "gitlab forge_trigger_token_status: probe targets a ref with no commit so no pipeline is created" {
  # The probe is only non-destructive if the ref it names cannot resolve to
  # a commit: a valid token then answers 400 "Reference not found" instead of
  # creating a pipeline.
  tmp="$(mktemp)"
  run bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    BOUCLE_TRIGGER_TOKEN="glptt-abcdefghijklmnopqrstuvwx"
    PROBE_ARGS="'"$tmp"'"
    glab() { echo "[{\"id\":10,\"token\":\"glpt\",\"description\":\"boucle-loop\"}]"; }
    curl() { printf "%s\n" "$@" > "$PROBE_ARGS"; echo "400"; }
    source bin/forge/gitlab.sh
    forge_trigger_token_status
  '
  assert_success
  assert_output "ok"
  grep -qxF "ref=boucle-token-probe-no-such-ref" "$tmp"
  grep -qxF "token=glptt-abcdefghijklmnopqrstuvwx" "$tmp"
  grep -qxF "https://gitlab.example.com/api/v4/projects/126561/trigger/pipeline" "$tmp"
  rm -f "$tmp"
}

@test "gitlab forge_trigger_token_status: unknown when the token is unset" {
  run bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    unset BOUCLE_TRIGGER_TOKEN
    glab() { echo "[{\"id\":9,\"token\":\"glptt-zzzzzzzzzzzzzzzzzzzzzz\"}]"; }
    source bin/forge/gitlab.sh
    forge_trigger_token_status
  '
  assert_success
  assert_output "unknown"
}

@test "gitlab forge_trigger_token_status: unknown when every listed token is truncated" {
  run bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    BOUCLE_TRIGGER_TOKEN="glptt-abcdefghijklmnopqrstuvwx"
    glab() { echo "[{\"id\":2,\"token\":\"QWe9\"},{\"id\":3,\"token\":\"Ab12\"}]"; }
    curl() { printf "\n000\n"; }
    source bin/forge/gitlab.sh
    forge_trigger_token_status
  '
  assert_success
  assert_output "unknown"
}

@test "gitlab forge_trigger_token_status: unknown when the glab call fails" {
  run bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    BOUCLE_TRIGGER_TOKEN="glptt-abcdefghijklmnopqrstuvwx"
    glab() { return 1; }
    source bin/forge/gitlab.sh
    forge_trigger_token_status
  '
  assert_success
  assert_output "unknown"
}

# ── forge_trigger_role WARN (silent-dead-token incident) ─────────────────

@test "gitlab forge_trigger_role: WARN to stderr on non-201, exit still 0 (fail-open)" {
  run bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    BOUCLE_TRIGGER_TOKEN="glptt-deaddeaddeaddeaddead"
    BOUCLE_DEFAULT_BRANCH="master"
    curl() { printf "{\"message\":\"404\"}\n404\n"; }
    source bin/forge/gitlab.sh
    forge_trigger_role "359" "worker"
  '
  assert_success
  assert_output --partial "[boucle] WARN: forge_trigger_role issue=359 role=worker → HTTP 404"
}

@test "gitlab forge_trigger_role: silent on HTTP 201" {
  run bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    BOUCLE_TRIGGER_TOKEN="glptt-alivealivealivealive"
    BOUCLE_DEFAULT_BRANCH="master"
    curl() { printf "{\"id\":1}\n201\n"; }
    source bin/forge/gitlab.sh
    forge_trigger_role "359" "worker"
  '
  assert_success
  refute_output --partial "WARN"
}

# ── forge_attachment_upload (curl multipart) ──────────────────────────────

@test "gitlab forge_attachment_upload: uploads via curl multipart and returns .url" {
  tmp=$(mktemp -d)
  : > "$tmp/slide.jpg"
  run bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    BOUCLE_TOKEN="pat123"
    export BOUCLE_TOKEN
    curl() { echo "{\"id\":147675,\"url\":\"/uploads/abc/slide.jpg\",\"full_path\":\"/-/project/126561/uploads/abc/slide.jpg\"}"; }
    glab() { echo "glab must not be used for multipart uploads: $*" >&2; return 1; }
    source bin/forge/gitlab.sh
    forge_attachment_upload "359" "'"$tmp"'/slide.jpg" "slide.jpg"
  '
  assert_success
  assert_output "/uploads/abc/slide.jpg"
  rm -rf "$tmp"
}

@test "gitlab forge_attachment_upload: WARN + empty output when BOUCLE_TOKEN is unset" {
  tmp=$(mktemp -d)
  : > "$tmp/slide.jpg"
  run bash -c '
    unset BOUCLE_TOKEN
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    curl() { echo "curl must not run"; }
    source bin/forge/gitlab.sh
    forge_attachment_upload "359" "'"$tmp"'/slide.jpg" "slide.jpg"
  '
  assert_success
  assert_output --partial "BOUCLE_TOKEN not set"
  rm -rf "$tmp"
}

@test "gitlab forge_attachment_upload: WARN + empty output on HTTP failure (fail-open, loud)" {
  tmp=$(mktemp -d)
  : > "$tmp/slide.jpg"
  run bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    BOUCLE_TOKEN="pat123"
    curl() { return 1; }
    source bin/forge/gitlab.sh
    forge_attachment_upload "359" "'"$tmp"'/slide.jpg" "slide.jpg"
  '
  assert_success
  assert_output --partial "upload NOT attached"
  rm -rf "$tmp"
}

# ── forge_attachment_upload URL shapes (GitLab ≥ 19 ID-based uploads) ────
# Since GitLab 19 the legacy <project>/uploads/<secret>/<file> route answers
# a deliberate 404 for new uploads (Upload#version >= 2); only the canonical
# /-/project/<id>/uploads/<secret>/<file> route serves them. The "embed"
# shape (.url) survives inside notes because Banzai rewrites relative links
# at render time — an ABSOLUTE URL built from it is never rewritten and 404s.
# Hence: embed mode for note markdown, full mode for absolute clickable URLs.

@test "gitlab forge_attachment_upload: full mode returns .full_path (canonical absolute-link shape)" {
  tmp=$(mktemp -d)
  : > "$tmp/report.txt"
  run bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    BOUCLE_TOKEN="pat123"
    export BOUCLE_TOKEN
    curl() { echo "{\"id\":147675,\"url\":\"/uploads/abc/report.txt\",\"full_path\":\"/-/project/126561/uploads/abc/report.txt\"}"; }
    glab() { echo "glab must not be used for multipart uploads: $*" >&2; return 1; }
    source bin/forge/gitlab.sh
    forge_attachment_upload "399" "'"$tmp"'/report.txt" "report.txt" full
  '
  assert_success
  assert_output "/-/project/126561/uploads/abc/report.txt"
  rm -rf "$tmp"
}

@test "gitlab forge_attachment_upload: full mode falls back to .url when .full_path is absent (GitLab < 19)" {
  tmp=$(mktemp -d)
  : > "$tmp/report.txt"
  run bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    BOUCLE_TOKEN="pat123"
    export BOUCLE_TOKEN
    curl() { echo "{\"id\":147675,\"url\":\"/uploads/abc/report.txt\"}"; }
    source bin/forge/gitlab.sh
    forge_attachment_upload "399" "'"$tmp"'/report.txt" "report.txt" full
  '
  assert_success
  assert_output "/uploads/abc/report.txt"
  refute_output --partial "WARN"
  rm -rf "$tmp"
}

@test "gitlab forge_attachment_upload: explicit embed mode returns .url like the default" {
  tmp=$(mktemp -d)
  : > "$tmp/slide.jpg"
  run bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    BOUCLE_TOKEN="pat123"
    export BOUCLE_TOKEN
    curl() { echo "{\"id\":147675,\"url\":\"/uploads/abc/slide.jpg\",\"full_path\":\"/-/project/126561/uploads/abc/slide.jpg\"}"; }
    source bin/forge/gitlab.sh
    forge_attachment_upload "359" "'"$tmp"'/slide.jpg" "slide.jpg" embed
  '
  assert_success
  assert_output "/uploads/abc/slide.jpg"
  rm -rf "$tmp"
}

# ── No-op note updates: a PUT is a webhook, not a free write ───────────
# Re-writing an identical body makes the forge emit a note-update event,
# which on a note-forwarding hook starts another trigger pipeline (echo).
# The update functions MUST skip the PUT when the stamped body already
# matches the current one — and MUST still PUT when it differs (or when
# the GET fails, since an unknown body is not "unchanged").

@test "gitlab forge_issue_note_update: identical body skips the PUT" {
  tmp=$(mktemp -d)
  LOG="$tmp/calls.log"
  run env TEST_LOG="$LOG" bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    glab() {
      local method="GET" prev="" a
      for a in "$@"; do
        [ "$prev" = "-X" ] && method="$a"
        prev="$a"
      done
      printf "%s %s\n" "$method" "$*" >> "$TEST_LOG"
      if [ "$method" = "GET" ]; then
        printf "%s\n" "{\"id\":7,\"body\":\"final body\\n\\n<!-- boucle:agent -->\"}"
      fi
      return 0
    }
    source bin/forge/gitlab.sh
    forge_issue_note_update "42" "7" "final body"
  '
  assert_success
  assert_output --partial "note unchanged — skipping write"
  run grep -q "^PUT " "$LOG"
  assert_failure
  run grep -q "^GET " "$LOG"
  assert_success
  rm -rf "$tmp"
}

@test "gitlab forge_issue_note_update: changed body still PUTs" {
  tmp=$(mktemp -d)
  LOG="$tmp/calls.log"
  run env TEST_LOG="$LOG" bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    glab() {
      local method="GET" prev="" a
      for a in "$@"; do
        [ "$prev" = "-X" ] && method="$a"
        prev="$a"
      done
      printf "%s %s\n" "$method" "$*" >> "$TEST_LOG"
      if [ "$method" = "GET" ]; then
        printf "%s\n" "{\"id\":7,\"body\":\"old body\\n\\n<!-- boucle:agent -->\"}"
      fi
      return 0
    }
    source bin/forge/gitlab.sh
    forge_issue_note_update "42" "7" "final body"
  '
  assert_success
  refute_output --partial "skipping write"
  run grep -q "^PUT " "$LOG"
  assert_success
  rm -rf "$tmp"
}

@test "gitlab forge_mr_note_update: identical body skips the PUT" {
  tmp=$(mktemp -d)
  LOG="$tmp/calls.log"
  run env TEST_LOG="$LOG" bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    glab() {
      local method="GET" prev="" a
      for a in "$@"; do
        [ "$prev" = "-X" ] && method="$a"
        prev="$a"
      done
      printf "%s %s\n" "$method" "$*" >> "$TEST_LOG"
      if [ "$method" = "GET" ]; then
        printf "%s\n" "{\"id\":7,\"body\":\"final body\\n\\n<!-- boucle:agent -->\"}"
      fi
      return 0
    }
    source bin/forge/gitlab.sh
    forge_mr_note_update "9" "7" "final body"
  '
  assert_success
  assert_output --partial "note unchanged — skipping write"
  run grep -q "^PUT " "$LOG"
  assert_failure
  rm -rf "$tmp"
}

@test "gitlab forge_mr_lookup_by_branch translates 'open' (GitHub vocabulary) to GitLab 'opened'" {
  # Regression (consumer #454): lib/boucle-ci/merger.sh asked for state "open",
  # GitHub's native value. GitLab answers 400 {"error":"state does not have a
  # valid value"}; the 2>/dev/null swallowed it, the lookup returned nothing
  # and the merger escalated "could not find an open MR" every hour while an
  # approved, green MR stayed open. The backend MUST accept the protocol
  # vocabulary the callers speak, like the GitHub backend maps "opened"→"open".
  tmp=$(mktemp -d)
  LOG="$tmp/calls.log"
  run env TEST_LOG="$LOG" bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    glab() {
      printf "%s\n" "$*" >> "$TEST_LOG"
      case "$*" in
        *"state=opened"*) printf "%s\n" "[{\"iid\":538,\"source_branch\":\"boucle/454-erreur-spf\"}]" ;;
        *)
          printf "%s\n" "{\"error\":\"state does not have a valid value\"}"
          return 1
          ;;
      esac
    }
    source bin/forge/gitlab.sh
    forge_mr_lookup_by_branch "boucle/454" open
  '
  assert_success
  assert_output "538"
  # The invalid value never reached the API…
  run grep -Eq 'state=open(&|[[:space:]]|$)' "$LOG"
  assert_failure
  # …and the GitLab value did.
  run grep -q 'state=opened' "$LOG"
  assert_success
  rm -rf "$tmp"
}

@test "gitlab forge_mr_lookup_by_branch warns on stderr when the MR list fails" {
  # A failed list and "no MR" must not look identical: silence is how the 400
  # above stayed invisible for hours. stdout keeps the IID contract (empty).
  tmp=$(mktemp -d)
  LOG="$tmp/calls.log"
  run --separate-stderr env TEST_LOG="$LOG" bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    glab() {
      printf "%s\n" "$*" >> "$TEST_LOG"
      return 1
    }
    source bin/forge/gitlab.sh
    forge_mr_lookup_by_branch "boucle/454" opened
  '
  assert_success
  assert_output ""
  assert_stderr --partial "WARN: forge_mr_lookup_by_branch: listing MRs failed"
  rm -rf "$tmp"
}
