#!/usr/bin/env bats
# test/front-impact.bats — deterministic front-impact gate (#386).
#
# boucle_front_impact decides, from the branch diff and the working tree
# alone, whether a change may touch the front. Three verdicts:
#   yes           — a changed path is declared front (BOUCLE_FRONT_PATHS);
#   none          — every changed path is non-front; the only verdict that
#                   lets the worker skip the preview;
#   undetermined  — anything else (a path outside every list, an empty
#                   change list, a git failure); the preview stays.
# Return code: 0 for yes and undetermined, 1 for none only.
# Every test runs against a throwaway git repository: no network, no forge.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'

  REPO=$(mktemp -d)
  git init -q --bare "$REPO/origin.git"
  git init -q "$REPO/work"
  git -C "$REPO/work" symbolic-ref HEAD refs/heads/main
  git -C "$REPO/work" config user.email tests@boucle.local
  git -C "$REPO/work" config user.name boucle-tests
  mkdir -p "$REPO/work/src/pages" "$REPO/work/scripts" "$REPO/work/test"
  echo base > "$REPO/work/README.md"
  echo base > "$REPO/work/src/pages/index.astro"
  echo base > "$REPO/work/scripts/notify.mjs"
  echo base > "$REPO/work/test/old.bats"
  git -C "$REPO/work" add -A
  git -C "$REPO/work" commit -qm base
  git -C "$REPO/work" remote add origin "$REPO/origin.git"
  git -C "$REPO/work" push -q -u origin main

  unset BOUCLE_PROFILE BOUCLE_FRONT_PATHS BOUCLE_NONFRONT_PATHS BOUCLE_DEFAULT_BRANCH
  unset BOUCLE_FRONT_IMPACT BOUCLE_FRONT_IMPACT_REASON BOUCLE_FRONT_IMPACT_FILES
  forge_issue_get() { :; } # keep forge_init from sourcing a real backend
  ROOT=$(pwd)
  # shellcheck disable=SC1091
  source lib/boucle.sh
  cd "$REPO/work" || exit 1
}

teardown() {
  cd / || true
  rm -rf "$REPO"
}

# commit_change <path> [content]
commit_change() {
  local p="$1" c="${2:-change}"
  mkdir -p "$(dirname "$p")"
  printf '%s\n' "$c" > "$p"
  git add "$p"
  git commit -qm "change $p"
}

# gate — run boucle_front_impact and keep its return code in RC.
gate() {
  RC=0
  boucle_front_impact || RC=$?
}

# ── Function and purity ───────────────────────────────────────────────

@test "defines boucle_front_impact and the glob matcher" {
  run grep -E '^boucle_front_impact\(\)' "$ROOT/lib/boucle.sh"
  assert_success
  run grep -E '^boucle_glob_match\(\)' "$ROOT/lib/boucle.sh"
  assert_success
}

@test "boucle_front_impact writes nothing on stdout" {
  commit_change README.md
  out=$(boucle_front_impact 2> /dev/null || true)
  [ -z "$out" ]
}

# ── Verdicts ───────────────────────────────────────────────────────────

@test "every changed path non-front: none, return 1, the changed paths listed" {
  commit_change README.md
  commit_change test/old.bats
  gate
  [ "$RC" -eq 1 ]
  [ "$BOUCLE_FRONT_IMPACT" = none ]
  [ "$BOUCLE_FRONT_IMPACT_FILES" = "README.md, test/old.bats" ]
}

@test "a changed path outside every list: undetermined, return 0, the path in the reason" {
  commit_change scripts/notify.mjs
  gate
  [ "$RC" -eq 0 ]
  [ "$BOUCLE_FRONT_IMPACT" = undetermined ]
  [ "$BOUCLE_FRONT_IMPACT_FILES" = "scripts/notify.mjs" ]
  case "$BOUCLE_FRONT_IMPACT_REASON" in
    *scripts/notify.mjs*) ;;
    *) fail "reason does not name the path: $BOUCLE_FRONT_IMPACT_REASON" ;;
  esac
}

@test "a path in BOUCLE_FRONT_PATHS: yes, return 0" {
  BOUCLE_FRONT_PATHS="src/**"
  commit_change src/pages/index.astro
  gate
  [ "$RC" -eq 0 ]
  [ "$BOUCLE_FRONT_IMPACT" = yes ]
  [ "$BOUCLE_FRONT_IMPACT_FILES" = "src/pages/index.astro" ]
}

@test "BOUCLE_FRONT_PATHS wins over BOUCLE_NONFRONT_PATHS" {
  BOUCLE_FRONT_PATHS="docs/**"
  BOUCLE_NONFRONT_PATHS="docs/**"
  commit_change docs/guide.md
  gate
  [ "$RC" -eq 0 ]
  [ "$BOUCLE_FRONT_IMPACT" = yes ]
}

