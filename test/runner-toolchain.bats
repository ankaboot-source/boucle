#!/usr/bin/env bats
#
# test/runner-toolchain.bats — the image and the pipeline must agree on what
# is installed, and on which runners may pick a job up.
#
# Two failures this file exists to catch, both observed:
#
#   1. A job with NO `tags:` field is eligible for ANY runner, including a
#      TAGGED SHELL EXECUTOR. A shell executor ignores `image:` entirely, so
#      the agents image is simply not there — and the before_script installs
#      glab/jcode/node but never moli, merman-cli or python3. `triage` is the
#      worst case: it calls bin/render-preview AND bin/check-mermaid, and
#      check-mermaid's "parser unavailable" exit (3) is treated as a PASS, so
#      the diagram gate silently stops gating.
#      LESSONS.yml #74 is the same failure, fixed on `worker` only at the time.
#
#   2. A version pinned in docker/Dockerfile.agents that no longer matches the
#      one the before_script installs. This never goes red: the guards compare
#      the installed version to the pin and reinstall on a mismatch. The image
#      just quietly stops being used — glab drifted 1.50.0 vs 1.111.0 and
#      jcode v0.73.0 vs v0.75.3, so both binaries were re-downloaded on every
#      single job while the image shipped them.
#
# These read the files, not the prose: a pin bumped in one place only is a
# red test, not a silent re-download.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  DOCKERFILE="docker/Dockerfile.agents"
}

# arg_of <name> — the default of `ARG <name>=...` in the Dockerfile.
arg_of() {
  sed -n "s/^ARG $1=\(.*\)$/\1/p" "$DOCKERFILE" | head -1
}

need_yaml() {
  command -v python3 > /dev/null 2>&1 || skip "python3 not installed"
  python3 -c 'import yaml' 2> /dev/null || skip "PyYAML not installed"
}

# ── 1. every job pins its runner class ────────────────────────────────

@test "gitlab: every job declares tags — none inherits 'any runner'" {
  need_yaml
  run python3 - <<'PY'
import sys, yaml
d = yaml.safe_load(open(".gitlab-ci.yml"))
reserved = {"stages", "variables", "default", "workflow", "include"}
missing = [
    name for name, job in d.items()
    if name not in reserved
    and not name.startswith(".")
    and isinstance(job, dict)
    and "tags" not in job
]
if missing:
    print("jobs with no tags: " + ", ".join(sorted(missing)))
    sys.exit(1)
PY
  assert_success
}

# ── 2. the pins agree across every file that carries them ─────────────

@test "jcode: Dockerfile pin matches the GitLab and GitHub before_scripts" {
  local docker_pin gitlab_pin github_pin
  docker_pin="$(arg_of JCODE_VERSION)"
  gitlab_pin="$(sed -n 's/.*JCODE_VERSION:-\([^}]*\)}.*/\1/p' .gitlab-ci.yml | sort -u)"
  github_pin="$(sed -n 's/.*JCODE_VERSION:-\([^}]*\)}.*/\1/p' .github/workflows/boucle.yml | sort -u)"

  [ -n "$docker_pin" ] || fail "no ARG JCODE_VERSION in $DOCKERFILE"
  # sort -u collapses the workflow's many copies: more than one line here
  # means the workflow itself disagrees with itself.
  assert_equal "$(printf '%s' "$gitlab_pin" | wc -l)" "0"
  assert_equal "$(printf '%s' "$github_pin" | wc -l)" "0"
  assert_equal "$docker_pin" "$gitlab_pin"
  assert_equal "$docker_pin" "$github_pin"
}

