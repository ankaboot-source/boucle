#!/usr/bin/env bats
# test/boucle-build.bats — tests for bin/boucle-build, the default
# BOUCLE_BUILD_CMD.
#
# The helper makes exactly one decision: reuse the dependency tree an earlier
# job installed, or reinstall it. These tests drive that decision with stub
# `npm` and `node` executables on PATH — the build gate evals the command on a
# runner, so the real npm must never run here — and read the decision back
# from the calls the stub recorded and the stamp the script left behind.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
  PROJECT="$(mktemp -d)"
  STUB_DIR="$(mktemp -d)"
  export NPM_LOG="$PROJECT/npm.log"
  write_stubs
  PATH="$STUB_DIR:$PATH"
  export PATH
  cd "$PROJECT" || return 1
}

teardown() {
  cd "$REPO_ROOT" || return 1
  rm -rf "$PROJECT" "$STUB_DIR"
}

# write_stubs — an npm that records its invocations and emulates the one side
# effect the script relies on (`npm ci` leaves a node_modules/ behind), and a
# node whose `--version` is $STUB_NODE_VERSION.
write_stubs() {
  cat > "$STUB_DIR/npm" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$NPM_LOG"
case "$1" in
  ci)
    [ "${STUB_NPM_CI_FAIL:-}" = "1" ] && { echo "npm err! install failed" >&2; exit 1; }
    mkdir -p node_modules
    ;;
  run) echo "STUB build ran" ;;
esac
STUB
  chmod +x "$STUB_DIR/npm"
  cat > "$STUB_DIR/node" <<'STUB'
#!/usr/bin/env bash
echo "${STUB_NODE_VERSION:-v22.1.0}"
STUB
  chmod +x "$STUB_DIR/node"
}

# write_lockfile — a package-lock.json whose presence is all the script reads;
# its content matters only through the hash.
write_lockfile() {
  printf '{\n  "name": "fixture",\n  "lockfileVersion": 3\n}\n' > package-lock.json
}

# npm_calls — the stub npm invocations, one CLI phrase per line.
npm_calls() {
  [ -f "$NPM_LOG" ] && cat "$NPM_LOG" || true
}

# ── No lockfile: the previous default, verbatim ───────────────────────

@test "no package-lock.json: npm ci then npm run build, and no stamp" {
  run "$REPO_ROOT/bin/boucle-build"
  assert_success
  assert_output --partial "no package-lock.json"
  assert_equal "$(npm_calls | paste -sd, -)" "ci,run build"
  [ ! -e node_modules/.boucle-build-stamp ]
}

# ── Fresh tree: install, stamp, build ─────────────────────────────────

@test "fresh tree: installs, stamps the tree with the lockfile hash and Node major, then builds" {
  write_lockfile
  run "$REPO_ROOT/bin/boucle-build"
  assert_success
  assert_equal "$(npm_calls | paste -sd, -)" "ci,run build"
  # <64 hex chars> <node major> — the fingerprint the next job compares.
  run grep -qE '^[0-9a-f]{64} 22$' node_modules/.boucle-build-stamp
  assert_success
}

# ── A tree the stamp vouches for: no install ──────────────────────────

@test "matching stamp and untouched tree: npm ci is skipped, the build still runs" {
  write_lockfile
  run "$REPO_ROOT/bin/boucle-build"
  assert_success
  : > "$NPM_LOG"
  run "$REPO_ROOT/bin/boucle-build"
  assert_success
  assert_output --partial "npm ci skipped"
  assert_equal "$(npm_calls | paste -sd, -)" "run build"
}

# ── Every way the tree stops matching ─────────────────────────────────

@test "changed lockfile: reinstalls even though the tree is untouched" {
  write_lockfile
  run "$REPO_ROOT/bin/boucle-build"
  assert_success
  : > "$NPM_LOG"
  printf '{\n  "name": "fixture",\n  "lockfileVersion": 3,\n  "x": 1\n}\n' > package-lock.json
  run "$REPO_ROOT/bin/boucle-build"
  assert_success
  assert_output --partial "changed since the install"
  assert_equal "$(npm_calls | paste -sd, -)" "ci,run build"
}

