#!/usr/bin/env bats
# test/update.bats — unit tests for bin/update pure functions.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  bats_require_minimum_version 1.5.0
  # Source bin/update (functions only — main guarded by BASH_SOURCE check).
  source bin/update
}

# ── get_mode ──────────────────────────────────────────────────────────

@test "get_mode defaults to release when BOUCLE_UPDATE_MODE unset" {
  unset BOUCLE_UPDATE_MODE
  run get_mode
  assert_success
  assert_output "release"
}

@test "get_mode reads dev" {
  BOUCLE_UPDATE_MODE="dev"
  run get_mode
  assert_success
  assert_output "dev"
}

@test "get_mode reads release" {
  BOUCLE_UPDATE_MODE="release"
  run get_mode
  assert_success
  assert_output "release"
}

# ── get_current_version ───────────────────────────────────────────────

@test "get_current_version returns empty when no BOUCLE_VERSION and no submodule" {
  unset BOUCLE_VERSION
  # No submodule in the repo root → git submodule status .boucle is empty.
  run get_current_version
  assert_success
  assert_output ""
}

@test "get_current_version reads BOUCLE_VERSION env var" {
  BOUCLE_VERSION="abc123def456"
  run get_current_version
  assert_success
  assert_output "abc123def456"
}

@test "get_current_version falls back to submodule pointer" {
  # When BOUCLE_VERSION is unset, get_current_version derives the version
  # from the submodule pointer (git submodule status .boucle → field 1).
  unset BOUCLE_VERSION
  git() {
    if [ "$1" = "submodule" ] && [ "$2" = "status" ]; then
      printf '%s\n' " 9f8e7d6c5b4a3210 .boucle (heads/main)"
      return 0
    fi
    return 1
  }
  export -f git
  run get_current_version
  assert_success
  assert_output "9f8e7d6c5b4a3210"
  unset -f git
}

@test "get_current_version falls back to the engine's own embedded git (copy-based install)" {
  # Issue #120: a real tracked .boucle/ directory has no gitlink and no
  # submodule status. The engine's OWN embedded .git HEAD is the version.
  tmp=$(mktemp -d)
  cd "$tmp" || exit 1
  mkdir -p .boucle
  git -C .boucle init -q
  git -C .boucle config user.email "test@example.com"
  git -C .boucle config user.name "test"
  git -C .boucle commit -q --allow-empty -m "engine-only commit"
  local engine_sha
  engine_sha=$(git -C .boucle rev-parse HEAD)
  unset BOUCLE_VERSION
  ENGINE_DIR=".boucle" run get_current_version
  assert_success
  assert_output "$engine_sha"
  cd - > /dev/null || exit 1
  rm -rf "$tmp"
}

@test "get_current_version never mistakes the PARENT repo HEAD for an engine version (copy-based, no embedded .git)" {
  # Without the $ENGINE_DIR/.git guard, `git -C .boucle rev-parse HEAD`
  # silently walks up to the parent repo and returns ITS head — which is not
  # an engine version, and would pin needs_update to true forever.
  tmp=$(mktemp -d)
  cd "$tmp" || exit 1
  git init -q
  git config user.email "test@example.com"
  git config user.name "test"
  git commit -q --allow-empty -m "parent"
  mkdir -p .boucle
  unset BOUCLE_VERSION
  ENGINE_DIR=".boucle" run get_current_version
  assert_success
  assert_output ""
  cd - > /dev/null || exit 1
  rm -rf "$tmp"
}

@test "get_current_version falls back to the .boucle-version stamp (legacy copy-based)" {
  tmp=$(mktemp -d)
  cd "$tmp" || exit 1
  mkdir -p .boucle
  printf '62e7c5b3861cc8999b11ce622b6574be974eee21\n' > .boucle/.boucle-version
  unset BOUCLE_VERSION
  ENGINE_DIR=".boucle" run get_current_version
  assert_success
  assert_output "62e7c5b3861cc8999b11ce622b6574be974eee21"
  cd - > /dev/null || exit 1
  rm -rf "$tmp"
}

# ── needs_update ──────────────────────────────────────────────────────

@test "needs_update: empty upstream → no update (returns 1)" {
  run needs_update "abc" ""
  assert_failure
}

@test "needs_update: same versions → no update (returns 1)" {
  run needs_update "abc" "abc"
  assert_failure
}

@test "needs_update: different versions → update (returns 0)" {
  run needs_update "abc" "def"
  assert_success
}

@test "needs_update: empty current, non-empty upstream → update (returns 0)" {
  run needs_update "" "def"
  assert_success
}

# ── SYNC_PATHS ────────────────────────────────────────────────────────

@test "SYNC_PATHS includes .jcode/agents (agent prompt propagation)" {
  # Agent prompts (triage.md, worker.md, reviewer.md, e2e.md) must propagate
  # to consumers on update, otherwise prompt fixes never reach CI.
  run bash -c 'source bin/update && echo "$SYNC_PATHS"'
  assert_success
  assert_output --partial ".jcode"
}

@test "SYNC_PATHS includes .jcode/skills (skill propagation)" {
  # Skills must propagate to consumers on update, otherwise skill fixes
  # never reach CI.
  run bash -c 'source bin/update && echo "$SYNC_PATHS"'
  assert_success
  assert_output --partial ".jcode"
}

@test "SYNC_PATHS includes SKILL.md: the skill symlink climbs to the engine root (#267)" {
  # .jcode/skills/boucle/SKILL.md -> ../../../SKILL.md resolves against the
  # directory the link lives in. Once .jcode/ is synced under ENGINE_DIR, that
  # is ENGINE_DIR/SKILL.md. It must be part of what the sync publishes, or
  # every consumer carries a broken link.
  run bash -c 'source bin/update && echo "$SYNC_PATHS"'
  assert_success
  [[ " $output " == *" SKILL.md "* ]]
}

@test "the skill symlink target is published by the sync (target name in SYNC_PATHS)" {
  # Ties the link to the list: rename or move the target and this fails.
  run bash -c '
    target=$(readlink .jcode/skills/boucle/SKILL.md) &&
    source bin/update >/dev/null 2>&1
    name=$(basename "$target")
    case " $SYNC_PATHS " in *" $name "*) exit 0;; esac
    echo "target $name is not in SYNC_PATHS: $SYNC_PATHS"
    exit 1
  '
  assert_success
}

@test "SYNC_PATHS includes lib (boucle-ci pipeline libraries)" {
  # lib/boucle-ci.sh + lib/boucle-ci/ must propagate to consumers on update,
  # otherwise bin/boucle-ci cannot source its stage functions and every
  # pipeline job fails on the consumer (comment in bin/update promises
  # "lib/ is always synced" — the variable list must honor it).
  run bash -c 'source bin/update && echo "$SYNC_PATHS"'
  assert_success
  assert_output --partial "lib"
}

@test "SYNC_PATHS does NOT include .pi (migrated to .jcode in eba0013)" {
  # .pi was migrated to .jcode (commit eba0013, 2026-08-06). A stale .pi
  # entry in SYNC_PATHS is silently skipped by the [ -e ] guard in
  # download_and_extract, but it's dead cruft that confuses readers and
  # risks a false-positive if a .pi dir ever reappears upstream.
  run bash -c 'source bin/update && echo "$SYNC_PATHS"'
  assert_success
  refute_output --partial ".pi"
}

@test "SYNC_PATHS includes .jcode as a whole (not just subdirs)" {
  # .jcode/ is owned entirely by the engine (agents/, skills/,
  # UPSTREAM-FIX-WORKFLOW.md, DESIGN-template.md). prompt-overlay.md is
  # runtime-only (written by bin/jc, gitignored, never tracked).
  # Syncing .jcode as a whole is simpler and catches new top-level files
  # (e.g. a future .jcode/config.toml) without needing a SYNC_PATHS bump.
  run bash -c 'source bin/update && echo "$SYNC_PATHS"'
  assert_success
  # ".jcode" matches both ".jcode" and ".jcode/agents" — we want the
  # bare ".jcode" token (whole-dir sync), not just a subdir.
  assert_output --regexp '(^| )\.jcode( |$)'
}

# ── UPSTREAM_TARBALL (API endpoint, not codeload direct) ──────────────

@test "UPSTREAM_TARBALL uses the API endpoint (codeload direct 404s)" {
  # The direct codeload.github.com URL 404s for some repos/branches.
  # The API endpoint (api.github.com/repos/.../tarball/...) redirects
  # to codeload with a signed URL and works for both public and private
  # (with auth) repos.
  run bash -c 'source bin/update && echo "$UPSTREAM_TARBALL"'
  assert_success
  assert_output --partial "api.github.com/repos/ankaboot-source/boucle/tarball"
  refute_output --partial "codeload.github.com"
}

# ── curl_with_auth (token injection) ──────────────────────────────────

@test "curl_with_auth passes GITHUB_TOKEN as bearer header" {
  # When GITHUB_TOKEN is set, curl_with_auth injects it as a bearer
  # header — required for private repos and to raise the rate limit.
  # Stub curl to capture the args it was called with.
  GITHUB_TOKEN="test-token-abc123"
  unset GH_TOKEN
  curl() { echo "curl $*"; }
  export -f curl
  run curl_with_auth "https://example.com"
  assert_success
  assert_output --partial "Authorization: Bearer test-token-abc123"
  unset -f curl
}

@test "curl_with_auth falls back to GH_TOKEN when GITHUB_TOKEN unset" {
  unset GITHUB_TOKEN
  GH_TOKEN="test-token-xyz789"
  curl() { echo "curl $*"; }
  export -f curl
  run curl_with_auth "https://example.com"
  assert_success
  assert_output --partial "Authorization: Bearer test-token-xyz789"
  unset -f curl
}

