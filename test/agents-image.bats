#!/usr/bin/env bats
#
# test/agents-image.bats — bin/check-agents-image reads the pins AND the list
# of tools from docker/Dockerfile.agents, so it can never disagree with the
# Dockerfile about which tools are baked in.
#
# That rule is the whole value of the check and the one thing that can fail
# silently: an `ARG <NAME>_VERSION=<value>` spelling the awk rule no longer
# recognises produces an EMPTY pin table, and a check that measures nothing
# reports "OK" forever while the published image drifts. These tests pin the
# rule's two edges — a tool pin IS checked, an npm pin is NOT — and assert
# that an empty table is a loud failure, never a pass.
#
# `docker` is stubbed on PATH: `docker run` resolves the tool out of the
# command the script sends into the image and prints a fixture version, so no
# daemon, no image and no network are needed.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'

  TEST_DIR="$(mktemp -d)"
  STUB_DIR="$(mktemp -d)"

  # What `<tool> --version` prints inside the fake image: "<tool><TAB><output>".
  # A tool absent from this file is a tool absent from the image (the stub
  # exits non-zero, exactly as `command -v` failing inside the container does).
  export DOCKER_STUB_VERSIONS="$TEST_DIR/versions.tsv"
  : > "$DOCKER_STUB_VERSIONS"
  # Every docker invocation, one per line — asserts pull/no-pull behaviour.
  export DOCKER_STUB_LOG="$TEST_DIR/docker.log"
  : > "$DOCKER_STUB_LOG"
  # `docker info` succeeds unless a test says otherwise.
  export DOCKER_STUB_INFO_FAILS=0

  cat > "$STUB_DIR/docker" <<'STUB'
#!/usr/bin/env bash
sub="${1:-}"
shift || true
printf '%s %s\n' "$sub" "$*" >> "$DOCKER_STUB_LOG"
case "$sub" in
  info)
    [ "${DOCKER_STUB_INFO_FAILS:-0}" = "0" ] || exit 1
    echo "stub docker"
    ;;
  pull) echo "pulled $*" ;;
  run)
    # The script runs: docker run --rm --entrypoint sh <image> -c "<cmd>",
    # where <cmd> is `... command -v <tool> ... && <tool> --version`.
    inner="${*: -1}"
    tool="$(printf '%s' "$inner" | sed -n 's/.*command -v \([A-Za-z0-9_-]*\).*/\1/p')"
    line="$(grep -- "^${tool}$(printf '\t')" "$DOCKER_STUB_VERSIONS" 2> /dev/null | head -1)"
    [ -n "$line" ] || exit 1
    printf '%s\n' "${line#*$(printf '\t')}"
    ;;
esac
exit 0
STUB
  chmod +x "$STUB_DIR/docker"
  export PATH="$STUB_DIR:$PATH"
}

teardown() {
  rm -rf "$TEST_DIR" "$STUB_DIR"
}

# version <tool> <output> — what `<tool> --version` prints inside the image.
version() {
  printf '%s\t%s\n' "$1" "$2" >> "$DOCKER_STUB_VERSIONS"
}

# dockerfile <lines...> — a synthetic Dockerfile at $TEST_DIR/Dockerfile.
dockerfile() {
  printf '%s\n' "$@" > "$TEST_DIR/Dockerfile"
}

# ── 1. a tool pin is checked ──────────────────────────────────────────

@test "agents-image: an image carrying every pinned tool matches the Dockerfile" {
  dockerfile \
    "FROM node:22-trixie-slim" \
    "ARG GLAB_VERSION=1.141.0" \
    "RUN curl -o glab && glab --version" \
    "ARG GH_VERSION=2.108.0" \
    "RUN curl -o gh && gh --version"
  version glab "glab 1.141.0 ()"
  version gh "gh version 2.108.0 (2026-12-10)"

  run bash bin/check-agents-image --no-pull --dockerfile "$TEST_DIR/Dockerfile" fake:local
  assert_success
  assert_output --partial "OK   glab 1.141.0"
  assert_output --partial "OK   gh 2.108.0"
  assert_output --partial "(2 tools)"
}