@test "different Node major: reinstalls (native addons are not portable across majors)" {
  write_lockfile
  run "$REPO_ROOT/bin/boucle-build"
  assert_success
  : > "$NPM_LOG"
  run env STUB_NODE_VERSION=v24.0.0 "$REPO_ROOT/bin/boucle-build"
  assert_success
  assert_output --partial "changed since the install"
  assert_equal "$(npm_calls | paste -sd, -)" "ci,run build"
}

@test "a file newer than the stamp: reinstalls, so the gate still proves a clean install" {
  write_lockfile
  run "$REPO_ROOT/bin/boucle-build"
  assert_success
  : > "$NPM_LOG"
  # An undeclared `npm install --no-save`, a hand patch: anything written into
  # the tree after the install must not be built on as if it were installed.
  sleep 1
  touch node_modules/.agent-wrote-here
  run "$REPO_ROOT/bin/boucle-build"
  assert_success
  assert_output --partial "written after the install"
  assert_equal "$(npm_calls | paste -sd, -)" "ci,run build"
}

@test "missing node_modules after a good install: reinstalls" {
  write_lockfile
  run "$REPO_ROOT/bin/boucle-build"
  assert_success
  rm -rf node_modules
  : > "$NPM_LOG"
  run "$REPO_ROOT/bin/boucle-build"
  assert_success
  assert_output --partial "node_modules is absent"
  assert_equal "$(npm_calls | paste -sd, -)" "ci,run build"
}

# ── Failure: no stamp to bless a partial tree ─────────────────────────

@test "failing npm ci: non-zero exit, no build, no stamp" {
  write_lockfile
  run env STUB_NPM_CI_FAIL=1 "$REPO_ROOT/bin/boucle-build"
  assert_failure
  assert_equal "$(npm_calls | paste -sd, -)" "ci"
  [ ! -e node_modules/.boucle-build-stamp ]
}

# ── The default and the flag, wired in both CI files ──────────────────

@test "default BOUCLE_BUILD_CMD is boucle-build on GitLab, GitHub and in LOOP.md" {
  # The two CI files encode the SAME loop: a default changed on one forge only
  # makes the same consumer behave differently per forge (LESSONS.yml #102).
  run grep -qF 'BOUCLE_BUILD_CMD: "boucle-build"' "$REPO_ROOT/.gitlab-ci.yml"
  assert_success "GitLab default is not boucle-build"
  run grep -qF "vars.BOUCLE_BUILD_CMD || 'boucle-build'" "$REPO_ROOT/.github/workflows/boucle.yml"
  assert_success "GitHub default is not boucle-build"
  run grep -qF '| `BOUCLE_BUILD_CMD` | `boucle-build` |' "$REPO_ROOT/LOOP.md"
  assert_success "LOOP.md variable table does not document the default"
}

@test "worker job keeps node_modules across jobs on the same host, outside the cache" {
  local block
  block=$(sed -n '/^worker:/,/^reviewer:/p' "$REPO_ROOT/.gitlab-ci.yml")
  # GIT_CLEAN_FLAGS is what actually decides: without the exclusion GitLab
  # wipes the gitignored tree before every job.
  grep -qE '^ +GIT_CLEAN_FLAGS: -ffdx -e node_modules$' <<< "$block"
  # And deliberately NOT a cache path: no archive upload/download traffic.
  ! grep -qE '^ +- node_modules$' <<< "$block"
}

@test "bin/boucle-ci puts the engine bin/ on PATH, so boucle-build resolves on GitHub too" {
  # The GitHub worker and deploy jobs invoke `$BOUCLE_HOME/bin/boucle-ci` by
  # absolute path and never add the engine bin/ to PATH themselves; GitLab's
  # before_script does. Without this export the default command exits 127
  # there. Asserted statically because no stage can be run without a forge.
  run grep -qF 'export PATH="$BOUCLE_HOME/bin:$PATH"' "$REPO_ROOT/bin/boucle-ci"
  assert_success
}