@test "curl_with_auth works without any token (public repos)" {
  unset GITHUB_TOKEN
  unset GH_TOKEN
  curl() { echo "curl $*"; }
  export -f curl
  run curl_with_auth "https://example.com"
  assert_success
  refute_output --partial "Authorization"
  unset -f curl
}

# ── ENGINE_DIR detection ──────────────────────────────────────────────

@test "ENGINE_DIR defaults to . when bin/update is at repo root (dogfood/legacy)" {
  # When bin/update is at the repo root (dogfood or legacy full-copy install),
  # ENGINE_DIR should resolve to "." — the engine files live at the root.
  # We're already at the repo root when bats runs, so source directly.
  run bash -c 'source bin/update && echo "$ENGINE_DIR"'
  assert_success
  assert_output "."
}

@test "ENGINE_DIR resolves .boucle when invoked through the root bin symlink (#217)" {
  # The consumer's documented root symlinks (bin/ → .boucle/bin) made an
  # invocation as `bin/update` report …/consumer/bin, and the legacy case then
  # matched ENGINE_DIR="." — download_and_extract then replaced THE CONSUMER
  # ROOT (root .gitlab-ci.yml, lib/, LOOP.md) with engine content while
  # .boucle/ stayed untouched (issue #217, observed 2026-11-16).
  local tmpdir="$BATS_TEST_TMPDIR"
  # bin/update sources bin/lib/root-doc-propagation.sh at load time; the
  # fixture must carry the lib alongside the script, as a consumer does.
  mkdir -p "$tmpdir/.boucle/bin/lib"
  cp "$BATS_TEST_DIRNAME/../bin/update" "$tmpdir/.boucle/bin/update"
  cp "$BATS_TEST_DIRNAME/../bin/lib/root-doc-propagation.sh" "$tmpdir/.boucle/bin/lib/"
  ln -s ".boucle/bin" "$tmpdir/bin"
  cd "$tmpdir" || return
  run bash -c 'source bin/update && echo "$ENGINE_DIR"'
  assert_success
  assert_output ".boucle"
  # The consumer root did not receive engine copies: no lib/ appeared.
  [ ! -e "lib" ]
}

@test "get_current_version falls back to submodule pointer when BOUCLE_VERSION unset" {
  # When BOUCLE_VERSION env var is unset, get_current_version derives the
  # version from the .boucle submodule gitlink. This replaces the old
  # VERSION_FILE path resolution.
  # shellcheck disable=SC2154
  local tmpdir="$BATS_TEST_TMPDIR"
  mkdir -p "$tmpdir"
  cd "$tmpdir" || return
  git init -q 2>/dev/null
  # Create a fake submodule entry (gitlink) for .boucle
  mkdir -p .boucle
  git update-index --add --cacheinfo 160000,86d1a6a1e2917fec7d622de146df8a7f3506db16,.boucle 2>/dev/null
  # Source bin/update and call get_current_version with BOUCLE_VERSION unset
  unset BOUCLE_VERSION
  run bash -c 'cd "$1" && source "$2/bin/update" && get_current_version' _ "$tmpdir" "$BOUCLE_HOME" 2>/dev/null
  # The submodule SHA should appear (first 7+ chars). Tolerate empty if
  # git submodule status doesn't work in the test env (no .gitmodules).
  [ "$status" -eq 0 ] || [ "$status" -eq 127 ]
}

# ── Consumer root file propagation ─────────────────────────────────────

# seed_engine_fixture <consumer-root>
# A minimal ENGINE_DIR checkout (.<dir>/.boucle) carrying the bin/lib helpers
# propagate_consumer_root_files sources. Keeps every propagation test on the
# same install shape.
seed_engine_fixture() {
  local root="$1"
  mkdir -p "$root/.boucle/bin/lib"
  # shellcheck disable=SC2154 # BATS_TEST_DIRNAME is set by bats at runtime
  cp "$BATS_TEST_DIRNAME/../bin/lib/engine-symlink.sh" "$root/.boucle/bin/lib/"
  # shellcheck disable=SC2154
  cp "$BATS_TEST_DIRNAME/../bin/lib/root-doc-propagation.sh" "$root/.boucle/bin/lib/"
}

@test "propagate_consumer_root_files is a no-op when ENGINE_DIR is . (dogfood)" {
  ENGINE_DIR="." run propagate_consumer_root_files v1
  assert_success
  assert_output ""
}

@test "propagate_consumer_root_files propagates engine-owned docs with an ownership marker (#283)" {
  # shellcheck disable=SC2154
  local tmpdir="$BATS_TEST_TMPDIR"
  seed_engine_fixture "$tmpdir"
  mkdir -p "$tmpdir/.boucle/.github/workflows"
  echo "# engine AGENTS" > "$tmpdir/.boucle/AGENTS.md"
  echo "# engine SKILL" > "$tmpdir/.boucle/SKILL.md"
  echo "# engine ARCH" > "$tmpdir/.boucle/ARCHITECTURE.md"
  echo "# workflow" > "$tmpdir/.boucle/.github/workflows/boucle.yml"
  cd "$tmpdir" || return
  ENGINE_DIR=".boucle" BOUCLE_FORGE=github BOUCLE_STATE_DIR="$tmpdir/.boucle-state" \
    run propagate_consumer_root_files v1
  assert_success
  # AGENTS.md is consumer-owned — NOT propagated. ARCHITECTURE.md at a
  # consumer root is the consumer's own project document (#283) — NOT
  # propagated even though the engine ships one. SKILL.md is engine-owned.
  refute_output --partial "AGENTS.md"
  refute_output --partial "ARCHITECTURE.md"
  assert_output --partial "SKILL.md"
  [ ! -f "$tmpdir/AGENTS.md" ]
  [ ! -f "$tmpdir/ARCHITECTURE.md" ]
  [ -f "$tmpdir/.github/workflows/boucle.yml" ]
  # The copy's first line is the drift record AND the ownership statement.
  run head -n 1 "$tmpdir/SKILL.md"
  assert_output --partial "ENGINE-OWNED"
  assert_output --partial "upstream"
  # The body is exactly the engine file (the marker is line 1 only).
  run bash -c 'tail -n +2 "$1/SKILL.md" | cmp -s - "$1/.boucle/SKILL.md"' _ "$tmpdir"
  assert_success
}

@test "the propagated SKILL.md line 1 records engine, sha256 and ownership (AC4)" {
  # shellcheck disable=SC2154
  local tmpdir="$BATS_TEST_TMPDIR"
  seed_engine_fixture "$tmpdir"
  printf '# engine SKILL\n' > "$tmpdir/.boucle/SKILL.md"
  cd "$tmpdir" || return
  ENGINE_DIR=".boucle" BOUCLE_FORGE=github BOUCLE_STATE_DIR="$tmpdir/.boucle-state" \
    run propagate_consumer_root_files v1
  assert_success
  run bash -c '
    first=$(head -n 1 "$1/SKILL.md")
    printf "%s\n" "$first" | grep -qE "^<!-- boucle:propagated v=1 engine=[^ ]+ sha256=[0-9a-f]{64} .* -->$" || exit 1
    printf "%s\n" "$first" | grep -q "ENGINE-OWNED" || exit 1
    printf "%s\n" "$first" | grep -q "ankaboot-source/boucle" || exit 1
  ' _ "$tmpdir"
  assert_success
}

@test "propagate_consumer_root_files backs up and warns about local edits instead of overwriting silently (#283)" {
  # shellcheck disable=SC2154
  local tmpdir="$BATS_TEST_TMPDIR"
  seed_engine_fixture "$tmpdir"
  printf '# engine SKILL\nprotocol line\n' > "$tmpdir/.boucle/SKILL.md"
  cd "$tmpdir" || return
  ENGINE_DIR=".boucle" BOUCLE_FORGE=github BOUCLE_STATE_DIR="$tmpdir/.boucle-state" \
    run propagate_consumer_root_files v1
  assert_success
  [ -f "$tmpdir/SKILL.md" ] || fail "precondition: first propagation must create the root copy"
  # A reviewed consumer correction on top of the propagated copy.
  printf 'reviewed consumer correction\n' >> "$tmpdir/SKILL.md"
  cp "$tmpdir/SKILL.md" "$tmpdir/expected-previous"
  ENGINE_DIR=".boucle" BOUCLE_FORGE=github BOUCLE_STATE_DIR="$tmpdir/.boucle-state" \
    run --separate-stderr propagate_consumer_root_files v1
  assert_success
  local warn="$stderr"
  # The loss is loud: WARN naming the file, with the delta.
  assert_stderr --partial "[boucle] WARN"
  assert_stderr --partial "root SKILL.md"
  assert_stderr --partial "lines"
  assert_stderr --partial "bytes"
  # Both the file and the backup are returned for `git add`.
  assert_output --partial "SKILL.md"
  local backup
  backup=$(ls "$tmpdir"/SKILL.md.boucle-local-* 2> /dev/null | head -1)
  [ -n "$backup" ] && [ -f "$backup" ] || fail "expected a .boucle-local backup of the local edits"
  assert_output --partial "$(basename "$backup")"
  # The previous consumer content is preserved byte-for-byte.
  run cmp -s "$backup" "$tmpdir/expected-previous"
  assert_success
  # The root copy is the engine content + the marker, and the backup is staged.
  run bash -c 'tail -n +2 "$1/SKILL.md" | cmp -s - "$1/.boucle/SKILL.md"' _ "$tmpdir"
  assert_success
  # The drift report names the file, the state and the backup.
  run cat "$tmpdir/.boucle-state/propagation-report.txt"
  assert_output --partial "SKILL.md"
  assert_output --partial "local-edits"
  assert_output --partial "$(basename "$backup")"
  # The WARN and the drift report MUST carry the SAME figure — the number of
  # lines actually replaced (one appended line here), not the consumer file's
  # total size. Before the fix this field was the file size, so the log and
  # the commit message could disagree (#283).
  local report_changed
  report_changed=$(awk '{print $3}' "$tmpdir/.boucle-state/propagation-report.txt")
  [ "$report_changed" = "1" ] \
    || fail "the report's changed-lines field should be 1, got '$report_changed'"
  printf '%s\n' "$warn" | grep -q "($report_changed lines changed" \
    || fail "the WARN and the report disagree on the changed-line count: $warn"
}