@test "agents-image: a tool whose version differs from the pin is drift, named with both values" {
  dockerfile "FROM node:22-trixie-slim" "ARG GLAB_VERSION=1.141.0"
  version glab "glab 1.139.0 ()"

  run bash bin/check-agents-image --no-pull --dockerfile "$TEST_DIR/Dockerfile" fake:local
  assert_failure 1
  assert_output --partial "FAIL glab"
  assert_output --partial "glab 1.139.0"
  assert_output --partial "GLAB_VERSION=1.141.0"
  assert_output --partial "rebuild and push it"
}

@test "agents-image: a pinned tool absent from the image is drift, not a pass" {
  dockerfile "FROM node:22-trixie-slim" "ARG MOLI_VERSION=1.1.36"
  # No `version moli` line: the stub exits non-zero, as `command -v` does.

  run bash bin/check-agents-image --no-pull --dockerfile "$TEST_DIR/Dockerfile" fake:local
  assert_failure 1
  assert_output --partial "moli is not in fake:local"
  assert_output --partial "MOLI_VERSION=1.1.36"
}

@test "agents-image: the tool of a pin is its ARG name minus _VERSION, lower-cased" {
  dockerfile "FROM node:22-trixie-slim" "ARG JCODE_VERSION=v1.12.0"
  version jcode "jcode v1.12.0"

  run bash bin/check-agents-image --no-pull --dockerfile "$TEST_DIR/Dockerfile" fake:local
  assert_success
  assert_output --partial "OK   jcode v1.12.0"
}

# ── 2. an npm pin is NOT a command on PATH ────────────────────────────

@test "agents-image: an ARG consumed by npm install -g pins a package, and is never run as a command" {
  dockerfile \
    "FROM node:22-trixie-slim" \
    "ARG MERMAID_VERSION=12.0.0" \
    "ARG JSDOM_VERSION=30.0.1" \
    'RUN npm install -g "mermaid@${MERMAID_VERSION}" "jsdom@${JSDOM_VERSION}"' \
    "ARG GLAB_VERSION=1.141.0"
  version glab "glab 1.141.0 ()"

  run bash bin/check-agents-image --no-pull --dockerfile "$TEST_DIR/Dockerfile" fake:local
  assert_success
  assert_output --partial "(1 tools)"
  refute_output --partial "mermaid"
  refute_output --partial "jsdom"
}

# ── 3. an empty pin table is loud ─────────────────────────────────────

@test "agents-image: a Dockerfile that pins nothing the rule recognises fails instead of reporting OK" {
  dockerfile "FROM node:22-trixie-slim" "ARG glab_version=1.141.0" "RUN curl -o glab"

  run bash bin/check-agents-image --no-pull --dockerfile "$TEST_DIR/Dockerfile" fake:local
  assert_failure 1
  assert_output --partial "declares no 'ARG <NAME>_VERSION=<value>' line"
  assert_output --partial "never silence this check"
  # Not the success line, which always ends in "(<n> tools)".
  refute_output --partial "tools)"
}

@test "agents-image: a Dockerfile whose every pin is an npm pin fails instead of reporting OK" {
  dockerfile \
    "FROM node:22-trixie-slim" \
    "ARG MERMAID_VERSION=12.0.0" \
    'RUN npm install -g "mermaid@${MERMAID_VERSION}"'

  run bash bin/check-agents-image --no-pull --dockerfile "$TEST_DIR/Dockerfile" fake:local
  assert_failure 1
  assert_output --partial "declares no 'ARG <NAME>_VERSION=<value>' line"
}

# ── 4. pull is about what a runner can download ───────────────────────

@test "agents-image: the default judges the published image — it pulls first" {
  dockerfile "FROM node:22-trixie-slim" "ARG GLAB_VERSION=1.141.0"
  version glab "glab 1.141.0 ()"

  run bash bin/check-agents-image --dockerfile "$TEST_DIR/Dockerfile" fake:published
  assert_success
  run grep -c '^pull fake:published' "$DOCKER_STUB_LOG"
  assert_output "1"
}

