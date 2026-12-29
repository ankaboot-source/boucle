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
  bats_require_minimum_version 1.5.0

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

  # No ambient forge identity: the CLI tests must never reach a real project.
  unset BOUCLE_HOME BOUCLE_FORGE BOUCLE_FORGE_HOST BOUCLE_PROJECT_ID BOUCLE_PROJECT_PATH BOUCLE_TOKEN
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
  run ! boucle_glob_match docs/README.md '*.md'
  boucle_glob_match src/pages/index.astro 'src/pages/*.astro'
  run ! boucle_glob_match src/pages/blog/index.astro 'src/pages/*.astro'
}

@test "glob: ** crosses path segments" {
  boucle_glob_match a.test.js '**/*.test.*'
  boucle_glob_match src/lib/a.test.tsx '**/*.test.*'
  boucle_glob_match src/a.ts 'src/**'
  boucle_glob_match src/x/y.ts 'src/**'
  run ! boucle_glob_match srcx/a.ts 'src/**'
}

@test "glob: a/**/b matches a/b and a/x/b" {
  boucle_glob_match a/b 'a/**/b'
  boucle_glob_match a/x/y/b 'a/**/b'
  run ! boucle_glob_match ab 'a/**/b'
}

@test "glob: ** alone matches every path" {
  boucle_glob_match README.md '**'
  boucle_glob_match src/pages/index.astro '**'
}

@test "glob: ? is one character inside a segment" {
  boucle_glob_match sa.mjs 's?.mjs'
  run ! boucle_glob_match sb/c.mjs 's?.mjs'
}

@test "glob: ? is one character even when it takes several bytes" {
  boucle_glob_match café.md 'caf?.md'
  run ! boucle_glob_match caféé.md 'caf?.md'
  run ! boucle_glob_match caf.md 'caf?.md'
}