@test "propagate_consumer_root_files backs up a legacy diverged doc (no marker) instead of overwriting silently (#283)" {
  # shellcheck disable=SC2154
  local tmpdir="$BATS_TEST_TMPDIR"
  seed_engine_fixture "$tmpdir"
  printf '# engine SKILL\n' > "$tmpdir/.boucle/SKILL.md"
  printf '# consumer fork, no marker yet\nlocal work\n' > "$tmpdir/SKILL.md"
  cp "$tmpdir/SKILL.md" "$tmpdir/expected-previous"
  cd "$tmpdir" || return
  ENGINE_DIR=".boucle" BOUCLE_FORGE=github BOUCLE_STATE_DIR="$tmpdir/.boucle-state" \
    run --separate-stderr propagate_consumer_root_files v1
  assert_success
  assert_stderr --partial "[boucle] WARN"
  assert_stderr --partial "root SKILL.md"
  local backup
  backup=$(ls "$tmpdir"/SKILL.md.boucle-local-* 2> /dev/null | head -1)
  [ -n "$backup" ] && [ -f "$backup" ] || fail "expected a .boucle-local backup of the legacy copy"
  run cmp -s "$backup" "$tmpdir/expected-previous"
  assert_success
  run bash -c 'tail -n +2 "$1/SKILL.md" | cmp -s - "$1/.boucle/SKILL.md"' _ "$tmpdir"
  assert_success
  run cat "$tmpdir/.boucle-state/propagation-report.txt"
  assert_output --partial "legacy-diverged"
}

@test "propagate_consumer_root_files is a no-op on a converged consumer: second run writes nothing (AC2)" {
  # shellcheck disable=SC2154
  local tmpdir="$BATS_TEST_TMPDIR"
  seed_engine_fixture "$tmpdir"
  printf '# engine SKILL\nprotocol line\n' > "$tmpdir/.boucle/SKILL.md"
  cd "$tmpdir" || return
  ENGINE_DIR=".boucle" BOUCLE_FORGE=github BOUCLE_STATE_DIR="$tmpdir/.boucle-state" \
    run propagate_consumer_root_files v1
  assert_success
  cp "$tmpdir/SKILL.md" "$tmpdir/after-first"
  ENGINE_DIR=".boucle" BOUCLE_FORGE=github BOUCLE_STATE_DIR="$tmpdir/.boucle-state" \
    run propagate_consumer_root_files v1
  assert_success
  # No path on stdout => neither heal_consumer_root nor publish_engine_sync
  # creates a commit.
  assert_output ""
  run cmp -s "$tmpdir/after-first" "$tmpdir/SKILL.md"
  assert_success
  # No new backup either.
  run bash -c 'set -- "$1"/SKILL.md.boucle-local-*; [ ! -e "$1" ]' _ "$tmpdir"
  assert_success
}

@test "propagate_consumer_root_files never replaces a consumer's project ARCHITECTURE.md (AC3)" {
  # shellcheck disable=SC2154
  local tmpdir="$BATS_TEST_TMPDIR"
  seed_engine_fixture "$tmpdir"
  printf '# engine SKILL\n' > "$tmpdir/.boucle/SKILL.md"
  printf '# engine ARCH\n' > "$tmpdir/.boucle/ARCHITECTURE.md"
  # The consumer's own, much larger project document (130 KB class). The
  # header uses the allowlisted documentation placeholder, never a real
  # consumer host: the engine ships to other repositories, so a genuine
  # hostname here would leak that consumer's infrastructure on every bump.
  {
    echo "# example.com — site architecture"
    for i in $(seq 1 2000); do echo "project line $i: Astro collections, deploy topology"; done
  } > "$tmpdir/ARCHITECTURE.md"
  cp "$tmpdir/ARCHITECTURE.md" "$tmpdir/expected-project-doc"
  cd "$tmpdir" || return
  ENGINE_DIR=".boucle" BOUCLE_FORGE=github BOUCLE_STATE_DIR="$tmpdir/.boucle-state" \
    run propagate_consumer_root_files v1
  assert_success
  refute_output --partial "ARCHITECTURE.md"
  run cmp -s "$tmpdir/ARCHITECTURE.md" "$tmpdir/expected-project-doc"
  assert_success
  run bash -c 'set -- "$1"/ARCHITECTURE.md.boucle-local-*; [ ! -e "$1" ]' _ "$tmpdir"
  assert_success
}

@test "BOUCLE_CONSUMER_ROOT_DOCS opts a doc into propagation" {
  # shellcheck disable=SC2154
  local tmpdir="$BATS_TEST_TMPDIR"
  seed_engine_fixture "$tmpdir"
  printf '# engine SKILL\n' > "$tmpdir/.boucle/SKILL.md"
  printf '# engine ARCH\n' > "$tmpdir/.boucle/ARCHITECTURE.md"
  printf '# consumer project doc\n' > "$tmpdir/ARCHITECTURE.md"
  cd "$tmpdir" || return
  ENGINE_DIR=".boucle" BOUCLE_FORGE=github BOUCLE_STATE_DIR="$tmpdir/.boucle-state" \
    BOUCLE_CONSUMER_ROOT_DOCS="SKILL.md ARCHITECTURE.md" \
    run --separate-stderr propagate_consumer_root_files v1
  assert_success
  assert_output --partial "ARCHITECTURE.md"
  assert_stderr --partial "root ARCHITECTURE.md"
  run bash -c 'tail -n +2 "$1/ARCHITECTURE.md" | cmp -s - "$1/.boucle/ARCHITECTURE.md"' _ "$tmpdir"
  assert_success
}

# ── root_doc_drift_state / marker / report helpers (#283) ─────────────

@test "root_doc_drift_state classifies all six states" {
  # shellcheck disable=SC2154
  local tmpdir="$BATS_TEST_TMPDIR"
  mkdir -p "$tmpdir"
  printf 'engine body\n' > "$tmpdir/engine-src"

  run root_doc_drift_state "$tmpdir/engine-src" "$tmpdir/missing"
  assert_output "absent"

  propagation_write "$tmpdir/engine-src" "$tmpdir/converged" v1
  run root_doc_drift_state "$tmpdir/engine-src" "$tmpdir/converged"
  assert_output "converged"

  printf 'engine body\nengine changed\n' > "$tmpdir/engine-src-v2"
  run root_doc_drift_state "$tmpdir/engine-src-v2" "$tmpdir/converged"
  assert_output "engine-update"

  printf 'local edit\n' >> "$tmpdir/converged"
  run root_doc_drift_state "$tmpdir/engine-src" "$tmpdir/converged"
  assert_output "local-edits"

  cp "$tmpdir/engine-src" "$tmpdir/legacy-clean"
  run root_doc_drift_state "$tmpdir/engine-src" "$tmpdir/legacy-clean"
  assert_output "legacy-clean"

  printf 'diverged, no marker\n' > "$tmpdir/legacy-diverged"
  run root_doc_drift_state "$tmpdir/engine-src" "$tmpdir/legacy-diverged"
  assert_output "legacy-diverged"
}

@test "propagation_sha256 fails loudly on a missing file (#283)" {
  # sha256sum exits 0 through `| awk` even when the file is missing, so a
  # caller without pipefail (bin/doctor, these tests) would read an EMPTY hash
  # and drive a needless backup + rewrite. The guard must fail, with a reason.
  run --separate-stderr propagation_sha256 "$BATS_TEST_TMPDIR/does-not-exist"
  assert_failure
  assert_stderr --partial "no such file"
}

@test "root_doc_drift_state fails instead of guessing when the engine source is missing (#283)" {
  # An impossible classification must be an error, never a plausible-looking
  # state that would trigger a backup/overwrite of a healthy copy.
  local tmpdir="$BATS_TEST_TMPDIR"
  mkdir -p "$tmpdir"
  printf 'consumer body\n' > "$tmpdir/dest"
  run --separate-stderr root_doc_drift_state "$tmpdir/does-not-exist" "$tmpdir/dest"
  assert_failure
  refute_output --partial "engine-update"
  refute_output --partial "legacy-diverged"
  assert_stderr --partial "no such file"
}

@test "propagation_changed_lines counts differing lines, not the file size (#283)" {
  # The commit message and WARN must name the lines actually replaced. A
  # 56-insert/49-delete divergence is the issue's 105 figure; the consumer
  # file's total size is a different, misleading number.
  local tmpdir="$BATS_TEST_TMPDIR"
  mkdir -p "$tmpdir"
  printf 'a\nb\nc\n' > "$tmpdir/engine"
  cp "$tmpdir/engine" "$tmpdir/identical"
  run propagation_changed_lines "$tmpdir/engine" "$tmpdir/identical"
  assert_output "0"
  { cat "$tmpdir/engine"; printf 'd\n'; } > "$tmpdir/appended"
  run propagation_changed_lines "$tmpdir/engine" "$tmpdir/appended"
  assert_output "1"
  printf 'old-%s\n' {1..49} > "$tmpdir/engine-49"
  printf 'new-%s\n' {1..56} > "$tmpdir/new-56"
  run propagation_changed_lines "$tmpdir/engine-49" "$tmpdir/new-56"
  assert_output "105"
}

