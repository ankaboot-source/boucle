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
# Issue #254: "missing" is destructive advice (rotate the token), so it is
# only allowed when positive controls hold. Every non-match fixture also
# asserts the redacted diagnostic never leaks the token.

@test "gitlab forge_trigger_token_status: ok when the list contains our token" {
  run --separate-stderr bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_CI_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    BOUCLE_TRIGGER_TOKEN="glptt-abcdefghijklmnopqrstuvwx"
    glab() { echo "[{\"id\":1,\"token\":\"glptt-abcdefghijklmnopqrstuvwx\",\"description\":\"boucle-loop\"}]"; }
    source bin/forge/gitlab.sh
    forge_trigger_token_status
  '
  assert_success
  assert_output "ok"
  refute_stderr --partial "glptt-abcdefghijklmnopqrstuvwx"
}

@test "gitlab forge_trigger_token_status: missing when an unredacted list lacks our token and controls hold" {
  run --separate-stderr bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_CI_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    BOUCLE_TRIGGER_TOKEN="glptt-abcdefghijklmnopqrstuvwx"
    glab() { echo "[{\"id\":9,\"token\":\"glptt-zzzzzzzzzzzzzzzzzzzzzz\",\"description\":\"other\"}]"; }
    source bin/forge/gitlab.sh
    forge_trigger_token_status
  '
  assert_success
  assert_output "missing"
  # Redacted diagnostic: counts, project id and 12-hex fingerprints only.
  assert_stderr --partial "reason=no-match"
  assert_stderr --partial "project_id=126561 triggers=1 full_length=1"
  assert_stderr --partial "local_token_fp=41a366b9c2ac"
  assert_stderr --partial "listed_token_fps=3560b6bd9a9c"
  refute_output --partial "glptt-abcdefghijklmnopqrstuvwx"
  refute_stderr --partial "glptt-abcdefghijklmnopqrstuvwx"
  refute_stderr --partial "glptt-zzzzzzzzzzzzzzzzzzzzzz"
}

@test "gitlab forge_trigger_token_status: unknown when the queried project is not the running project (#254)" {
  # Our token is live on the intended project; the probe queried another
  # project whose list still has a full-length token. Old code returned
  # "missing" and ordered a rotation of a working token.
  run --separate-stderr bash -c '
    BOUCLE_PROJECT_ID="999999"
    BOUCLE_CI_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    BOUCLE_TRIGGER_TOKEN="glptt-abcdefghijklmnopqrstuvwx"
    glab() { echo "[{\"id\":9,\"token\":\"glptt-zzzzzzzzzzzzzzzzzzzzzz\",\"description\":\"other\"}]"; }
    source bin/forge/gitlab.sh
    forge_trigger_token_status
  '
  assert_success
  assert_output "unknown"
  assert_stderr --partial "reason=project-id-mismatch"
  assert_stderr --partial "project_id=999999 triggers=1 full_length=1"
  refute_output --partial "glptt-abcdefghijklmnopqrstuvwx"
  refute_stderr --partial "glptt-abcdefghijklmnopqrstuvwx"
  refute_stderr --partial "glptt-zzzzzzzzzzzzzzzzzzzzzz"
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
  run --separate-stderr bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_CI_PROJECT_ID="126561"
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
  run --separate-stderr bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_CI_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    BOUCLE_TRIGGER_TOKEN="glptt-abcdefghijklmnopqrstuvwx"
    glab() { echo "[{\"id\":2,\"token\":\"QWe9\"},{\"id\":3,\"token\":\"Ab12\"}]"; }
    curl() { printf "\n000\n"; }
    source bin/forge/gitlab.sh
    forge_trigger_token_status
  '
  assert_success
  assert_output "unknown"
  refute_stderr --partial "glptt-abcdefghijklmnopqrstuvwx"
}

@test "gitlab forge_trigger_token_status: unknown when the glab call fails" {
  run --separate-stderr bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_CI_PROJECT_ID="126561"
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

@test "gitlab forge_mr_lookup_by_branch respects the branch boundary (boucle/7 never matches boucle/70-*)" {
  # Auto-close runs the lookup for every unlabelled issue (#357); a bare
  # startswith prefix would let issue 7 close on issue 70's merged MR.
  run bash -c '
    BOUCLE_PROJECT_ID="126561"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    glab() {
      case "$*" in
        *source_branch=*) printf "%s\n" "[]" ;;
        *merge_requests?state=merged*) printf "%s\n" "[{\"iid\":99,\"source_branch\":\"boucle/70-other\"},{\"iid\":12,\"source_branch\":\"boucle/7-fix\"}]" ;;
        *) printf "%s\n" "[]" ;;
      esac
    }
    source bin/forge/gitlab.sh
    forge_mr_lookup_by_branch "boucle/7" merged
  '
  assert_success
  assert_output "12"
}