@test "glob: regex metacharacters in a path are literal" {
  boucle_glob_match v1.2.md 'v1.2.md'
  run ! boucle_glob_match v1x2.md 'v1.2.md'
  boucle_glob_match a+b.md 'a+b.md'
  run ! boucle_glob_match a-b.md 'a+b.md'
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

@test "built-in defaults: a component story is not non-front (Storybook builds from it)" {
  commit_change src/components/Button.stories.tsx
  gate
  [ "$RC" -eq 0 ]
  [ "$BOUCLE_FRONT_IMPACT" = undetermined ]
}

@test "built-in defaults: root Markdown is a page for the generators that read the repository root" {
  for cfg in _config.yml _config.yaml _config.toml .eleventy.js eleventy.config.js eleventy.config.mjs \
    eleventy.config.cjs eleventy.config.ts .vitepress/config.mts _quarto.yml; do
    git checkout -q -B probe main
    commit_change "$cfg"
    git push -qf origin HEAD:main
    commit_change about.md
    gate
    [ "$BOUCLE_FRONT_IMPACT" = undetermined ] || fail "$cfg: about.md judged $BOUCLE_FRONT_IMPACT"
    [ "$RC" -eq 0 ]
  done
}

@test "built-in defaults: Eleventy without a config file is recognized from package.json" {
  commit_change package.json '{"devDependencies":{"@11ty/eleventy":"^3.0.0"}}'
  git push -q origin HEAD:main
  commit_change about.md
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
  assert_output "Preview: none — no front-end impact: every changed file is outside the front surface (README.md, test/old.bats). Reviewed via diff. <!-- boucle:front-impact v=1 result=none -->"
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
  assert_output "Preview: none — no front-end impact: this repository publishes no site (BOUCLE_PROFILE=infra). Reviewed via diff. <!-- boucle:front-impact v=1 result=none -->"
}

@test "boucle_front_impact_preview_line: empty for any verdict other than none" {
  commit_change scripts/notify.mjs
  gate
  run boucle_front_impact_preview_line
  assert_success
  assert_output ""
}

# ── Worker wiring (#386) ─────────────────────────────────────────────────
#
# The worker reads the verdict through two predicates and computes it once,
# after the rebase and before the build gate, so the deploy, the marker, the
# screenshots and the MR description all follow the same answer.

source_worker() {
  # shellcheck disable=SC1091
  source "$ROOT/lib/boucle-ci/worker.sh"
}

@test "worker_deploys_preview: none skips a deploy the modes ask for" {
  source_worker
  if BOUCLE_DEPLOY_MODE=self BOUCLE_REVIEW_MODE=preview BOUCLE_DEPLOY_CMD=true \
    BOUCLE_DEPLOY_PROVIDER= BOUCLE_FRONT_IMPACT=none worker_deploys_preview; then
    fail "the deploy ran although the change has no front impact"
  fi
}

@test "worker_deploys_preview: yes, undetermined and an unset verdict keep the deploy" {
  source_worker
  for verdict in yes undetermined ""; do
    BOUCLE_DEPLOY_MODE=self BOUCLE_REVIEW_MODE=preview BOUCLE_DEPLOY_CMD=true \
      BOUCLE_DEPLOY_PROVIDER= BOUCLE_FRONT_IMPACT=$verdict worker_deploys_preview
  done
}

@test "worker_deploys_preview: the deploy modes still decide first" {
  source_worker
  if BOUCLE_DEPLOY_MODE=external BOUCLE_REVIEW_MODE=preview BOUCLE_DEPLOY_CMD=true \
    BOUCLE_DEPLOY_PROVIDER= BOUCLE_FRONT_IMPACT=yes worker_deploys_preview; then
    fail "external mode deployed a preview"
  fi
}

@test "worker_captures_screenshots: none skips the capture in screenshot mode" {
  source_worker
  for mode_provider in "preview github-pages" "preview gitlab-pages" "screenshot ''"; do
    read -r mode provider <<< "$mode_provider"
    if BOUCLE_DEPLOY_MODE=self BOUCLE_REVIEW_MODE=$mode BOUCLE_DEPLOY_PROVIDER=$provider \
      BOUCLE_FRONT_IMPACT=none worker_captures_screenshots; then
      fail "screenshots captured although the change has no front impact ($mode / $provider)"
    fi
  done
}

@test "worker_captures_screenshots: yes, undetermined and an unset verdict keep the capture" {
  source_worker
  for verdict in yes undetermined ""; do
    BOUCLE_DEPLOY_MODE=self BOUCLE_REVIEW_MODE=preview BOUCLE_DEPLOY_PROVIDER=github-pages \
      BOUCLE_FRONT_IMPACT=$verdict worker_captures_screenshots
  done
}

@test "worker_captures_screenshots: a provider with a per-branch preview never captures" {
  source_worker
  if BOUCLE_DEPLOY_MODE=self BOUCLE_REVIEW_MODE=preview BOUCLE_DEPLOY_PROVIDER=cloudflare \
    BOUCLE_FRONT_IMPACT=yes worker_captures_screenshots; then
    fail "screenshots captured where a per-branch preview exists"
  fi
}

@test "worker_set_preview_line: none gives the no-front-impact line" {
  source_worker
  commit_change README.md
  gate
  BOUCLE_FRONT_IMPACT=none BOUCLE_FRONT_IMPACT_FILES="README.md" worker_set_preview_line "" ""
  [ "$preview_line" = "Preview: none — no front-end impact: every changed file is outside the front surface (README.md). Reviewed via diff. <!-- boucle:front-impact v=1 result=none -->" ]
}

@test "worker_set_preview_line: a preview URL keeps its line" {
  source_worker
  BOUCLE_FRONT_IMPACT=yes worker_set_preview_line "https://abc.pages.dev" ""
  [ "$preview_line" = "Preview: https://abc.pages.dev" ]
}

@test "worker_set_preview_line: screenshots keep their block, images inline" {
  source_worker
  BOUCLE_FRONT_IMPACT=undetermined worker_set_preview_line "" "**Desktop**

 ![Screenshot 1440x900](/uploads/a.png)

"
  [ "$preview_line" = "### Screenshots (screenshot review mode)

**Desktop**

 ![Screenshot 1440x900](/uploads/a.png)

" ]
}

@test "worker_set_preview_line: a declarative Pages site keeps the site line" {
  source_worker
  BOUCLE_DEPLOY_PROVIDER=gitlab-pages boucle_site_url="https://up.pages.example.org"
  BOUCLE_FRONT_IMPACT=undetermined worker_set_preview_line "" ""
  [ "$preview_line" = "Site (gitlab-pages): https://up.pages.example.org — no per-branch preview; reviewed via diff" ]
}

@test "worker_set_preview_line: an undetermined verdict with nothing to show keeps the diff-review line" {
  source_worker
  BOUCLE_FRONT_IMPACT=undetermined worker_set_preview_line "" ""
  [ "$preview_line" = "Diff review (no preview deploy — BOUCLE_DEPLOY_CMD empty)" ]
}

@test "worker_front_impact_gate: keeps the verdict and the reason of boucle_front_impact" {
  source_worker
  boucle_front_impact() {
    BOUCLE_FRONT_IMPACT=none
    BOUCLE_FRONT_IMPACT_REASON="every changed path is non-front"
    return 1
  }
  # Not `run` and not $(…): both run the gate in a subshell, and the verdict
  # is set in the calling shell.
  worker_front_impact_gate > "$BATS_TEST_TMPDIR/gate.log"
  [ "$BOUCLE_FRONT_IMPACT" = none ]
  [ "$BOUCLE_FRONT_IMPACT_REASON" = "every changed path is non-front" ]
  run cat "$BATS_TEST_TMPDIR/gate.log"
  assert_output --partial "[boucle] front-impact: none — every changed path is non-front; no preview deploy and no screenshot"
}

@test "worker: the verdict is computed once, after the rebase and before the build gate" {
  run awk '/# ── Rebase before build/ { r = NR } /^  worker_front_impact_gate$/ { g = NR } /# ── Build gate \(#53\)/ { b = NR } END { print r, g, b }' "$ROOT/lib/boucle-ci/worker.sh"
  read -r r g b <<< "$output"
  [ "$r" -gt 0 ] && [ "$g" -gt "$r" ] && [ "$b" -gt "$g" ]
}

@test "worker: the deploy and the screenshots go through the two predicates only" {
  run grep -cE 'boucle_worker_should_deploy|boucle_is_screenshot_review_effective' "$ROOT/lib/boucle-ci/worker.sh"
  # one call each, inside the predicate definitions
  [ "$output" = 2 ]
}

# ── Reviewer: what the reviewer grades ───────────────────────────────────

@test "boucle_review_is_diff: the diff review mode is configured" {
  BOUCLE_REVIEW_MODE=diff
  boucle_review_is_diff "https://abc.pages.dev" "Preview: https://abc.pages.dev"
}

@test "boucle_review_is_diff: no preview URL and no screenshot mode" {
  BOUCLE_REVIEW_MODE=preview BOUCLE_DEPLOY_PROVIDER=
  boucle_review_is_diff "" ""
}

@test "boucle_review_is_diff: a preview URL is graded against the site" {
  BOUCLE_REVIEW_MODE=preview BOUCLE_DEPLOY_PROVIDER=
  run ! boucle_review_is_diff "https://abc.pages.dev" "Preview: https://abc.pages.dev"
}

@test "boucle_review_is_diff: screenshot mode without the marker is graded against the screenshots" {
  BOUCLE_REVIEW_MODE=preview BOUCLE_DEPLOY_PROVIDER=gitlab-pages
  run ! boucle_review_is_diff "" "### Screenshots (screenshot review mode)"
}

@test "boucle_review_is_diff: the marker the worker writes turns screenshot mode into a diff review" {
  for mode in preview screenshot; do
    for provider in github-pages gitlab-pages ""; do
      BOUCLE_REVIEW_MODE=$mode BOUCLE_DEPLOY_PROVIDER=$provider \
        boucle_review_is_diff "" "Preview: none — … Reviewed via diff. <!-- boucle:front-impact v=1 result=none -->"
    done
  done
}

@test "boucle_review_is_diff: a marker of another result or version is not the worker's none" {
  BOUCLE_REVIEW_MODE=preview BOUCLE_DEPLOY_PROVIDER=gitlab-pages
  run ! boucle_review_is_diff "" "<!-- boucle:front-impact v=1 result=yes -->"
  run ! boucle_review_is_diff "" "<!-- boucle:front-impact v=2 result=none -->"
}

@test "reviewer stage: the review mode follows boucle_review_is_diff over the preview URL and the MR description" {
  run grep -cF 'if boucle_review_is_diff "$PREVIEW_URL" "$MR_DESCRIPTION"; then' "$ROOT/lib/boucle-ci/reviewer.sh"
  [ "$output" = 1 ]
  run grep -cF '[ -z "$PREVIEW_URL" ] && ! boucle_is_screenshot_review_effective' "$ROOT/lib/boucle-ci/reviewer.sh"
  [ "$output" = 0 ]
}

@test "boucle_mr_has_no_front_impact: true only for the worker's marker" {
  boucle_mr_has_no_front_impact "text
Preview: none — x. <!-- boucle:front-impact v=1 result=none -->
more"
  run ! boucle_mr_has_no_front_impact "Preview: none — x."
  run ! boucle_mr_has_no_front_impact ""
}

@test "reviewer stage: the prompt flag follows boucle_mr_has_no_front_impact" {
  run grep -A1 -F 'if boucle_mr_has_no_front_impact "$MR_DESCRIPTION"; then' "$ROOT/lib/boucle-ci/reviewer.sh"
  assert_success
  assert_output --partial 'export BOUCLE_FRONT_IMPACT_NONE=1'
}

# ── CLI: bin/boucle front-impact ─────────────────────────────────────────
#
# The harness asks the same rule as the worker. Exit 1 prints the
# `Preview: none` line to paste in the MR; exit 0 prints the reason the MR
# must carry a preview URL or an embedded screenshot.

cli() {
  (cd "$REPO/work" && "$ROOT/bin/boucle" front-impact "$@")
}

@test "front-impact: no front impact — exit 1, the Preview: none line to paste" {
  commit_change README.md
  # The rule's inputs are logged on stderr; stdout is the line to paste.
  run --separate-stderr cli
  [ "$status" -eq 1 ]
  assert_output "Preview: none — no front-end impact: every changed file is outside the front surface (README.md). Reviewed via diff. <!-- boucle:front-impact v=1 result=none -->"
  case "$stderr" in
    *"[boucle] front-impact rule: BOUCLE_PROFILE=unset BOUCLE_FRONT_PATHS=unset BOUCLE_NONFRONT_PATHS=unset"*) ;;
    *) fail "the rule's inputs are not logged on stderr: $stderr" ;;
  esac
}