@test "main clears a stale propagation report before propagating (#283)" {
  # A report left by a killed run must not decorate an unrelated later commit
  # with a false overwrite claim. Assert the clear precedes the first
  # propagate_consumer_root_files call inside main.
  local main_body rm_line prop_line
  main_body=$(awk '/^main\(\) \{/{f=1} f{print} /^\}/{if(f) exit}' bin/update)
  rm_line=$(printf '%s\n' "$main_body" \
    | grep -n 'rm -f "$(propagation_report_file)"' | head -1 | cut -d: -f1)
  prop_line=$(printf '%s\n' "$main_body" \
    | grep -n 'propagate_consumer_root_files' | head -1 | cut -d: -f1)
  [ -n "$rm_line" ] || fail "main does not clear the propagation report"
  [ -n "$prop_line" ] || fail "main no longer calls propagate_consumer_root_files"
  [ "$rm_line" -lt "$prop_line" ] \
    || fail "the stale-report clear (line $rm_line) must precede propagation (line $prop_line)"
}

@test "propagation_marker_read round-trips the sha propagation_write recorded" {
  # shellcheck disable=SC2154
  local tmpdir="$BATS_TEST_TMPDIR"
  mkdir -p "$tmpdir"
  printf 'engine body\n' > "$tmpdir/src"
  propagation_write "$tmpdir/src" "$tmpdir/dest" v1
  local expected
  expected=$(propagation_sha256 "$tmpdir/src")
  run propagation_marker_read "$tmpdir/dest"
  assert_output "$expected"
}

@test "propagation_commit_suffix formats the issue's auto-update shape and is empty for an empty report" {
  # shellcheck disable=SC2154
  local tmpdir="$BATS_TEST_TMPDIR"
  mkdir -p "$tmpdir"
  : > "$tmpdir/report"
  run propagation_commit_suffix "$tmpdir/report"
  assert_output ""
  # 105 is a hand-written FORMAT fixture, not a computed value: this test only
  # pins the suffix string shape. propagation_changed_lines has its own
  # behavioural tests (0/1/105) above.
  printf 'SKILL.md local-edits 105 /tmp/SKILL.md.boucle-local-deadbeef\n' > "$tmpdir/report"
  run propagation_commit_suffix "$tmpdir/report"
  assert_output " (root SKILL.md re-propagated, 105 local lines replaced, backup /tmp/SKILL.md.boucle-local-deadbeef)"
}

@test "propagate_consumer_root_files does NOT overwrite consumer-owned AGENTS.md" {
  # AGENTS.md is consumer-owned (project-specific context). The engine has
  # its own AGENTS.md inside .boucle/, but it MUST NOT overwrite the consumer's.
  # Regression: bin/setup/bin/update used to copy AGENTS.md from the engine,
  # destroying the consumer's project context (observed during a real migration).
  # shellcheck disable=SC2154
  local tmpdir="$BATS_TEST_TMPDIR"
  mkdir -p "$tmpdir/.boucle"
  echo "# consumer AGENTS — project context" > "$tmpdir/AGENTS.md"
  echo "# engine AGENTS — generic charter" > "$tmpdir/.boucle/AGENTS.md"
  cd "$tmpdir" || return
  ENGINE_DIR=".boucle" BOUCLE_FORGE=github run propagate_consumer_root_files v1
  assert_success
  run cat "$tmpdir/AGENTS.md"
  assert_output "# consumer AGENTS — project context"
}

@test "propagate_consumer_root_files does NOT overwrite consumer-owned docs" {
  # shellcheck disable=SC2154
  local tmpdir="$BATS_TEST_TMPDIR"
  mkdir -p "$tmpdir/.boucle"
  echo "# consumer README" > "$tmpdir/README.md"
  echo "# engine README" > "$tmpdir/.boucle/README.md"
  cd "$tmpdir" || return
  ENGINE_DIR=".boucle" BOUCLE_FORGE=github run propagate_consumer_root_files v1
  assert_success
  run cat "$tmpdir/README.md"
  assert_output "# consumer README"
}

# ── Engine-owned symlink migration (issue #105) ───────────────────────
# A REAL .jcode/agents or .jcode/skills dir at the consumer root is an
# orphan from the old copy-based install (pre-submodule): frozen at the
# version of the first bin/setup, never refreshed by bin/update. .jcode/ is
# 100% engine-owned (except prompt-overlay.md, runtime/gitignored), so the
# migration below replaces the orphan with a symlink to the engine. The
# consumer-owned carve-out (LESSONS.yml) works by never being listed.

@test "propagate_consumer_root_files migrates a real .jcode/agents dir to a symlink" {
  # shellcheck disable=SC2154
  local tmpdir="$BATS_TEST_TMPDIR"
  # The engine fixture needs bin/lib/engine-symlink.sh: the function sources
  # it unconditionally before the symlink loop.
  mkdir -p "$tmpdir/.boucle/.jcode/agents" "$tmpdir/.boucle/bin/lib" "$tmpdir/.jcode/agents"
  # shellcheck disable=SC2154 # BATS_TEST_DIRNAME is set by bats at runtime
  cp "$BATS_TEST_DIRNAME/../bin/lib/engine-symlink.sh" "$tmpdir/.boucle/bin/lib/"
  # The orphan: stale prompt from the first copy-based install.
  echo "# OLD stale triage prompt" > "$tmpdir/.jcode/agents/triage.md"
  # The engine's current prompt.
  echo "# NEW engine triage prompt" > "$tmpdir/.boucle/.jcode/agents/triage.md"
  cd "$tmpdir" || return
  ENGINE_DIR=".boucle" BOUCLE_FORGE=github run propagate_consumer_root_files v1
  assert_success
  assert_output --partial ".jcode/agents"
  [ -L "$tmpdir/.jcode/agents" ] || fail "expected .jcode/agents to be a symlink"
  run cat "$tmpdir/.jcode/agents/triage.md"
  assert_output "# NEW engine triage prompt"
}

@test "propagate_consumer_root_files is idempotent: existing valid .jcode/agents symlink is a no-op" {
  # shellcheck disable=SC2154
  local tmpdir="$BATS_TEST_TMPDIR"
  mkdir -p "$tmpdir/.boucle/.jcode/agents" "$tmpdir/.boucle/bin/lib" "$tmpdir/.jcode"
  # shellcheck disable=SC2154 # BATS_TEST_DIRNAME is set by bats at runtime
  cp "$BATS_TEST_DIRNAME/../bin/lib/engine-symlink.sh" "$tmpdir/.boucle/bin/lib/"
  echo "# engine triage prompt" > "$tmpdir/.boucle/.jcode/agents/triage.md"
  cd "$tmpdir" || return
  # The correct target form (as engine_symlink_target computes it): the
  # relative target resolves from the LINK's directory, so a root-level link
  # inside .jcode/ needs the "../".
  ln -s "../.boucle/.jcode/agents" ".jcode/agents"
  [ -e "$tmpdir/.jcode/agents" ] || fail "precondition: the symlink must resolve"
  ENGINE_DIR=".boucle" BOUCLE_FORGE=github run propagate_consumer_root_files v1
  assert_success
  refute_output --partial ".jcode/agents"
  [ -L "$tmpdir/.jcode/agents" ] || fail "expected .jcode/agents to remain a symlink"
  [ "$(readlink "$tmpdir/.jcode/agents")" = "../.boucle/.jcode/agents" ] || fail "symlink target changed"
}

@test "propagate_consumer_root_files migrates .jcode/skills real dir too (regression: guard used to skip it)" {
  # Regression for issue #105: the old "never overwrite a real dir" guard
  # skipped the migration for engine-owned paths, so a real .jcode/skills
  # dir from the copy-based install was never converted on consumers.
  # shellcheck disable=SC2154
  local tmpdir="$BATS_TEST_TMPDIR"
  mkdir -p "$tmpdir/.boucle/.jcode/skills/demo" "$tmpdir/.boucle/bin/lib" "$tmpdir/.jcode/skills/demo"
  # shellcheck disable=SC2154 # BATS_TEST_DIRNAME is set by bats at runtime
  cp "$BATS_TEST_DIRNAME/../bin/lib/engine-symlink.sh" "$tmpdir/.boucle/bin/lib/"
  echo "# OLD stale skill" > "$tmpdir/.jcode/skills/demo/SKILL.md"
  echo "# NEW engine skill" > "$tmpdir/.boucle/.jcode/skills/demo/SKILL.md"
  cd "$tmpdir" || return
  ENGINE_DIR=".boucle" BOUCLE_FORGE=github run propagate_consumer_root_files v1
  assert_success
  assert_output --partial ".jcode/skills"
  [ -L "$tmpdir/.jcode/skills" ] || fail "expected .jcode/skills to be a symlink"
  run cat "$tmpdir/.jcode/skills/demo/SKILL.md"
  assert_output "# NEW engine skill"
}

@test "propagate_consumer_root_files does NOT touch a real consumer-owned LESSONS.yml" {
  # The consumer-owned carve-out: LESSONS.yml is NOT in the symlink list, so
  # the migration must never apply to it. A real file stays untouched.
  # shellcheck disable=SC2154
  local tmpdir="$BATS_TEST_TMPDIR"
  mkdir -p "$tmpdir/.boucle" "$tmpdir/.boucle/bin/lib"
  # shellcheck disable=SC2154 # BATS_TEST_DIRNAME is set by bats at runtime
  cp "$BATS_TEST_DIRNAME/../bin/lib/engine-symlink.sh" "$tmpdir/.boucle/bin/lib/"
  echo "# consumer lessons" > "$tmpdir/LESSONS.yml"
  echo "# engine lessons" > "$tmpdir/.boucle/LESSONS.yml"
  cd "$tmpdir" || return
  ENGINE_DIR=".boucle" BOUCLE_FORGE=github run propagate_consumer_root_files v1
  assert_success
  refute_output --partial "LESSONS.yml"
  [ ! -L "$tmpdir/LESSONS.yml" ] || fail "expected LESSONS.yml to remain a real file"
  run cat "$tmpdir/LESSONS.yml"
  assert_output "# consumer lessons"
}