# ── forge_pipeline_list_active (#271) ───────────────────────────────────
# Shared fixture: three status listings (created / pending / running) and a
# per-pipeline variable listing. 101 carries an issue webhook payload, 102 a
# note-on-issue payload, 103 a merge_request event, 104 BOUCLE_ISSUE, 105 a
# note on a merge request. All payloads use iid 415.
active_pipelines_fixture() {
  cat > "$tmp/run.sh" <<'SCRIPT'
BOUCLE_PROJECT_ID="126561"
BOUCLE_FORGE_HOST="gitlab.example.com"
PAYLOAD_ISSUE='{"object_kind":"issue","action":"open","object_attributes":{"iid":415,"title":"t"}}'
PAYLOAD_NOTE='{"object_kind":"note","object_attributes":{"noteable_type":"Issue","note":"hello"},"issue":{"iid":415}}'
PAYLOAD_MR='{"object_kind":"merge_request","object_attributes":{"iid":415,"source_branch":"boucle/415-slug"}}'
PAYLOAD_MR_NOTE='{"object_kind":"note","object_attributes":{"noteable_type":"MergeRequest","note":"x"},"merge_request":{"iid":415}}'
glab() {
  local path="" a
  for a in "$@"; do
    case "$a" in /projects/*) path="$a" ;; esac
  done
  printf "%s\n" "$path" >> "$TEST_LOG"
  case "$path" in
    *"/pipelines?status=created"*) printf '[{"id":101,"status":"created"}]\n' ;;
    *"/pipelines?status=pending"*) printf '[{"id":102,"status":"pending"},{"id":105,"status":"pending"}]\n' ;;
    *"/pipelines?status=running"*) printf '[{"id":103,"status":"running"},{"id":104,"status":"running"}]\n' ;;
    *"/pipelines/101/variables"*) jq -nc --arg v "$PAYLOAD_ISSUE" '[{key:"TRIGGER_PAYLOAD",value:$v,variable_type:"file"}]' ;;
    *"/pipelines/102/variables"*) jq -nc --arg v "$PAYLOAD_NOTE" '[{key:"TRIGGER_PAYLOAD",value:$v,variable_type:"file"}]' ;;
    *"/pipelines/103/variables"*) jq -nc --arg v "$PAYLOAD_MR" '[{key:"TRIGGER_PAYLOAD",value:$v,variable_type:"file"}]' ;;
    *"/pipelines/105/variables"*) jq -nc --arg v "$PAYLOAD_MR_NOTE" '[{key:"TRIGGER_PAYLOAD",value:$v,variable_type:"file"}]' ;;
    *"/pipelines/104/variables"*) printf '[{"key":"BOUCLE_ISSUE","value":"415"},{"key":"BOUCLE_ROLE","value":"triage"}]\n' ;;
    *) printf '[]\n' ;;
  esac
}
source bin/forge/gitlab.sh
forge_pipeline_list_active "${1:-415}" | jq -c 'sort_by(.id)'
SCRIPT
}

@test "gitlab forge_pipeline_list_active matches webhook pipelines by TRIGGER_PAYLOAD, never MR events (#271)" {
  # A webhook dispatch pipeline carries no BOUCLE_ISSUE — only the raw
  # event. The guard MUST still see it as in flight for the issue, and
  # MUST NOT mistake a merge_request event (or a note on one) for issue
  # work: MR iids are a different sequence.
  tmp=$(mktemp -d)
  LOG="$tmp/calls.log"
  active_pipelines_fixture
  run env TEST_LOG="$LOG" bash "$tmp/run.sh" 415
  assert_success
  assert_output '[{"id":101,"status":"created"},{"id":102,"status":"pending"},{"id":104,"status":"running"}]'
  rm -rf "$tmp"
}

@test "gitlab forge_pipeline_list_active lists created, pending and running pipelines (#271)" {
  tmp=$(mktemp -d)
  LOG="$tmp/calls.log"
  active_pipelines_fixture
  run env TEST_LOG="$LOG" bash "$tmp/run.sh" 415
  assert_success
  run grep -c "pipelines?status=" "$LOG"
  assert_output "3"
  run grep -q "pipelines?status=created" "$LOG"
  assert_success
  run grep -q "pipelines?status=pending" "$LOG"
  assert_success
  run grep -q "pipelines?status=running" "$LOG"
  assert_success
  rm -rf "$tmp"
}

@test "gitlab forge_pipeline_list_active returns [] for an issue no pipeline mentions (#271)" {
  tmp=$(mktemp -d)
  active_pipelines_fixture
  run env TEST_LOG="$tmp/calls.log" bash "$tmp/run.sh" 999
  assert_success
  assert_output '[]'
  rm -rf "$tmp"
}

@test "gitlab forge_issue_label_events reads the issue's resource label events (#271)" {
  tmp=$(mktemp -d)
  LOG="$tmp/calls.log"
  cat > "$tmp/run.sh" <<'SCRIPT'
BOUCLE_PROJECT_ID="126561"
BOUCLE_FORGE_HOST="gitlab.example.com"
glab() {
  local path="" a
  for a in "$@"; do
    case "$a" in /projects/*) path="$a" ;; esac
  done
  printf "%s\n" "$path" >> "$TEST_LOG"
  # Answered newest-first: the function must not depend on the API's
  # default order, since the doctor reads the newest add event with `last`.
  printf '%s\n' '[{"id":2,"action":"add","created_at":"2026-12-06T12:00:00.000Z","label":{"name":"boucle:triage"}},{"id":1,"action":"add","created_at":"2026-12-06T10:00:00.000Z","label":{"name":"boucle:triage"}}]'
}
source bin/forge/gitlab.sh
forge_issue_label_events 415 | jq -c 'map(.created_at)'
SCRIPT
  run env TEST_LOG="$LOG" bash "$tmp/run.sh"
  assert_success
  assert_output '["2026-12-06T10:00:00.000Z","2026-12-06T12:00:00.000Z"]'
  run grep -q "/projects/126561/issues/415/resource_label_events" "$LOG"
  assert_success
  rm -rf "$tmp"
}

# ── forge_issue_list_closed_recent ───────────────────────────────────────
# Related-issues discovery (#385) reads the project's recently closed issues
# in one request. GitLab's /issues endpoint already excludes merge requests.
# A failure prints [] AND returns non-zero so the caller can tell an outage
# from a project with no closed issues.

@test "gitlab forge_issue_list_closed_recent: one page, newest-created first, required fields" {
  tmp=$(mktemp -d)
  LOG="$tmp/calls.log"
  cat > "$tmp/run.sh" <<'SCRIPT'
set -euo pipefail
BOUCLE_PROJECT_ID="126561"
BOUCLE_FORGE_HOST="gitlab.example.com"
glab() {
  printf '%s\n' "$*" >> "$TEST_LOG"
  printf '%s\n' '[{"iid":30,"title":"Newest","description":"third","state":"closed","labels":["boucle:done"],"closed_at":"2026-12-03T10:00:00.000Z","web_url":"https://example.invalid/30"},{"iid":20,"title":"Middle","description":"second","state":"closed","labels":[],"closed_at":"2026-12-02T10:00:00.000Z"},{"iid":10,"title":"Oldest","description":"first","state":"closed","labels":["bug"],"closed_at":"2026-12-01T10:00:00.000Z"}]'
}
source bin/forge/gitlab.sh
forge_issue_list_closed_recent
SCRIPT
  run env TEST_LOG="$LOG" bash "$tmp/run.sh"
  assert_success
  result="$output"
  run jq -r 'length' <<< "$result"
  assert_output "3"
  run jq -cS '.[0]' <<< "$result"
  assert_output '{"closed_at":"2026-12-03T10:00:00.000Z","description":"third","iid":30,"labels":["boucle:done"],"state":"closed","title":"Newest"}'
  run jq -r '[.[] | has("iid") and has("title") and has("description") and has("state") and has("labels") and has("closed_at")] | all' <<< "$result"
  assert_output "true"
  run grep -c . "$LOG"
  assert_output "1"
  run grep -q "/projects/126561/issues?state=closed&per_page=100&order_by=created_at&sort=desc" "$LOG"
  assert_success
  rm -rf "$tmp"
}

@test "gitlab forge_issue_list_closed_recent: [] and a non-zero status on failure" {
  tmp=$(mktemp -d)
  cat > "$tmp/run.sh" <<'SCRIPT'
set -euo pipefail
BOUCLE_PROJECT_ID="126561"
BOUCLE_FORGE_HOST="gitlab.example.com"
case "$1" in
  exit) glab() { printf '[{"iid":1,"title":"t","description":"d","state":"closed","labels":[],"closed_at":null}]\n'; return 1; } ;;
  empty) glab() { :; } ;;
  object) glab() { printf '{"message":"500 Internal Server Error"}\n'; } ;;
  garbage) glab() { printf 'not json\n'; } ;;
esac
source bin/forge/gitlab.sh
rc=0
out=$(forge_issue_list_closed_recent) || rc=$?
printf '%s\n' "$out"
exit "$rc"
SCRIPT
  for mode in exit empty object garbage; do
    run bash "$tmp/run.sh" "$mode"
    assert_failure
    assert_output "[]"
  done
  rm -rf "$tmp"
}

# ── Issue lists: a JSON array on EVERY exit path (#434) ───────────────────
#
# glab api prints the response body on stdout even when it exits non-zero.
# The old `glab api … || echo "[]"` therefore appended "[]" AFTER an error
# body, and GitLab's throttle page is plain text: the stream handed to the
# caller was `Retry later[]`. jq died on it, and under `set -euo pipefail`
# the doctor died with jq's exit code on every full sweep.

@test "gitlab forge_issue_list_by_label: a throttled forge (plain-text body, non-zero exit) yields []" {
  run bash -c '
    set -euo pipefail
    BOUCLE_PROJECT_ID="122739"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    glab() { printf "Retry later"; echo "glab: 429 Too Many Requests (HTTP 429)" >&2; return 1; }
    source bin/forge/gitlab.sh
    forge_issue_list_by_label "boucle:human" opened 2>/dev/null
  '
  assert_success
  assert_output "[]"
}

@test "gitlab forge_issue_list_by_label: a degraded list says the forge reason on stderr" {
  # "[]" without a word is an empty project to every caller; the operator
  # must be able to tell a throttle from a project with no such issue.
  run bash -c '
    BOUCLE_PROJECT_ID="122739"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    glab() { printf "Retry later"; echo "glab: 429 Too Many Requests (HTTP 429)" >&2; return 1; }
    source bin/forge/gitlab.sh
    forge_issue_list_by_label "boucle:human" opened 2>&1 1>/dev/null
  '
  assert_output --partial "[boucle] skip:"
  assert_output --partial "boucle%3Ahuman"
  assert_output --partial "429"
}

@test "gitlab forge_issue_list_by_label: a JSON error object is not a list" {
  run bash -c '
    set -euo pipefail
    BOUCLE_PROJECT_ID="122739"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    glab() { printf "{\"message\":\"403 Forbidden\"}"; echo "glab: forbidden (HTTP 403)" >&2; return 1; }
    source bin/forge/gitlab.sh
    forge_issue_list_by_label "boucle:human" opened 2>/dev/null
  '
  assert_success
  assert_output "[]"
}

@test "gitlab forge_issue_list_by_label: a JSON error object with a zero glab exit is still not a list" {
  # The body decides, not the exit code: a proxy can hand back an error
  # document with a 2xx status.
  run bash -c '
    set -euo pipefail
    BOUCLE_PROJECT_ID="122739"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    glab() { printf "{\"message\":\"403 Forbidden\"}"; return 0; }
    source bin/forge/gitlab.sh
    forge_issue_list_by_label "boucle:human" opened 2>/dev/null
  '
  assert_success
  assert_output "[]"
}

@test "gitlab forge_issue_list_by_label: a valid list passes through untouched and silently" {
  run bash -c '
    set -euo pipefail
    BOUCLE_PROJECT_ID="122739"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    glab() { printf "[{\"iid\":129,\"labels\":[\"boucle:human\"]}]"; return 0; }
    source bin/forge/gitlab.sh
    forge_issue_list_by_label "boucle:human" opened 2>&1
  '
  assert_success
  assert_output '[{"iid":129,"labels":["boucle:human"]}]'
}

@test "gitlab forge_issue_list_all: a throttled forge yields [] without an error status" {
  run bash -c '
    set -euo pipefail
    BOUCLE_PROJECT_ID="122739"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    glab() { printf "Retry later"; return 1; }
    source bin/forge/gitlab.sh
    forge_issue_list_all opened 2>/dev/null
  '
  assert_success
  assert_output "[]"
}