@test "glab: Dockerfile pin matches the GitLab before_script" {
  local docker_pin gitlab_pin
  docker_pin="$(arg_of GLAB_VERSION)"
  gitlab_pin="$(sed -n 's/^ *GLAB_VER="\([^"]*\)".*/\1/p' .gitlab-ci.yml | sort -u)"

  [ -n "$docker_pin" ] || fail "no ARG GLAB_VERSION in $DOCKERFILE"
  [ -n "$gitlab_pin" ] || fail "no GLAB_VER in .gitlab-ci.yml"
  assert_equal "$docker_pin" "$gitlab_pin"
}

@test "merman-cli: Dockerfile pins match bin/check-mermaid" {
  # Two pins, not one: the release version selects the asset to download and
  # the sha256 is what makes a tampered or corrupted archive fail instead of
  # running. The same pair lives in the Dockerfile (baked binary) and in
  # bin/check-mermaid (download fallback for a runner without the image).
  local docker_version docker_sha script_version script_sha
  docker_version="$(arg_of MERMAN_VERSION)"
  docker_sha="$(arg_of MERMAN_SHA256)"
  script_version="$(sed -n 's/^MERMAN_VERSION="\([^"]*\)"$/\1/p' bin/check-mermaid)"
  script_sha="$(sed -n 's/^MERMAN_SHA256="\([^"]*\)"$/\1/p' bin/check-mermaid)"

  [ -n "$docker_version" ] || fail "no ARG MERMAN_VERSION in $DOCKERFILE"
  [ -n "$docker_sha" ] || fail "no ARG MERMAN_SHA256 in $DOCKERFILE"
  [ -n "$script_version" ] || fail "no MERMAN_VERSION in bin/check-mermaid"
  [ -n "$script_sha" ] || fail "no MERMAN_SHA256 in bin/check-mermaid"
  assert_equal "$docker_version" "$script_version"
  assert_equal "$docker_sha" "$script_sha"
}

@test "moli: Dockerfile pin matches bin/lib/moli.sh default" {
  local docker_pin script_pin
  docker_pin="$(arg_of MOLI_VERSION)"
  script_pin="$(sed -n 's/^BOUCLE_MOLI_VERSION="${BOUCLE_MOLI_VERSION:-\([^}]*\)}".*/\1/p' bin/lib/moli.sh)"

  [ -n "$docker_pin" ] || fail "no ARG MOLI_VERSION in $DOCKERFILE"
  [ -n "$script_pin" ] || fail "no BOUCLE_MOLI_VERSION default in bin/lib/moli.sh"
  assert_equal "$docker_pin" "$script_pin"
}

@test "ferridriver: Dockerfile pins match bin/lib/ferridriver.sh defaults" {
  # Two pins, not one, for the same reason as merman-cli: the version selects
  # the release asset and the digest is what stops a swapped or corrupted
  # archive from running. bin/nav-run executes this binary against a preview,
  # so a drifted digest would not fail loudly — the resolver would just
  # re-download on every job, or worse, run what the URL served.
  local docker_version docker_sha script_version script_sha
  docker_version="$(arg_of FERRIDRIVER_VERSION)"
  docker_sha="$(arg_of FERRIDRIVER_SHA256)"
  script_version="$(sed -n 's/^BOUCLE_FERRIDRIVER_VERSION="${BOUCLE_FERRIDRIVER_VERSION:-\([^}]*\)}".*/\1/p' bin/lib/ferridriver.sh)"
  script_sha="$(sed -n 's/^BOUCLE_FERRIDRIVER_SHA256="${BOUCLE_FERRIDRIVER_SHA256:-\([^}]*\)}".*/\1/p' bin/lib/ferridriver.sh)"

  [ -n "$docker_version" ] || fail "no ARG FERRIDRIVER_VERSION in $DOCKERFILE"
  [ -n "$docker_sha" ] || fail "no ARG FERRIDRIVER_SHA256 in $DOCKERFILE"
  [ -n "$script_version" ] || fail "no BOUCLE_FERRIDRIVER_VERSION default in bin/lib/ferridriver.sh"
  [ -n "$script_sha" ] || fail "no BOUCLE_FERRIDRIVER_SHA256 default in bin/lib/ferridriver.sh"
  assert_equal "$docker_version" "$script_version"
  assert_equal "$docker_sha" "$script_sha"
}

# ── 3. the image carries what the scripts actually invoke ─────────────

@test "lychee: Dockerfile pins match bin/lib/lychee.sh defaults" {
  # Two pins, not one, for the same reason as merman-cli and ferridriver: the
  # version selects the release asset and the digest is what stops a swapped or
  # corrupted archive from running. bin/page-check drives this binary, so a
  # drifted digest would not fail loudly — the resolver would just re-download
  # on every job, or worse, run what the URL served.
  local docker_version docker_sha script_version script_sha
  docker_version="$(arg_of LYCHEE_VERSION)"
  docker_sha="$(arg_of LYCHEE_SHA256)"
  script_version="$(sed -n 's/^BOUCLE_LYCHEE_VERSION="${BOUCLE_LYCHEE_VERSION:-\([^}]*\)}".*/\1/p' bin/lib/lychee.sh)"
  script_sha="$(sed -n 's/^BOUCLE_LYCHEE_SHA256="${BOUCLE_LYCHEE_SHA256:-\([^}]*\)}".*/\1/p' bin/lib/lychee.sh)"

  [ -n "$docker_version" ] || fail "no ARG LYCHEE_VERSION in $DOCKERFILE"
  [ -n "$docker_sha" ] || fail "no ARG LYCHEE_SHA256 in $DOCKERFILE"
  [ -n "$script_version" ] || fail "no BOUCLE_LYCHEE_VERSION default in bin/lib/lychee.sh"
  [ -n "$script_sha" ] || fail "no BOUCLE_LYCHEE_SHA256 default in bin/lib/lychee.sh"
  assert_equal "$docker_version" "$script_version"
  assert_equal "$docker_sha" "$script_sha"
}

@test "axe: the vendored bundle matches its pin and reports its version" {
  # axe-core is the ORACLE of the page-check battery and the one tool it does
  # not download: the file is committed, so a verdict is reproducible from the
  # git tree alone. A digest is checked, but a digest only proves the bytes did
  # not change — it says nothing about WHICH version those bytes are. Hence
  # both halves: the sha256 of bin/vendor/axe-core/axe.min.js equals the pin in
  # bin/lib/axe.sh, and the version the bundle announces equals
  # BOUCLE_AXE_VERSION. Re-vendoring without bumping the pin, or bumping the
  # pin without re-vendoring, is a red test instead of an inscrutable verdict.
  local vendor="$PWD/bin/vendor/axe-core/axe.min.js"
  local script_sha script_version bundle_sha bundle_version

  [ -f "$vendor" ] || fail "bin/vendor/axe-core/axe.min.js is missing"
  [ -f "$PWD/bin/vendor/axe-core/LICENSE" ] \
    || fail "bin/vendor/axe-core/LICENSE is missing (MPL-2.0 requires the licence next to the file)"

  script_sha="$(sed -n 's/^BOUCLE_AXE_SHA256="${BOUCLE_AXE_SHA256:-\([^}]*\)}".*/\1/p' bin/lib/axe.sh)"
  script_version="$(sed -n 's/^BOUCLE_AXE_VERSION="${BOUCLE_AXE_VERSION:-\([^}]*\)}".*/\1/p' bin/lib/axe.sh)"
  [ -n "$script_sha" ] || fail "no BOUCLE_AXE_SHA256 default in bin/lib/axe.sh"
  [ -n "$script_version" ] || fail "no BOUCLE_AXE_VERSION default in bin/lib/axe.sh"

  bundle_sha="$(sha256sum "$vendor" | awk '{print $1}')"
  assert_equal "$bundle_sha" "$script_sha"

  # The banner is the first line: `/*! axe v4.14.1`.
  bundle_version="$(head -1 "$vendor" | sed -n 's#^/\*! axe v\([0-9][0-9.]*\).*#\1#p')"
  [ -n "$bundle_version" ] || fail "cannot read the axe version banner from $vendor"
  assert_equal "$bundle_version" "$script_version"
}