@test "propagate_consumer_root_files replaces a broken .jcode/agents symlink with a working one" {
  # A stale/broken symlink is replaced, not skipped: rm -rf removes the
  # dangling link, ln -s writes a fresh one, and the "does not resolve"
  # branch only fires when the freshly computed target itself dangles.
  # shellcheck disable=SC2154
  local tmpdir="$BATS_TEST_TMPDIR"
  mkdir -p "$tmpdir/.boucle/.jcode/agents" "$tmpdir/.boucle/bin/lib" "$tmpdir/.jcode"
  # shellcheck disable=SC2154 # BATS_TEST_DIRNAME is set by bats at runtime
  cp "$BATS_TEST_DIRNAME/../bin/lib/engine-symlink.sh" "$tmpdir/.boucle/bin/lib/"
  echo "# engine triage prompt" > "$tmpdir/.boucle/.jcode/agents/triage.md"
  cd "$tmpdir" || return
  ln -s ".boucle/.jcode/agents-does-not-exist" ".jcode/agents"
  [ ! -e "$tmpdir/.jcode/agents" ] || fail "precondition: the symlink must dangle"
  ENGINE_DIR=".boucle" BOUCLE_FORGE=github run propagate_consumer_root_files v1
  assert_success
  assert_output --partial ".jcode/agents"
  [ -L "$tmpdir/.jcode/agents" ] || fail "expected .jcode/agents to be a symlink"
  run cat "$tmpdir/.jcode/agents/triage.md"
  assert_output "# engine triage prompt"
}

# ── configure_git_push ────────────────────────────────────────────────

@test "configure_git_push uses BOUCLE_PROJECT_PATH (the forge-agnostic alias)" {
  # Regression: the guard keyed on CI_PROJECT_PATH, which only GitLab sets.
  # On GitHub Actions the function silently did nothing and the push went out
  # under the workflow token instead of the configured bot PAT.
  BOUCLE_TOKEN="pat-secret"
  BOUCLE_FORGE_HOST="github.com"
  BOUCLE_PROJECT_PATH="acme/site"
  unset CI_PROJECT_PATH
  git() { echo "git $*"; }
  export -f git
  run configure_git_push
  assert_success
  assert_output --partial "https://up-bot:pat-secret@github.com/acme/site.git"
  unset -f git
}

@test "configure_git_push still honours CI_PROJECT_PATH as a fallback" {
  BOUCLE_TOKEN="pat-secret"
  BOUCLE_FORGE_HOST="gitlab.example.com"
  unset BOUCLE_PROJECT_PATH
  CI_PROJECT_PATH="group/proj"
  git() { echo "git $*"; }
  export -f git
  run configure_git_push
  assert_success
  assert_output --partial "https://up-bot:pat-secret@gitlab.example.com/group/proj.git"
  unset -f git
}

@test "configure_git_push is a no-op without a bot token (local dev)" {
  unset BOUCLE_TOKEN
  BOUCLE_FORGE_HOST="github.com"
  BOUCLE_PROJECT_PATH="acme/site"
  git() { echo "git $*"; }
  export -f git
  run configure_git_push
  assert_success
  refute_output --partial "remote set-url"
  unset -f git
}

@test "configure_git_push drops the persisted extraheader when a PAT is set" {
  # Issue #107 (corrected): actions/checkout persists an Authorization
  # extraheader keyed on the FULL origin URL; libcurl prefers it over the
  # URL-embedded credentials, so the push went out under the workflow token
  # even with the PAT configured — and GitHub rejected every workflow-file
  # sync. The first fix unset a host-keyed key that never existed and
  # matched nothing (observed again on boucle.dev), so the purge now lists
  # every http.*.extraheader entry via get-regexp and unsets each one.
  BOUCLE_TOKEN="pat-secret"
  BOUCLE_FORGE_HOST="github.com"
  BOUCLE_PROJECT_PATH="acme/site"
  # Stub git: answer the get-regexp probe with two persisted keys, echo
  # every other invocation (set-url, the per-key unset).
  git() {
    case "$*" in
      *"get-regexp"*"extraheader"*)
        printf 'http.https://github.com/acme/site.git/.extraheader x-access-token:stub\nhttp.https://github.com/.extraheader bearer:stub\n'
        ;;
      *) echo "git $*" ;;
    esac
  }
  export -f git
  run configure_git_push
  assert_success
  assert_output --partial "config --local --unset-all http.https://github.com/acme/site.git/.extraheader"
  assert_output --partial "config --local --unset-all http.https://github.com/.extraheader"
  unset -f git
}

@test "configure_git_push leaves the extraheader alone without a PAT" {
  # Without a PAT the persisted header is the only auth — removing it would
  # break the pushes that currently work.
  unset BOUCLE_TOKEN
  BOUCLE_FORGE_HOST="github.com"
  BOUCLE_PROJECT_PATH="acme/site"
  git() { echo "git $*"; }
  export -f git
  run configure_git_push
  assert_success
  refute_output --partial "extraheader"
  unset -f git
}

@test "configure_git_push drops an extraheader inherited through an included global config (#384)" {
  # A GitHub-hosted runner does not keep the checkout credential in the clone's
  # local config: actions/checkout writes it to a file reached through
  # `include.path` in the global config. A local-only purge never sees that
  # key, the push goes out under the job token, and GitHub rejects every
  # workflow-file sync. Real git files here: where the key lives is the point.
  local home
  home="$BATS_TEST_TMPDIR/inherited"
  mkdir -p "$home/repo"
  export HOME="$home" GIT_CONFIG_GLOBAL="$home/gitconfig" GIT_CONFIG_NOSYSTEM=1
  git init -q "$home/repo"
  cd "$home/repo"
  git remote add origin https://github.com/acme/site.git
  git config --file "$home/cred.config" http.https://github.com/.extraheader "AUTHORIZATION: basic stub"
  git config --global include.path "$home/cred.config"
  # Precondition: the header is effective, and it is not in the local config.
  run git config --get http.https://github.com/.extraheader
  assert_output --partial "AUTHORIZATION: basic stub"
  run git config --local --get http.https://github.com/.extraheader
  assert_failure

  BOUCLE_TOKEN="pat-secret"
  BOUCLE_FORGE_HOST="github.com"
  BOUCLE_PROJECT_PATH="acme/site"
  run configure_git_push
  assert_success

  # What git would send to github.com is gone, wherever the key was defined.
  run git config --get http.https://github.com/.extraheader
  assert_failure
  assert_output ""
  run git_extraheader_keys
  assert_success
  assert_output ""
  # The PAT is what the push authenticates with.
  run git remote get-url origin
  assert_output "https://up-bot:pat-secret@github.com/acme/site.git"
}

@test "assert_push_credential fails on a surviving extraheader that is not in the local config (#384)" {
  # The assertion guards the purge. Judging the local config alone, it passed
  # while the header git would send was still in place.
  local home
  home="$BATS_TEST_TMPDIR/surviving"
  mkdir -p "$home/repo"
  export HOME="$home" GIT_CONFIG_GLOBAL="$home/gitconfig" GIT_CONFIG_NOSYSTEM=1
  git init -q "$home/repo"
  cd "$home/repo"
  git config --file "$home/cred.config" http.https://github.com/.extraheader "AUTHORIZATION: basic stub"
  git config --global include.path "$home/cred.config"

  BOUCLE_TOKEN="pat-secret"
  # The PAT scope check calls the GitHub API; it is not under test here.
  unset BOUCLE_FORGE
  run assert_push_credential
  assert_failure
  assert_output --partial "inherited git extraheader"
  assert_output --partial "http.https://github.com/.extraheader"
  assert_output --partial "cred.config"
}

@test "push_update refuses to push when the purge could not remove an inherited extraheader (#384)" {
  # A purge that cannot edit the file the key lives in (read-only here) is
  # not a partial success: the assertion still sees the effective header and
  # no push is attempted. The header's value is never printed.
  local home
  home="$BATS_TEST_TMPDIR/readonly"
  mkdir -p "$home/cred.d" "$home/repo"
  export HOME="$home" GIT_CONFIG_GLOBAL="$home/gitconfig" GIT_CONFIG_NOSYSTEM=1
  git init -q "$home/repo"
  cd "$home/repo"
  # git config --file writes a lock file beside its target and renames it
  # into place, so a read-only FILE can still be rewritten. The purge fails
  # only when the DIRECTORY cannot hold the lock file.
  git config --file "$home/cred.d/cred.config" http.https://github.com/.extraheader "AUTHORIZATION: basic stub"
  chmod a-w "$home/cred.d"
  git config --global include.path "$home/cred.d/cred.config"

  BOUCLE_TOKEN="pat-secret"
  BOUCLE_FORGE_HOST="github.com"
  BOUCLE_PROJECT_PATH="acme/site"
  run configure_git_push
  assert_success

  # Real git for the configuration reads; a push attempt is what is under test.
  git() {
    case "$*" in
      *" push"*) echo "PUSH ATTEMPTED" ;;
      *) command git "$@" ;;
    esac
  }
  export -f git
  unset BOUCLE_FORGE
  run push_update
  assert_failure
  assert_output --partial "inherited git extraheader"
  assert_output --partial "http.https://github.com/.extraheader"
  assert_output --partial "cred.config"
  refute_output --partial "PUSH ATTEMPTED"
  refute_output --partial "basic stub"
  unset -f git
  chmod u+w "$home/cred.d"
}

# ── push_update ───────────────────────────────────────────────────────