@test "BOUCLE_FRONT_PATHS wins over the built-in non-front defaults" {
  BOUCLE_FRONT_PATHS="README.md"
  commit_change README.md
  gate
  [ "$RC" -eq 0 ]
  [ "$BOUCLE_FRONT_IMPACT" = yes ]
}

@test "BOUCLE_FRONT_PATHS=** keeps the preview for a change the defaults call non-front" {
  BOUCLE_FRONT_PATHS="**"
  commit_change README.md
  gate
  [ "$RC" -eq 0 ]
  [ "$BOUCLE_FRONT_IMPACT" = yes ]
}

@test "BOUCLE_NONFRONT_PATHS extends the built-in non-front defaults" {
  BOUCLE_NONFRONT_PATHS="scripts/** infra/**"
  commit_change scripts/notify.mjs
  commit_change infra/main.tf
  gate
  [ "$RC" -eq 1 ]
  [ "$BOUCLE_FRONT_IMPACT" = none ]
}

@test "one unknown path among declared non-front paths: undetermined, the unknown path in the reason" {
  BOUCLE_NONFRONT_PATHS="scripts/**"
  commit_change scripts/notify.mjs
  commit_change infra/main.tf
  gate
  [ "$RC" -eq 0 ]
  [ "$BOUCLE_FRONT_IMPACT" = undetermined ]
  case "$BOUCLE_FRONT_IMPACT_REASON" in
    *infra/main.tf*) ;;
    *) fail "reason does not name the unknown path: $BOUCLE_FRONT_IMPACT_REASON" ;;
  esac
}

@test "BOUCLE_PROFILE=infra: none, whatever changed" {
  BOUCLE_PROFILE=infra
  commit_change src/pages/index.astro
  gate
  [ "$RC" -eq 1 ]
  [ "$BOUCLE_FRONT_IMPACT" = none ]
}

# ── What counts as a changed path ──────────────────────────────────────

@test "a rename away from a front path is still a front change" {
  BOUCLE_FRONT_PATHS="src/**"
  BOUCLE_NONFRONT_PATHS="docs/**"
  mkdir docs
  git mv src/pages/index.astro docs/index.txt
  git commit -qm "rename"
  gate
  [ "$RC" -eq 0 ]
  [ "$BOUCLE_FRONT_IMPACT" = yes ]
}

@test "a rename between two non-front paths: none" {
  git mv test/old.bats test/new.bats
  git commit -qm "rename"
  gate
  [ "$RC" -eq 1 ]
  [ "$BOUCLE_FRONT_IMPACT" = none ]
  [ "$BOUCLE_FRONT_IMPACT_FILES" = "test/new.bats, test/old.bats" ]
}

@test "a deleted front path: yes" {
  BOUCLE_FRONT_PATHS="src/**"
  git rm -q src/pages/index.astro
  git commit -qm "delete"
  gate
  [ "$RC" -eq 0 ]
  [ "$BOUCLE_FRONT_IMPACT" = yes ]
}

@test "an uncommitted modification of a front path: yes" {
  BOUCLE_FRONT_PATHS="src/**"
  commit_change README.md
  echo edited > src/pages/index.astro
  gate
  [ "$RC" -eq 0 ]
  [ "$BOUCLE_FRONT_IMPACT" = yes ]
}

@test "an untracked file outside every list: undetermined" {
  commit_change README.md
  echo new > scripts/new.mjs
  gate
  [ "$RC" -eq 0 ]
  [ "$BOUCLE_FRONT_IMPACT" = undetermined ]
}

@test "an ignored file is not a change" {
  commit_change README.md
  echo dist/ > .gitignore
  git add .gitignore
  git commit -qm "ignore"
  mkdir -p dist
  echo build > dist/index.html
  gate
  [ "$RC" -eq 1 ]
  [ "$BOUCLE_FRONT_IMPACT" = none ]
}

# ── Fail-open ──────────────────────────────────────────────────────────

@test "an empty change list: undetermined, return 0" {
  gate
  [ "$RC" -eq 0 ]
  [ "$BOUCLE_FRONT_IMPACT" = undetermined ]
}

@test "no default-branch ref: undetermined, return 0" {
  commit_change README.md
  git update-ref -d refs/remotes/origin/main
  git symbolic-ref -d refs/remotes/origin/HEAD 2> /dev/null || true
  gate
  [ "$RC" -eq 0 ]
  [ "$BOUCLE_FRONT_IMPACT" = undetermined ]
}