@test "image: apt installs every non-slim binary the scripts call" {
  # The Debian slim base carries under a hundred packages. None of these is
  # among them,
  # and every one has a call site:
  #   make, g++  — npm ci (node-gyp), bin/check-bootstrap.sh
  #   procps     — pgrep, bin/jc RSS sampler
  #   time       — /usr/bin/time, bin/jc peak RSS
  #   unzip      — bin/forge/github.sh artifact unpack
  #   python3    — worker screenshot server, bin/check-lessons
  local installed
  # The package list is the indented, backslash-continued block under
  # `apt-get install`. Read it as tokens — a regex would have to escape both
  # the trailing backslash and the `+` in `g++`.
  installed="$(sed -n '/apt-get install/,/rm -rf \/var\/lib\/apt/p' "$DOCKERFILE" \
    | sed -n 's/^ \{4,\}\([a-z0-9+.-]*\) \\$/\1/p')"

  for pkg in make g++ procps time unzip python3 jq git curl; do
    printf '%s\n' "$installed" | grep -qxF "$pkg" \
      || fail "$DOCKERFILE does not apt-install '$pkg' (installs: $(printf '%s ' $installed))"
  done
}

@test "image: moli's shared libraries are installed, not just the fonts it renders with" {
  # The first CI build of this Dockerfile died at `moli --version` with
  #   moli: error while loading shared libraries: libfontconfig.so.1
  #   exit code: 127
  # The fonts-* packages are font FILES — something to render WITH. They do
  # not let moli START. `ldd $(which moli)` lists libfontconfig.so.1, and
  # the node slim base ships no fontconfig at all, so without the library the image
  # cannot be BUILT, let alone used. The pair must never drift apart again:
  # whenever the Dockerfile installs moli, it installs the library too.
  local installed
  installed="$(sed -n '/apt-get install/,/rm -rf \/var\/lib\/apt/p' "$DOCKERFILE" \
    | sed -n 's/^ \{4,\}\([a-z0-9+.-]*\) \\$/\1/p')"

  run grep -q 'moli --version' "$DOCKERFILE"
  assert_success "$DOCKERFILE no longer installs moli — drop this test with the step"

  printf '%s\n' "$installed" | grep -qxF libfontconfig1 \
    || fail "$DOCKERFILE installs moli but not libfontconfig1 — moli is dynamically linked against libfontconfig.so.1 and exits 127 without it (installs: $(printf '%s ' $installed))"
}