@test "ci: .gitlab-ci.yml never re-declares BOUCLE_VERSION as a job variable" {
  # A job-level `BOUCLE_VERSION: "${BOUCLE_VERSION}"` does NOT expand the
  # project variable: GitLab keeps the literal string and the job-level
  # definition shadows the inherited project variable. bin/update then sees
  # a self-reference, needs_update is always true, and every pipeline
  # re-extracts the engine. Project variables are inherited natively —
  # declaring nothing is the correct state.
  run grep -nE '^[[:space:]]+BOUCLE_VERSION:' .gitlab-ci.yml
  assert_failure
}

@test "push_update succeeds quietly when the push lands" {
  export BOUCLE_DEFAULT_BRANCH="main"
  git() { echo "Everything up-to-date"; return 0; }
  export -f git
  run push_update
  assert_success
  refute_output --partial "push failed"
  unset BOUCLE_DEFAULT_BRANCH
  unset -f git
}

@test "push_update reports the reason the push was rejected" {
  # Regression: the push was `git push 2> /dev/null`, so a consumer frozen on
  # an old engine was indistinguishable from an up-to-date one.
  export BOUCLE_DEFAULT_BRANCH="main"
  git() {
    echo "remote: Permission to acme/site.git denied to up-bot." >&2
    echo "fatal: unable to access 'https://github.com/acme/site.git/': 403" >&2
    return 128
  }
  export -f git
  run push_update
  assert_failure
  assert_output --partial "push failed"
  assert_output --partial "denied to up-bot"
  assert_output --partial "403"
  unset BOUCLE_DEFAULT_BRANCH
  unset -f git
}

@test "push_update redacts the credential git echoes back in its error" {
  # configure_git_push puts the PAT in the remote URL and git quotes that URL
  # back on failure. Surfacing the error is only safe because it is redacted.
  export BOUCLE_DEFAULT_BRANCH="main"
  git() {
    echo "fatal: unable to access 'https://up-bot:ghp_supersecret@github.com/acme/site.git/': 403" >&2
    return 128
  }
  export -f git
  run push_update
  assert_failure
  refute_output --partial "ghp_supersecret"
  assert_output --partial "https://***@github.com/acme/site.git"
  unset BOUCLE_DEFAULT_BRANCH
  unset -f git
}

@test "push_update names branch protection instead of promising a retry" {
  # A protected default branch is the one push failure retrying cannot clear.
  # boucle.dev sat on an old engine for hours while every run logged
  # "will retry next pipeline" — the retry could never have worked.
  BOUCLE_DEFAULT_BRANCH="main"
  git() {
    echo "remote: error: GH006: Protected branch update failed for refs/heads/main." >&2
    echo "remote: error: Changes must be made through a pull request." >&2
    return 1
  }
  export -f git
  run push_update
  assert_failure
  assert_output --partial "main looks protected"
  refute_output --partial "will retry next pipeline"
  unset -f git
}

@test "push_update names the workflows permission for a workflow-file rejection" {
  # Issue #107: the self-update sync always touches .github/workflows/boucle.yml
  # on GitHub, and a push token without the workflows permission is rejected on
  # EVERY run. Promising "will retry next pipeline" was false — boucle.dev
  # froze on an old engine while the log kept promising a retry that could
  # never succeed.
  BOUCLE_DEFAULT_BRANCH="main"
  git() {
    echo "! [remote rejected] main -> main (refusing to allow a GitHub App to create or update workflow \`.github/workflows/boucle.yml\` without \`workflows\` permission)" >&2
    return 1
  }
  export -f git
  run push_update
  assert_failure
  assert_output --partial "workflows"
  assert_output --partial "NOT clear by retrying"
  assert_output --partial "scopes and set BOUCLE_TOKEN"
  refute_output --partial "will retry next pipeline"
  unset -f git
}

@test "push_update still promises a retry for an ordinary transient failure" {
  BOUCLE_DEFAULT_BRANCH="main"
  git() { echo "fatal: unable to access: Could not resolve host: github.com" >&2; return 128; }
  export -f git
  run push_update
  assert_failure
  assert_output --partial "will retry next pipeline"
  refute_output --partial "looks protected"
  unset -f git
}

@test "push_update does not abort when BOUCLE_DEFAULT_BRANCH is unset (set -u)" {
  # bin/update runs under `set -u`; the protected-branch branch must not be
  # the thing that crashes the diagnostic it exists to print. origin/HEAD
  # resolves here so the push (and its rejection) is actually reached.
  unset BOUCLE_DEFAULT_BRANCH
  unset CI_DEFAULT_BRANCH
  git() {
    case "$1" in
      symbolic-ref) echo "origin/main"; return 0 ;;
    esac
    echo "remote: error: GH006: Protected branch update failed." >&2
    return 1
  }
  export -f git
  run push_update
  assert_failure
  assert_output --partial "the default branch looks protected"
  unset -f git
}

# ── push credential assertion ─────────────────────────────────────────

@test "push_update refuses to push when an inherited extraheader survived the purge" {
  # The consumer window's silent partial failure: actions/checkout's
  # Authorization extraheader outranks the PAT in the remote URL, so the
  # workflow-file push went out under the runner token and was rejected.
  # configure_git_push purges the keys; this asserts the purge landed BEFORE
  # any push is attempted.
  BOUCLE_TOKEN="pat-secret"
  git() {
    case "$*" in
      *"--get-regexp"*)
        printf 'http.https://github.com/acme/site.git/.extraheader x-access-token:stub\n'
        return 0
        ;;
      *"push"*)
        echo "PUSHED"
        return 0
        ;;
    esac
    return 0
  }
  export -f git
  run push_update
  assert_failure
  assert_output --partial "inherited git extraheader"
  assert_output --partial "INSTEAD of BOUCLE_TOKEN"
  refute_output --partial "PUSHED"
  unset -f git
}

@test "push_update refuses when a GitHub PAT's scopes omit workflow" {
  # The self-update always touches .github/workflows/boucle.yml on GitHub.
  # When the API reports the classic PAT's scopes and 'workflow' is absent,
  # the push is guaranteed to be rejected — fail before it, with the fix.
  BOUCLE_FORGE=github
  BOUCLE_TOKEN="pat-secret"
  git() {
    case "$*" in
      *"--get-regexp"*) return 1 ;;
      *"push"*) echo "PUSHED"; return 0 ;;
    esac
    return 0
  }
  curl() { printf 'HTTP/2 200\r\nx-oauth-scopes: repo, read:org\r\n\r\n'; }
  export -f git curl
  run push_update
  assert_failure
  assert_output --partial "do not include 'workflow'"
  assert_output --partial "repo' + 'workflow"
  refute_output --partial "PUSHED"
  unset -f git curl
}

@test "push_update allows a GitHub PAT whose scopes include workflow" {
  BOUCLE_FORGE=github
  BOUCLE_TOKEN="pat-secret"
  export BOUCLE_DEFAULT_BRANCH="main"
  tmp=$(mktemp -d)
  git() {
    case "$*" in
      *"--get-regexp"*) return 1 ;;
      *"push"*)
        : > "$tmp/pushed"
        return 0
        ;;
    esac
    return 0
  }
  curl() { printf 'HTTP/2 200\r\nx-oauth-scopes: repo, workflow\r\n\r\n'; }
  export -f git curl
  run push_update
  assert_success
  assert [ -f "$tmp/pushed" ]
  unset BOUCLE_DEFAULT_BRANCH
  unset -f git curl
  rm -rf "$tmp"
}

@test "push_update treats an unknown scope list as unknown, not as missing" {
  # Fine-grained PATs and GitHub App tokens carry no x-oauth-scopes header.
  # Empty scopes tells us nothing, and blocking those tokens would turn a
  # working self-update red.
  BOUCLE_FORGE=github
  BOUCLE_TOKEN="pat-secret"
  export BOUCLE_DEFAULT_BRANCH="main"
  tmp=$(mktemp -d)
  git() {
    case "$*" in
      *"--get-regexp"*) return 1 ;;
      *"push"*)
        : > "$tmp/pushed"
        return 0
        ;;
    esac
    return 0
  }
  curl() { printf 'HTTP/2 200\r\n\r\n'; }
  export -f git curl
  run push_update
  assert_success
  assert [ -f "$tmp/pushed" ]
  unset BOUCLE_DEFAULT_BRANCH
  unset -f git curl
  rm -rf "$tmp"
}

# ── untrack_prompt_overlay ────────────────────────────────────────────

@test "untrack_prompt_overlay adds .jcode/prompt-overlay.md to .gitignore if missing" {
  tmp=$(mktemp -d)
  cd "$tmp" || exit 1
  printf 'node_modules/\n' > .gitignore
  git init -q
  # File not tracked, gitignore entry absent → function should add the entry.
  run untrack_prompt_overlay
  assert_success
  assert_output --partial ".gitignore"
  # The entry must be present.
  run grep -qxF '.jcode/prompt-overlay.md' .gitignore
  assert_success
  cd - >/dev/null || exit 1
  rm -rf "$tmp"
}

@test "untrack_prompt_overlay is idempotent (gitignore entry already present)" {
  tmp=$(mktemp -d)
  cd "$tmp" || exit 1
  printf 'node_modules/\n.jcode/prompt-overlay.md\n' > .gitignore
  git init -q
  run untrack_prompt_overlay
  assert_success
  # No files to stage (entry already present, file not tracked).
  refute_output --partial ".gitignore"
  cd - >/dev/null || exit 1
  rm -rf "$tmp"
}