@test "a failing git: undetermined, return 0" {
  commit_change README.md
  git() { return 128; }
  gate
  [ "$RC" -eq 0 ]
  [ "$BOUCLE_FRONT_IMPACT" = undetermined ]
}

# ── Glob grammar ────────────────────────────────────────────────────────

@test "glob: * stays inside one path segment" {
  boucle_glob_match README.md '*.md'
  ! boucle_glob_match docs/README.md '*.md'
  boucle_glob_match src/pages/index.astro 'src/pages/*.astro'
  ! boucle_glob_match src/pages/blog/index.astro 'src/pages/*.astro'
}

@test "glob: ** crosses path segments" {
  boucle_glob_match a.test.js '**/*.test.*'
  boucle_glob_match src/lib/a.test.tsx '**/*.test.*'
  boucle_glob_match src/a.ts 'src/**'
  boucle_glob_match src/x/y.ts 'src/**'
  ! boucle_glob_match srcx/a.ts 'src/**'
}

@test "glob: a/**/b matches a/b and a/x/b" {
  boucle_glob_match a/b 'a/**/b'
  boucle_glob_match a/x/y/b 'a/**/b'
  ! boucle_glob_match ab 'a/**/b'
}

@test "glob: ** alone matches every path" {
  boucle_glob_match README.md '**'
  boucle_glob_match src/pages/index.astro '**'
}

@test "glob: ? is one character inside a segment" {
  boucle_glob_match sa.mjs 's?.mjs'
  ! boucle_glob_match sb/c.mjs 's?.mjs'
}

@test "glob: regex metacharacters in a path are literal" {
  boucle_glob_match v1.2.md 'v1.2.md'
  ! boucle_glob_match v1x2.md 'v1.2.md'
  boucle_glob_match a+b.md 'a+b.md'
  ! boucle_glob_match a-b.md 'a+b.md'
}

# ── Built-in non-front defaults ────────────────────────────────────────

@test "built-in defaults: root Markdown, licence and repo metadata are non-front" {
  for f in AGENTS.md LICENSE.md LICENSE CHANGELOG.md .gitignore .editorconfig; do
    commit_change "$f"
  done
  gate
  [ "$RC" -eq 1 ]
  [ "$BOUCLE_FRONT_IMPACT" = none ]
}

@test "built-in defaults: forge, CI, engine tooling and tests are non-front" {
  for f in .gitlab-ci.yml .github/workflows/ci.yml .boucle/bin/x .jcode/agents/worker.md test/x.bats tests/y.bats src/lib/a.test.ts; do
    commit_change "$f"
  done
  gate
  [ "$RC" -eq 1 ]
  [ "$BOUCLE_FRONT_IMPACT" = none ]
}

@test "built-in defaults: docs/** is not non-front by default" {
  commit_change docs/guide.md
  gate
  [ "$RC" -eq 0 ]
  [ "$BOUCLE_FRONT_IMPACT" = undetermined ]
}

@test "built-in defaults: root Markdown is a page in a Jekyll repository" {
  touch _config.yml
  git add _config.yml
  git commit -qm jekyll
  git push -q origin HEAD:main
  commit_change README.md
  gate
  [ "$RC" -eq 0 ]
  [ "$BOUCLE_FRONT_IMPACT" = undetermined ]
}

# ── MR line ────────────────────────────────────────────────────────────

@test "boucle_front_impact_preview_line: the none line carries the changed paths" {
  commit_change README.md
  commit_change test/old.bats
  gate
  run boucle_front_impact_preview_line
  assert_success
  assert_output "Preview: none — no front-end impact: every changed file is outside the front surface (README.md, test/old.bats). Reviewed via diff."
}

@test "boucle_front_impact_preview_line: bounds a long file list" {
  for i in 1 2 3 4 5 6 7 8 9 10; do
    commit_change "file$i.md"
  done
  gate
  run boucle_front_impact_preview_line
  assert_success
  case "$output" in
    *"file1.md, file10.md, file2.md, file3.md, file4.md, file5.md, file6.md, file7.md … (+2 more)"*) ;;
    *) fail "unbounded or malformed file list: $output" ;;
  esac
}

@test "boucle_front_impact_preview_line: the infra profile line names its cause" {
  BOUCLE_PROFILE=infra
  commit_change src/pages/index.astro
  gate
  run boucle_front_impact_preview_line
  assert_success
  assert_output "Preview: none — no front-end impact: this repository publishes no site (BOUCLE_PROFILE=infra). Reviewed via diff."
}

@test "boucle_front_impact_preview_line: empty for any verdict other than none" {
  commit_change scripts/notify.mjs
  gate
  run boucle_front_impact_preview_line
  assert_success
  assert_output ""
}