@test "agents-image: --no-pull judges the local image the same job just built" {
  dockerfile "FROM node:22-trixie-slim" "ARG GLAB_VERSION=1.141.0"
  version glab "glab 1.141.0 ()"

  run bash bin/check-agents-image --no-pull --dockerfile "$TEST_DIR/Dockerfile" fake:local
  assert_success
  refute_line --partial "pull "
  run grep -c '^pull' "$DOCKER_STUB_LOG"
  assert_output "0"
}

# ── 5. "cannot judge" is exit 2, never a verdict ──────────────────────

@test "agents-image: an unreachable Docker daemon is exit 2, not a drift verdict" {
  dockerfile "FROM node:22-trixie-slim" "ARG GLAB_VERSION=1.141.0"
  export DOCKER_STUB_INFO_FAILS=1

  run bash bin/check-agents-image --no-pull --dockerfile "$TEST_DIR/Dockerfile" fake:local
  assert_failure 2
  assert_output --partial "Docker daemon is not reachable"
}

@test "agents-image: no image reference is exit 2" {
  run bash bin/check-agents-image --no-pull --dockerfile "$TEST_DIR/Dockerfile"
  assert_failure 2
  assert_output --partial "usage:"
}

@test "agents-image: two image references are exit 2, never a silent pick" {
  dockerfile "FROM node:22-trixie-slim" "ARG GLAB_VERSION=1.141.0"

  run bash bin/check-agents-image --dockerfile "$TEST_DIR/Dockerfile" one:a two:b
  assert_failure 2
  assert_output --partial "one image reference only"
}

@test "agents-image: a Dockerfile path that does not exist is exit 2" {
  run bash bin/check-agents-image --no-pull --dockerfile "$TEST_DIR/absent" fake:local
  assert_failure 2
  assert_output --partial "no Dockerfile at"
}

@test "agents-image: an unknown option is exit 2" {
  run bash bin/check-agents-image --rebuild fake:local
  assert_failure 2
  assert_output --partial "unknown option: --rebuild"
}

# ── 6. the job as declared ────────────────────────────────────────────

need_yaml() {
  command -v python3 > /dev/null 2>&1 || skip "python3 not installed"
  python3 -c 'import yaml' 2> /dev/null || skip "PyYAML not installed"
}

# job_step_run <step-name-substring> — the `run:` body of the agents-image step
# whose name contains the substring.
job_step_run() {
  need_yaml
  python3 - "$1" <<'PY'
import sys, yaml
want = sys.argv[1]
job = yaml.safe_load(open(".github/workflows/boucle.yml"))["jobs"]["agents-image"]
for step in job["steps"]:
    if want in step.get("name", ""):
        print(step.get("run", ""))
        break
else:
    sys.exit(f"no agents-image step whose name contains {want!r}")
PY
}

@test "agents-image job: a default-branch push or the manual role, never a release tag" {
  need_yaml
  run python3 - <<'PY'
import sys, yaml
job = yaml.safe_load(open(".github/workflows/boucle.yml"))["jobs"]["agents-image"]
cond = " ".join(str(job["if"]).split())
for fragment in (
    "github.event_name == 'push'",
    # The manual trigger: the human's "publish now" (BOUCLE_ROLE, the
    # workflow's one convention for a manually-triggered job — never a
    # bespoke boolean input).
    "github.event_name == 'workflow_dispatch'",
    "github.event.inputs.BOUCLE_ROLE == 'agents-image'",
    # Both paths are gated on the default branch: a manual run from a
    # feature branch must not publish :latest from unmerged work.
    "github.event.repository.default_branch",
    "vars.BOUCLE_ENABLED != 'false'",
    # The repo-wide invariant every job but ops-apply carries
    # (test/ops-apply.bats). The default-branch ref comparison already
    # excludes a tag, but the explicit guard is the contract.
    "github.ref_type != 'tag'",
):
    if fragment not in cond:
        sys.exit(f"missing from the if condition: {fragment}\n{cond}")
print(cond)
PY
  assert_success
}