@test "image: the build asserts its own toolchain instead of deferring to a job" {
  run grep -q 'MISSING: ' "$DOCKERFILE"
  assert_success "$DOCKERFILE has no build-time toolchain assertion"
}

@test "gitlab: the environment probe names the image-only tools" {
  # A shell executor prints a clean Environment block and then dies hundreds
  # of lines later on a binary the probe never looked for. Each of these must
  # be probed by name.
  for tool in moli python3 make merman-cli; do
    run grep -q "_probe ${tool} " .gitlab-ci.yml
    assert_success "before_script does not probe '$tool'"
  done
}

# ── 4. build-site runs the consumer's build, so it needs the toolchain ─

@test "build-site: no image override — it needs the build toolchain" {
  need_yaml
  run python3 - <<'PY'
import sys, yaml
d = yaml.safe_load(open(".gitlab-ci.yml"))
img = d["build-site"].get("image")
if img is not None:
    print("build-site pins image=%r; it runs the default build "
          "(`boucle-build`) and a bare node slim image has no make/g++ for "
          "node-gyp" % img)
    sys.exit(1)
PY
  assert_success
}

# ── gh: the GitLab pipeline needs it for the retro's upstream posts (B4) ─

@test "gh: Dockerfile pin matches the GitLab before_script" {
  local docker_pin gitlab_pin
  docker_pin="$(arg_of GH_VERSION)"
  gitlab_pin="$(sed -n 's/^ *GH_VER="\([^"]*\)".*/\1/p' .gitlab-ci.yml | sort -u)"

  [ -n "$docker_pin" ] || fail "no ARG GH_VERSION in $DOCKERFILE"
  [ -n "$gitlab_pin" ] || fail "no GH_VER in .gitlab-ci.yml"
  assert_equal "$docker_pin" "$gitlab_pin"
}

@test "gh: the GitLab before_script installs it, offline-safe" {
  # GitLab runners carry glab but never gh; without it the retro's upstream
  # posts and its digest candidate list are silently inert (fail-open). The
  # install must not be able to kill a GitLab-native job: a failed download
  # warns once.
  run grep -q 'github.com/cli/cli/releases' .gitlab-ci.yml
  assert_success
  run grep -q 'could not install gh' .gitlab-ci.yml
  assert_success
  run grep -q '_probe gh ' .gitlab-ci.yml
  assert_success
}

@test "gh: the agents image ships it and asserts it at build time" {
  run grep -q '^ARG GH_VERSION=' "$DOCKERFILE"
  assert_success
  run grep -q 'gh --version' "$DOCKERFILE"
  assert_success
  # The asserted toolchain ends with merman-cli: the diagram gate's binary
  # (#402) is held to the same build-time check as every other tool a job
  # expects from the image.
  run grep -q 'moli glab gh jcode merman-cli' "$DOCKERFILE"
  assert_success
}

# ── node: installed only when a command needs it ────────────────────────

@test "preview: enabling it no longer forces a Node install" {
  # Rendering runs through Moli (a static binary) + curl + the forge APIs:
  # nothing on the preview path executes node/npm/npx. The Node gate must
  # therefore not look at BOUCLE_PREVIEW_DISABLE, or a consumer whose build
  # and deploy need neither npm nor wrangler still downloads a toolchain.
  need_yaml
  local gate="$BATS_TEST_TMPDIR/gate.sh"
  run python3 - "$gate" <<'PY'
import sys, yaml
script = yaml.safe_load(open(".gitlab-ci.yml"))["default"]["before_script"][0]
gate = script.split("_NEED_NODE=0", 1)[1].split('if [ "$_NEED_NODE" = "1" ]', 1)[0]
if "BOUCLE_PREVIEW_DISABLE" in gate:
    print("the Node gate still triggers on BOUCLE_PREVIEW_DISABLE")
    sys.exit(1)
with open(sys.argv[1], "w") as fh:
    fh.write("_NEED_NODE=0\n" + gate + '\nprintf "NEED_NODE=%s\\n" "$_NEED_NODE"\n')
PY
  assert_success
  run env BOUCLE_BUILD_CMD="hugo --minify" \
    BOUCLE_DEPLOY_CMD="rsync -a public/ host:/srv" \
    BOUCLE_PREVIEW_DISABLE=false \
    bash "$gate"
  assert_success
  assert_output "NEED_NODE=0"
}

# ── deploy: npx installs the target's tool on demand ────────────────────

@test "deploy: the before_script does not pre-install wrangler" {
  # wrangler is the tool of the DEFAULT deploy target (Cloudflare Pages),
  # not a boucle dependency: `npx --yes` fetches it on demand and the .npm
  # cache keeps the resolved version. The old global install ran on every
  # job and, muted with `|| true`, failed silently wherever npm could not
  # reach the registry.
  run grep -c 'npm install -g wrangler' .gitlab-ci.yml
  assert_output "0"
  run grep -c 'Installing wrangler' .gitlab-ci.yml
  assert_output "0"
}

@test "deploy: the default command lets npx install wrangler" {
  need_yaml
  run python3 - <<'PY'
import re, sys, yaml
cmd = str(yaml.safe_load(open(".gitlab-ci.yml"))["variables"]["BOUCLE_DEPLOY_CMD"])
expr = yaml.safe_load(open(".github/workflows/boucle.yml"))["env"]["BOUCLE_DEPLOY_CMD"]
m = re.search(r"vars\.BOUCLE_DEPLOY_CMD \|\| '([^']*)'", expr)
if not m:
    print("GitHub default is not a vars fallback: %r" % expr)
    sys.exit(1)
for name, value in (("GitLab", cmd), ("GitHub", m.group(1))):
    if not value.startswith("npx --yes wrangler pages deploy"):
        print("%s default is %r, not an npx --yes wrangler deploy" % (name, value))
        sys.exit(1)
PY
  assert_success
}