@test "front-impact: a path outside every list — exit 0, the path and what the MR must carry" {
  commit_change scripts/notify.mjs
  run cli
  [ "$status" -eq 0 ]
  assert_output --partial "front-impact: undetermined"
  assert_output --partial "scripts/notify.mjs"
  assert_output --partial "BOUCLE_FRONT_PATHS or BOUCLE_NONFRONT_PATHS"
  assert_output --partial "The MR MUST carry a preview URL or an embedded screenshot"
}

@test "front-impact: a front path — exit 0, yes" {
  commit_change src/pages/index.astro
  BOUCLE_FRONT_PATHS="src/**" run cli
  [ "$status" -eq 0 ]
  assert_output --partial "front-impact: yes"
  assert_output --partial "src/pages/index.astro"
  assert_output --partial "The MR MUST carry a preview URL or an embedded screenshot"
}

@test "front-impact: nothing to list — exit 0, undetermined, no path to declare" {
  run cli
  [ "$status" -eq 0 ]
  assert_output --partial "front-impact: undetermined"
  refute_output --partial "BOUCLE_FRONT_PATHS or BOUCLE_NONFRONT_PATHS"
}

@test "front-impact: a value declared in the root .gitlab-ci.yml top-level variables applies" {
  printf 'variables:\n  BOUCLE_NONFRONT_PATHS: "scripts/**"\n\nworker:\n  variables:\n    BOUCLE_NONFRONT_PATHS: "src/**"\n' > .gitlab-ci.yml
  commit_change scripts/notify.mjs
  run cli
  [ "$status" -eq 1 ]
  assert_output --partial "Preview: none — no front-end impact"
}