@test "agents-image job: the manual role is declared on the workflow's BOUCLE_ROLE input" {
  need_yaml
  run python3 - <<'PY'
import sys, yaml
doc = yaml.safe_load(open(".github/workflows/boucle.yml"))
on = doc.get("on", doc.get(True))
inputs = on["workflow_dispatch"]["inputs"]
# No bespoke input for this job: the role is the only manual-trigger seam.
bespoke = sorted(k for k in inputs if "AGENTS_IMAGE" in k)
assert not bespoke, f"bespoke workflow_dispatch input(s) instead of BOUCLE_ROLE: {bespoke}"
# A role a human cannot discover is a role a human will not use.
desc = str(inputs["BOUCLE_ROLE"].get("description", ""))
assert "agents-image" in desc, f"BOUCLE_ROLE description does not list agents-image: {desc!r}"
print("ok")
PY
  assert_success
}

@test "agents-image job: a manual run rebuilds unconditionally and says so" {
  run job_step_run "Decide whether an input of the image changed"
  assert_success
  # A manual run carries no pushed range: it must not fall through to the
  # force-push branch, which would blame a force-push for a deliberate trigger.
  assert_output --partial 'workflow_dispatch'
  assert_output --partial "manual trigger"
  local manual_line before_line
  manual_line="$(printf '%s\n' "$output" | grep -n 'workflow_dispatch' | head -1 | cut -d: -f1)"
  before_line="$(printf '%s\n' "$output" | grep -n '0000000000000000000000000000000000000000' | head -1 | cut -d: -f1)"
  [ -n "$manual_line" ] && [ -n "$before_line" ] || fail "both branches must exist in the step"
  [ "$manual_line" -lt "$before_line" ] \
    || fail "the manual branch ($manual_line) must be decided before the before-commit branch ($before_line)"
}

@test "agents-image job: its own concurrency group, never cancelled — two pushes must not race :latest" {
  need_yaml
  run python3 - <<'PY'
import sys, yaml
job = yaml.safe_load(open(".github/workflows/boucle.yml"))["jobs"]["agents-image"]
c = job.get("concurrency") or {}
assert c.get("group") == "agents-image", c
assert c.get("cancel-in-progress") is False, c
print("ok")
PY
  assert_success
}

@test "agents-image job: the token reaches docker only on stdin, never on a command line" {
  run job_step_run "Push to Docker Hub"
  assert_success
  assert_output --partial "--password-stdin"
  refute_output --partial '--password "'
  refute_output --partial "--password $"
  refute_output --partial '-p "$token"'
}

@test "agents-image job: a missing secret fails the step before any write command runs" {
  run job_step_run "Push to Docker Hub"
  assert_success
  # The guard names the missing secret and exits BEFORE login/tag/push.
  local body="$output"
  local guard_exit push_line
  guard_exit="$(printf '%s\n' "$body" | grep -n 'exit 1' | head -1 | cut -d: -f1)"
  push_line="$(printf '%s\n' "$body" | grep -n 'docker login' | head -1 | cut -d: -f1)"
  [ -n "$guard_exit" ] || fail "no 'exit 1' guard in the push step"
  [ -n "$push_line" ] || fail "no 'docker login' in the push step"
  [ "$guard_exit" -lt "$push_line" ] \
    || fail "the missing-secret guard ($guard_exit) must exit before docker login ($push_line)"
  assert_output --partial "missing repository secret"
}

@test "agents-image job: login, tag x2, push x2, logout — in that order" {
  run job_step_run "Push to Docker Hub"
  assert_success
  local order
  order="$(printf '%s\n' "$output" \
    | grep -oE '(^|[|&; ])docker (login|tag|push|logout)([ "]|$)' \
    | awk '{print $2}' | tr '\n' ' ')"
  [ "$order" = "login tag tag push push logout " ] \
    || fail "docker call order is '$order', expected 'login tag tag push push logout '"
}

@test "agents-image job: every file the Dockerfile must stay in sync with is an image input" {
  run job_step_run "Decide whether an input of the image changed"
  assert_success
  # The Dockerfile's header names the files whose pins it mirrors; each of them
  # must trigger a rebuild, or a pin bump lands without the image following.
  assert_output --partial "docker/Dockerfile.agents"
  assert_output --partial ".gitlab-ci.yml"
  assert_output --partial "bin/lib/moli.sh"
  assert_output --partial "bin/lib/ferridriver.sh"
  assert_output --partial "bin/check-mermaid"
}