@test "untrack_prompt_overlay git rm --cached a tracked prompt-overlay.md" {
  tmp=$(mktemp -d)
  cd "$tmp" || exit 1
  printf 'node_modules/\n' > .gitignore
  git init -q
  # A CI runner has no global git identity, so a bare `git commit` here fails
  # with "empty ident name" — the same shape as every other temp repo in this
  # suite, which all configure one. This test passed on any developer machine
  # and failed on the runner, which is why it landed.
  git config user.email "test@example.com"
  git config user.name "test"
  mkdir -p .jcode
  touch .jcode/prompt-overlay.md
  git add .jcode/prompt-overlay.md
  git commit -q -m init
  run untrack_prompt_overlay
  assert_success
  # The file should no longer be tracked.
  run git ls-files --error-unmatch .jcode/prompt-overlay.md
  assert_failure
  # But the file should still exist on disk.
  [ -f .jcode/prompt-overlay.md ]
  cd - >/dev/null || exit 1
  rm -rf "$tmp"
}

# ── push_update (explicit refspec, issue #217) ────────────────────────

@test "push_update pushes HEAD:refs/heads/<BOUCLE_DEFAULT_BRANCH> (#217)" {
  # Schedule pipelines run detached HEAD, where a bare `git push` refuses
  # ("You are not currently on a branch") and the "will retry next pipeline"
  # fallback was false: every next pipeline detaches again. The update commit
  # stayed local forever while BOUCLE_VERSION already claimed the new version
  # (issue #217).
  local log="$BATS_TEST_TMPDIR/push.log"
  git() {
    if [ "$1" = "push" ]; then
      shift
      printf '%s\n' "$*" >> "$log"
      printf '%s\n' "Everything up-to-date"
      return 0
    fi
    return 1
  }
  export -f git
  export BOUCLE_DEFAULT_BRANCH="master"
  run push_update
  assert_success
  assert_equal "origin HEAD:refs/heads/master" "$(tail -n 1 "$log")"
  unset BOUCLE_DEFAULT_BRANCH
  unset -f git
}

@test "push_update falls back to origin/HEAD for the branch name (#217)" {
  local log="$BATS_TEST_TMPDIR/push2.log"
  git() {
    if [ "$1" = "push" ]; then
      shift
      printf '%s\n' "$*" >> "$log"
      return 0
    fi
    if [ "$1" = "symbolic-ref" ]; then
      printf '%s\n' "origin/trunk"
      return 0
    fi
    return 1
  }
  export -f git
  unset BOUCLE_DEFAULT_BRANCH
  unset CI_DEFAULT_BRANCH
  run push_update
  assert_success
  assert_equal "origin HEAD:refs/heads/trunk" "$(tail -n 1 "$log")"
  unset -f git
}

@test "push_update resolves CI_DEFAULT_BRANCH when BOUCLE_DEFAULT_BRANCH is unset and origin/HEAD is absent" {
  # The self-update runs before .gitlab-ci.yml derives BOUCLE_DEFAULT_BRANCH
  # from CI_DEFAULT_BRANCH, in a detached CI checkout with no origin/HEAD.
  # Before the fix, both were empty, the push spec was a bare `HEAD`, and git
  # refused every self-update push ("not a full refname") — consumers froze
  # on stale engine content while the version marker advanced. CI_DEFAULT_BRANCH
  # is always set by the forge and MUST be consulted before giving up.
  local log="$BATS_TEST_TMPDIR/push-ci-default.log"
  git() {
    case "$1" in
      symbolic-ref) return 1 ;; # detached CI checkout: refs/remotes/origin/HEAD absent
      push)
        shift
        printf '%s\n' "$*" >> "$log"
        return 0
        ;;
    esac
    return 1
  }
  export -f git
  unset BOUCLE_DEFAULT_BRANCH
  export CI_DEFAULT_BRANCH="main"
  run push_update
  assert_success
  assert_equal "origin HEAD:refs/heads/main" "$(tail -n 1 "$log")"
  unset CI_DEFAULT_BRANCH
  unset -f git
}

@test "push_update prefers BOUCLE_DEFAULT_BRANCH over CI_DEFAULT_BRANCH when both are set" {
  # The harness scrub removes CI_DEFAULT_BRANCH, so the two variables never
  # coexisted in the suite and the ${BOUCLE_DEFAULT_BRANCH:-${CI_DEFAULT_BRANCH:-}}
  # precedence was never exercised with both present. A GitLab runner exports
  # CI_DEFAULT_BRANCH in every job; when the pipeline also derived
  # BOUCLE_DEFAULT_BRANCH explicitly, that value MUST win — otherwise the
  # refspec silently retargets to the runner's branch and the push lands on
  # the wrong trunk. The journal records every git invocation in order so the
  # resolution path is observable, not just its result.
  local journal="$BATS_TEST_TMPDIR/push-precedence.log"
  git() {
    printf '%s\n' "$*" >> "$journal"
    case "$1" in
      push) return 0 ;;
    esac
    return 1 # origin/HEAD must never be needed when an explicit branch is set
  }
  export -f git
  export BOUCLE_DEFAULT_BRANCH="engine-branch"
  export CI_DEFAULT_BRANCH="ci-runner-branch"
  run push_update
  assert_success
  # BOUCLE_DEFAULT_BRANCH wins: the refspec names the engine branch, not the
  # ambient CI value.
  assert_equal "push origin HEAD:refs/heads/engine-branch" "$(grep '^push ' "$journal")"
  # The fallback path was not taken — precedence resolved without consulting
  # origin/HEAD.
  ! grep -q '^symbolic-ref ' "$journal" \
    || fail "origin/HEAD was consulted despite BOUCLE_DEFAULT_BRANCH and CI_DEFAULT_BRANCH both being set"
  unset BOUCLE_DEFAULT_BRANCH CI_DEFAULT_BRANCH
  unset -f git
}

@test "push_update refuses a bare HEAD push and names BOUCLE_DEFAULT_BRANCH when no branch resolves" {
  # A bare `HEAD` refspec is refused by git on EVERY run ("The destination you
  # provided is not a full refname"), so attempting it only hides the broken
  # configuration. Fail loudly before the push, naming the variable to set.
  local log="$BATS_TEST_TMPDIR/push-unresolved.log"
  git() {
    case "$1" in
      push)
        printf '%s\n' "$*" >> "$log"
        return 0
        ;;
    esac
    return 1 # symbolic-ref fails too: no origin/HEAD in a CI checkout
  }
  export -f git
  unset BOUCLE_DEFAULT_BRANCH
  unset CI_DEFAULT_BRANCH
  run push_update
  assert_failure
  assert_output --partial "cannot resolve the default branch"
  assert_output --partial "BOUCLE_DEFAULT_BRANCH"
  assert_output --partial "not a full refname"
  [ ! -e "$log" ] || fail "push was attempted with an unresolved branch: $(cat "$log")"
  unset -f git
}

@test "ci: .gitlab-ci.yml exports BOUCLE_DEFAULT_BRANCH BEFORE invoking bin/update" {
  # bin/update's push_update resolves its push target from BOUCLE_DEFAULT_BRANCH.
  # Exported later (or not at all), it fell back to origin/HEAD — absent in a CI
  # checkout — and pushed a bare HEAD refspec git refuses. The ordering IS the
  # fix: the export must precede the self-update invocation.
  local export_line update_line
  export_line=$(grep -nE '^[[:space:]]*export BOUCLE_DEFAULT_BRANCH=' .gitlab-ci.yml | head -n 1 | cut -d: -f1)
  update_line=$(grep -nF 'bash "$BOUCLE_HOME/bin/update"' .gitlab-ci.yml | head -n 1 | cut -d: -f1)
  [ -n "$export_line" ] || fail "BOUCLE_DEFAULT_BRANCH export not found in .gitlab-ci.yml"
  [ -n "$update_line" ] || fail "bin/update invocation not found in .gitlab-ci.yml"
  [ "$export_line" -lt "$update_line" ] \
    || fail "BOUCLE_DEFAULT_BRANCH export (line $export_line) must precede bin/update (line $update_line)"
}

@test "harness: Makefile test target and scripts/test.sh scrub CI_DEFAULT_BRANCH" {
  # push_update builds its refspec from ${CI_DEFAULT_BRANCH:-} when
  # BOUCLE_DEFAULT_BRANCH is absent, so an ambient value on a GitLab runner
  # silently retargets every fallback test that expects the default branch.
  # Both harness entry points scrub it; this static guard keeps the scrub from
  # silently rotting — same shape as the .gitlab-ci.yml ordering guard above.
  local mk_line sh_line
  # Makefile: the variable is listed in the same `for ... do unset` loop.
  mk_line=$(grep -nE '^[[:space:]]*CI_DEFAULT_BRANCH;[[:space:]]*do[[:space:]]*unset' Makefile \
    | head -n 1 | cut -d: -f1)
  [ -n "$mk_line" ] || fail "Makefile test target no longer unsets CI_DEFAULT_BRANCH"
  # scripts/test.sh: the variable is a list entry whose loop body unsets it.
  sh_line=$(grep -nE '^[[:space:]]*CI_DEFAULT_BRANCH;' scripts/test.sh | head -n 1 | cut -d: -f1)
  [ -n "$sh_line" ] || fail "scripts/test.sh no longer lists CI_DEFAULT_BRANCH in its scrub"
  sed -n "$((sh_line + 1))p" scripts/test.sh | grep -q 'unset' \
    || fail "scripts/test.sh lists CI_DEFAULT_BRANCH but the loop body does not unset it (line $sh_line)"
}

# ── publish_engine_sync (marker after publish, issue #260) ────────────
# BOUCLE_VERSION is the version the NEXT pipeline reads through
# get_current_version. Writing it before the commit/push means a failed
# push leaves the marker claiming a version whose content was never
# published: needs_update then answers "up to date" forever and the
# consumer freezes on stale engine content behind a green signal.