@test "front-impact: an unquoted shim value with a trailing comment applies" {
  printf 'variables:\n  BOUCLE_NONFRONT_PATHS: scripts/** # declared in the shim\n' > .gitlab-ci.yml
  commit_change scripts/notify.mjs
  run cli
  [ "$status" -eq 1 ]
  assert_output --partial "Preview: none — no front-end impact"
}

@test "front-impact: an exported value wins over the shim" {
  printf 'variables:\n  BOUCLE_NONFRONT_PATHS: "scripts/**"\n' > .gitlab-ci.yml
  commit_change scripts/notify.mjs
  BOUCLE_NONFRONT_PATHS="lib/**" run cli
  [ "$status" -eq 0 ]
}

@test "front-impact: BOUCLE_PROFILE=infra in the shim gives the infra line for any change" {
  printf 'variables:\n  BOUCLE_PROFILE: "infra"\n' > .gitlab-ci.yml
  commit_change src/pages/index.astro
  run --separate-stderr cli
  [ "$status" -eq 1 ]
  assert_output "Preview: none — no front-end impact: this repository publishes no site (BOUCLE_PROFILE=infra). Reviewed via diff. <!-- boucle:front-impact v=1 result=none -->"
}

@test "front-impact: <branch> compares against that branch of origin" {
  commit_change src/pages/index.astro
  git push -q origin HEAD:refs/heads/develop
  commit_change README.md
  run cli develop
  [ "$status" -eq 1 ]
  run cli main
  [ "$status" -eq 0 ]
  assert_output --partial "src/pages/index.astro"
}