@test "agents-image job: an unavailable before-commit rebuilds, never silently skips" {
  run job_step_run "Decide whether an input of the image changed"
  assert_success
  assert_output --partial "0000000000000000000000000000000000000000"
  assert_output --partial "git cat-file -e"
  assert_output --partial "before-commit unavailable"
}

@test "agents-image job: the built image is verified against the Dockerfile before it is pushed" {
  need_yaml
  run python3 - <<'PY'
import sys, yaml
job = yaml.safe_load(open(".github/workflows/boucle.yml"))["jobs"]["agents-image"]
names = [s.get("name", "") for s in job["steps"]]
runs = {s.get("name", ""): s.get("run", "") for s in job["steps"]}
verify = next(i for i, n in enumerate(names) if "Verify" in n)
push = next(i for i, n in enumerate(names) if "Push" in n)
if verify > push:
    sys.exit(f"verify ({verify}) must come before push ({push}): {names}")
if "check-agents-image --no-pull" not in runs[names[verify]]:
    sys.exit(f"the verify step must judge the LOCAL build: {runs[names[verify]]!r}")
print("ok")
PY
  assert_success
}

# ── 7. the rule still covers the real Dockerfile ──────────────────────

@test "agents-image: the real Dockerfile's tool pins are all covered by the rule" {
  # Counted a DIFFERENT way than the script does it (grep/sed, not the script's
  # two-pass awk): every `ARG <NAME>_VERSION=` line, minus the ones an
  # `npm install -g` line consumes. A pin the script's rule silently stops
  # recognising makes these two numbers disagree.
  local dockerfile="docker/Dockerfile.agents"
  local -a args npm_args tools
  mapfile -t args < <(sed -n 's/^ARG \([A-Z0-9]*_VERSION\)=.*/\1/p' "$dockerfile")
  mapfile -t npm_args < <(grep 'npm install -g' "$dockerfile" \
    | grep -o '\${[A-Z0-9]*_VERSION}' | tr -d '${}')
  [ "${#args[@]}" -gt 0 ] || fail "no ARG <NAME>_VERSION= line in $dockerfile"

  local a n skip
  for a in "${args[@]}"; do
    skip=0
    for n in ${npm_args[@]+"${npm_args[@]}"}; do
      [ "$a" = "$n" ] && skip=1
    done
    [ "$skip" -eq 1 ] || tools+=("$a")
  done
  [ "${#tools[@]}" -gt 0 ] || fail "every pin in $dockerfile is an npm pin"

  # Make every one of them match, so the only thing under test is the count.
  local pin tool
  for a in "${tools[@]}"; do
    pin="$(sed -n "s/^ARG $a=\(.*\)$/\1/p" "$dockerfile" | head -1)"
    tool="$(printf '%s' "${a%_VERSION}" | tr '[:upper:]' '[:lower:]')"
    case "$a" in
      MERMAN_VERSION) tool="merman-cli" ;;
      CODEBASE_MEMORY_MCP_VERSION) tool="codebase-memory-mcp" ;;
    esac
    version "$tool" "$tool $pin"
  done

  run bash bin/check-agents-image --no-pull fake:local
  assert_success
  assert_output --partial "(${#tools[@]} tools)"
}

# ── the base ───────────────────────────────────────────────────────────

@test "image: the base pins a Debian release by name, never the moving node alias" {
  # Every baked binary is a prebuilt release asset, built against its build
  # host's glibc: merman-cli 0.14.0 needs GLIBC_2.38. The `node:22-slim` alias
  # resolves to bookworm (glibc 2.36) and the build then dies at
  # `merman-cli --version` — on a push to main only, since the image is built
  # nowhere else. A codename in the tag makes the glibc the image promises a
  # value a PR can check before a binary pin is bumped.
  run grep '^FROM ' docker/Dockerfile.agents
  assert_success
  assert_line --regexp '^FROM node:[0-9]+-[a-z]+-slim$'
}