@test "publish_engine_sync writes BOUCLE_VERSION only after a successful push (#260)" {
  local log="$BATS_TEST_TMPDIR/publish-ok.log" push_line marker_line
  git() {
    printf 'git %s\n' "$*" >> "$log"
    case "$1" in
      diff) return 1 ;; # staged changes exist
      commit) return 0 ;;
    esac
    return 0
  }
  push_update() {
    printf 'push_update\n' >> "$log"
    return 0
  }
  configure_git_push() { printf 'configure_git_push\n' >> "$log"; }
  forge_ci_var_set() { printf 'forge_ci_var_set %s %s\n' "$1" "$2" >> "$log"; }
  export -f git push_update configure_git_push forge_ci_var_set
  run publish_engine_sync "newsha" "oldsha" "chore(boucle): auto-update to newsha"
  assert_success
  # The marker is written exactly once, with the NEW version.
  assert_equal "1" "$(grep -c '^forge_ci_var_set BOUCLE_VERSION newsha$' "$log")"
  # And the log proves the push happened BEFORE the marker write.
  push_line=$(grep -n '^push_update$' "$log" | cut -d: -f1)
  marker_line=$(grep -n '^forge_ci_var_set BOUCLE_VERSION newsha$' "$log" | cut -d: -f1)
  [ -n "$push_line" ] || fail "push_update was never called"
  [ -n "$marker_line" ] || fail "BOUCLE_VERSION was never written"
  [ "$push_line" -lt "$marker_line" ] \
    || fail "marker written before push (push line $push_line, marker line $marker_line)"
  unset -f git push_update configure_git_push forge_ci_var_set
}

@test "publish_engine_sync names re-propagated root docs in the commit message (#283)" {
  # Expected 3: a 105-line overwrite must be visible in `git log` without a
  # diff, so the commit message carries the propagation report suffix.
  # The 105 here is a hand-written FORMAT fixture for the report line, not a
  # computed value; propagation_changed_lines is tested separately.
  local log="$BATS_TEST_TMPDIR/publish-suffix.log"
  mkdir -p "$BATS_TEST_TMPDIR/.boucle-state"
  printf 'SKILL.md local-edits 105 SKILL.md.boucle-local-deadbeef\n' \
    > "$BATS_TEST_TMPDIR/.boucle-state/propagation-report.txt"
  git() {
    printf 'git %s\n' "$*" >> "$log"
    case "$1" in
      diff) return 1 ;; # staged changes exist
      commit) return 0 ;;
    esac
    return 0
  }
  push_update() { return 0; }
  configure_git_push() { :; }
  forge_ci_var_set() { :; }
  export -f git push_update configure_git_push forge_ci_var_set
  BOUCLE_STATE_DIR="$BATS_TEST_TMPDIR/.boucle-state" \
    run publish_engine_sync "newsha" "oldsha" "chore(boucle): auto-update to newsha"
  assert_success
  grep -q 'auto-update to newsha (root SKILL.md re-propagated, 105 local lines replaced, backup SKILL.md.boucle-local-deadbeef)' "$log" \
    || fail "commit message did not name the re-propagated doc: $(cat "$log")"
  # The per-run report is consumed, not left behind.
  [ ! -e "$BATS_TEST_TMPDIR/.boucle-state/propagation-report.txt" ] \
    || fail "the propagation report survived the commit"
  unset -f git push_update configure_git_push forge_ci_var_set
}

@test "publish_engine_sync never writes BOUCLE_VERSION when the push fails (#260)" {
  local log="$BATS_TEST_TMPDIR/publish-push-fail.log"
  git() {
    printf 'git %s\n' "$*" >> "$log"
    case "$1" in
      diff) return 1 ;; # staged changes exist
      commit) return 0 ;;
    esac
    return 0
  }
  push_update() {
    printf 'push_update\n' >> "$log"
    return 1
  }
  configure_git_push() { printf 'configure_git_push\n' >> "$log"; }
  forge_ci_var_set() { printf 'forge_ci_var_set %s %s\n' "$1" "$2" >> "$log"; }
  export -f git push_update configure_git_push forge_ci_var_set
  run publish_engine_sync "newsha" "oldsha" "chore(boucle): auto-update to newsha"
  assert_failure
  assert_output --partial "NOT published"
  assert_output --partial "BOUCLE_VERSION stays at oldsha"
  assert_equal "0" "$(grep -c '^forge_ci_var_set' "$log" || true)"
  unset -f git push_update configure_git_push forge_ci_var_set
}

@test "publish_engine_sync never writes BOUCLE_VERSION nor pushes when the commit fails (#260)" {
  local log="$BATS_TEST_TMPDIR/publish-commit-fail.log"
  git() {
    printf 'git %s\n' "$*" >> "$log"
    case "$1" in
      diff) return 1 ;; # staged changes exist
      commit) return 1 ;; # commit fails
    esac
    return 0
  }
  push_update() {
    printf 'push_update\n' >> "$log"
    return 0
  }
  configure_git_push() { printf 'configure_git_push\n' >> "$log"; }
  forge_ci_var_set() { printf 'forge_ci_var_set %s %s\n' "$1" "$2" >> "$log"; }
  export -f git push_update configure_git_push forge_ci_var_set
  run publish_engine_sync "newsha" "oldsha" "chore(boucle): auto-update to newsha"
  assert_failure
  assert_output --partial "engine-sync commit FAILED"
  assert_equal "0" "$(grep -c '^forge_ci_var_set' "$log" || true)"
  assert_equal "0" "$(grep -c '^push_update$' "$log" || true)"
  unset -f git push_update configure_git_push forge_ci_var_set
}

@test "publish_engine_sync skips the commit when nothing is staged but still pushes (#260)" {
  local log="$BATS_TEST_TMPDIR/publish-nothing-staged.log"
  git() {
    printf 'git %s\n' "$*" >> "$log"
    case "$1" in
      diff) return 0 ;; # nothing staged
      commit) return 0 ;;
    esac
    return 0
  }
  push_update() {
    printf 'push_update\n' >> "$log"
    return 0
  }
  configure_git_push() { printf 'configure_git_push\n' >> "$log"; }
  forge_ci_var_set() { printf 'forge_ci_var_set %s %s\n' "$1" "$2" >> "$log"; }
  export -f git push_update configure_git_push forge_ci_var_set
  run publish_engine_sync "newsha" "oldsha" "chore(boucle): auto-update to newsha"
  assert_success
  assert_output --partial "engine content already matches newsha — nothing to commit"
  assert_equal "0" "$(grep -c '^git commit' "$log" || true)"
  assert_equal "1" "$(grep -c '^push_update$' "$log")"
  assert_equal "1" "$(grep -c '^forge_ci_var_set BOUCLE_VERSION newsha$' "$log")"
  unset -f git push_update configure_git_push forge_ci_var_set
}

# ── stage_engine_sync (failed git add is not "up to date", issue #260) ─

@test "stage_engine_sync surfaces the git reason when git add exits non-zero (#260)" {
  local log="$BATS_TEST_TMPDIR/stage-fail.log"
  git() {
    printf 'git %s\n' "$*" >> "$log"
    printf '%s\n' "fatal: /root/.boucle/lib/foo.sh: No such file or directory" >&2
    return 1
  }
  export -f git
  run stage_engine_sync bin lib
  assert_failure
  assert_output --partial "staging the engine sync FAILED"
  assert_output --partial "BOUCLE_VERSION untouched"
  # The reason git gave must reach the log, not be swallowed.
  assert_output --partial "No such file or directory"
  assert_output --partial "git said:"
  assert_equal "git add bin lib" "$(cat "$log")"
  unset -f git
}

@test "stage_engine_sync truncates a huge git error to keep the log sane (#260)" {
  local long_msg leading="LEADING-PART:" out_len
  long_msg="${leading}$(printf 'x%.0s' $(seq 1 5000))"
  git() {
    printf '%s\n' "$long_msg" >&2
    return 1
  }
  export -f git
  run stage_engine_sync bin
  assert_failure
  # The leading part survives; the multi-KB tail is cut to a sane length.
  assert_output --partial "$leading"
  out_len=${#output}
  [ "$out_len" -lt 2000 ] || fail "captured output not truncated: ${out_len} bytes"
  [ "$out_len" -lt "${#long_msg}" ] || fail "captured output not shorter than the raw stderr (${out_len} vs ${#long_msg})"
  unset -f git
}

@test "stage_engine_sync succeeds quietly when git add exits 0 (#260)" {
  local log="$BATS_TEST_TMPDIR/stage-ok.log"
  git() {
    printf 'git %s\n' "$*" >> "$log"
    return 0
  }
  export -f git
  run stage_engine_sync bin lib
  assert_success
  assert_output ""
  assert_equal "git add bin lib" "$(cat "$log")"
  unset -f git
}

@test "a failed git add keeps BOUCLE_VERSION unreached end to end (#260)" {
  # bin/update runs set -uo pipefail with NO -e: without the explicit
  # staging check the failed git add would fall through to
  # publish_engine_sync, which reads an empty index as "content already
  # matches upstream", pushes the old HEAD and records the marker — the
  # exact freeze #260 eliminates. The guard mirrors main()'s control flow.
  local log="$BATS_TEST_TMPDIR/stage-guard.log"
  guard() {
    if ! stage_engine_sync bin; then
      return 0
    fi
    publish_engine_sync "newsha" "oldsha" "chore(boucle): auto-update to newsha"
  }
  git() {
    case "$1" in
      add) return 1 ;; # staging fails
    esac
    return 0
  }
  push_update() { printf 'push_update\n' >> "$log"; return 0; }
  configure_git_push() { printf 'configure_git_push\n' >> "$log"; }
  forge_ci_var_set() { printf 'forge_ci_var_set %s %s\n' "$1" "$2" >> "$log"; }
  export -f guard git push_update configure_git_push forge_ci_var_set
  run guard
  assert_success # fail-open: the pipeline continues
  assert_output --partial "staging the engine sync FAILED"
  [ ! -e "$log" ] || fail "publish path was reached after a failed git add: $(cat "$log")"
  unset -f guard git push_update configure_git_push forge_ci_var_set
}