@test "front-impact: a base branch origin does not have — exit 0, undetermined" {
  commit_change README.md
  run cli nosuchbranch
  [ "$status" -eq 0 ]
  assert_output --partial "front-impact: undetermined"
}

@test "boucle help lists front-impact" {
  run "$ROOT/bin/boucle" help
  assert_success
  assert_output --partial "front-impact [branch]"
}

@test "front-impact: the root shim applies from a subdirectory" {
  printf 'variables:\n  BOUCLE_FRONT_PATHS: "*.md"\n' > .gitlab-ci.yml
  commit_change about.md
  run bash -c 'cd "$1/work/src" && "$2/bin/boucle" front-impact' _ "$REPO" "$ROOT"
  [ "$status" -eq 0 ]
  assert_output --partial "front-impact: yes"
}

@test "front-impact: a # inside a quoted shim value is part of the value" {
  printf 'variables:\n  BOUCLE_NONFRONT_PATHS: "a #b scripts/**" # comment\n' > .gitlab-ci.yml
  commit_change scripts/notify.mjs
  run cli
  [ "$status" -eq 1 ]
}

@test "front-impact: a shim value it cannot read keeps the preview" {
  for value in '>-\n    *.md' '|\n    *.md' '\n    value: "*.md"' '"$SOME_PATHS"' '&anchor "*.md"'; do
    git checkout -q -B probe origin/main
    printf "variables:\n  BOUCLE_FRONT_PATHS: $value\n" > .gitlab-ci.yml
    commit_change about.md
    run cli
    [ "$status" -eq 0 ] || fail "exit $status for: $value"
    assert_output --partial "front-impact: undetermined"
    assert_output --partial "BOUCLE_FRONT_PATHS in .gitlab-ci.yml"
  done
}

@test "front-impact: an empty shim value is an unset one" {
  printf 'variables:\n  BOUCLE_FRONT_PATHS: ""\n  BOUCLE_NONFRONT_PATHS:\n  OTHER: x\n' > .gitlab-ci.yml
  commit_change README.md
  run cli
  [ "$status" -eq 1 ]
}

@test "front-impact: --help prints the usage, an unknown option fails" {
  run cli --help
  assert_success
  assert_output --partial "USAGE"
  run cli --nope
  [ "$status" -eq 2 ]
}

@test "GitHub workflow: every input of the rule reaches the worker" {
  for v in BOUCLE_PROFILE BOUCLE_FRONT_PATHS BOUCLE_NONFRONT_PATHS; do
    run grep -cF "  $v: \${{ vars.$v || '' }}" "$ROOT/.github/workflows/boucle.yml"
    [ "$output" = 1 ] || fail "$v is not mapped"
  done
}
