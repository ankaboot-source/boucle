#!/usr/bin/env bats
#
# test/diagram-syntax.bats — the deterministic diagram syntax gate.
#
# Regression target: a real spec that passed every gate — it declared
# `data-model` impacts, carried a `## Diagram` section AND a valid
# `<!-- boucle:diagram v=1 -->` marker — and still reached the human with a
# diagram the forge rendered as an error box, because nothing had ever asked
# the Mermaid parser whether the diagram parses.
#
# Two layers, tested separately:
#   - bin/check-mermaid — fence extraction + one `merman-cli parse` per fence
#     (LESSONS.yml #109: the verdict comes from a Mermaid parser, never a
#     grammar approximation). The tests that need a verdict skip when the
#     binary is unavailable; the resolution and fail-open paths run against a
#     stubbed PATH and a stubbed binary, with no network at all.
#   - check_diagram_syntax_gate (lib/boucle-ci/gates.sh) — the block/pass
#     decision. Tested against a STUBBED bin/check-mermaid so the verdict
#     logic is exercised with no parser and no network at all.

# shellcheck disable=SC2154 # BATS_TEST_FILENAME is set by bats at runtime
REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  TMP="$(mktemp -d)"
  export TMP
  # One cache for the whole run, not one per test: on a runner with no baked
  # merman-cli the checker downloads it once, and the remaining tests reuse
  # that download instead of paying for it once per verdict.
  # shellcheck disable=SC2154 # BATS_RUN_TMPDIR is set by bats at runtime
  export BOUCLE_MERMAID_CACHE="${BOUCLE_MERMAID_CACHE:-$BATS_RUN_TMPDIR/mermaid-cache}"
}

# A merman-cli stub that passes the checker's capability probe (its help
# lists --compat) and then runs the body given as $1. Prints the directory
# holding it; inject it with BOUCLE_MERMAID_BIN="$dir/merman-cli".
fake_merman() {
  mkdir -p "$TMP/merman-bin"
  cat > "$TMP/merman-bin/merman-cli" << EOF
#!/usr/bin/env sh
case "\$1:\$2" in
  parse:--help) echo 'Usage: merman-cli parse [--compat <POLICY>] [SOURCE]'; exit 0 ;;
esac
case "\$1" in
  --version) echo 'merman-cli 0.0.0-stub'; exit 0 ;;
esac
$1
EOF
  chmod +x "$TMP/merman-bin/merman-cli"
  echo "$TMP/merman-bin"
}

teardown() {
  rm -rf "$TMP"
}

# A PATH holding ONLY the binaries named, so the resolution order can be
# driven from the test (no node, no npm, no accidental global mermaid).
stub_path() {
  local dir="$TMP/stub-bin" tool
  mkdir -p "$dir"
  for tool in "$@"; do
    ln -sf "$(command -v "$tool")" "$dir/$tool"
  done
  echo "$dir"
}

# True when the checker can actually obtain a parser HERE — asked by running
# it, not by guessing at install locations. Exit 3 is its "unavailable"
# signal; anything else means it parsed something. This deliberately lets
# the checker's own download fallback run, so a CI runner with network
# exercises the real binary instead of skipping every verdict test.
have_parser() {
  local rc=0
  printf '```mermaid\nflowchart LR\n  A --> B\n```\n' \
    | "$REPO_ROOT/bin/check-mermaid" - > /dev/null 2>&1 || rc=$?
  [ "$rc" -ne 3 ]
}

# ── bin/check-mermaid: contract ────────────────────────────────────────

@test "check-mermaid: no argument is a usage error (exit 2)" {
  run "$REPO_ROOT/bin/check-mermaid"
  [ "$status" -eq 2 ]
  assert_output --partial "Usage:"
}

@test "check-mermaid: no binary and no install reports unavailable (exit 3), never a verdict" {
  # A runner without merman-cli is broken infrastructure. Exit 3 is the
  # signal callers translate into "pass" — a diagram must never be called
  # invalid because the parser could not run. No merman-cli on PATH, an
  # empty cache, and the download forbidden: every lookup step misses.
  run env PATH="$(stub_path sh dirname mkdir awk)" BOUCLE_MERMAID_INSTALL=false \
    BOUCLE_MERMAID_CACHE="$TMP/empty-cache" \
    "$REPO_ROOT/bin/check-mermaid" "$REPO_ROOT/SKILL.md"
  [ "$status" -eq 3 ]
  assert_output --partial "merman-cli"
  assert_output --partial "unavailable"
  refute_output --partial "FAIL"
}

@test "check-mermaid: an override that does not resolve reports unavailable (exit 3)" {
  run env BOUCLE_MERMAID_BIN="$TMP/no-such-merman" "$REPO_ROOT/bin/check-mermaid" "$REPO_ROOT/SKILL.md"
  [ "$status" -eq 3 ]
  assert_output --partial "BOUCLE_MERMAID_BIN"
  refute_output --partial "FAIL"
}

@test "check-mermaid: a binary without parse --compat reports unavailable (exit 3), never a verdict" {
  # The capability probe, not a version comparison (same design as
  # bin/lib/moli.sh): the gate passes --compat mermaid-12 on every call, so
  # a binary that does not know the flag cannot give a verdict. Its version
  # is named in the message.
  local dir
  mkdir -p "$TMP/merman-bin"
  printf '%s\n' '#!/usr/bin/env sh' \
    'case "$1:$2" in parse:--help) echo "Usage: merman-cli parse [SOURCE]"; exit 0 ;; esac' \
    'echo "merman-cli 0.9.0"; exit 0' > "$TMP/merman-bin/merman-cli"
  chmod +x "$TMP/merman-bin/merman-cli"
  dir="$TMP/merman-bin"
  run env BOUCLE_MERMAID_BIN="$dir/merman-cli" "$REPO_ROOT/bin/check-mermaid" "$REPO_ROOT/SKILL.md"
  [ "$status" -eq 3 ]
  assert_output --partial "0.9.0"
  refute_output --partial "FAIL"
}

@test "check-mermaid: a parse the tool cannot judge is a WARN, never a FAIL" {
  # Exit 7 is neither "valid" (0) nor "invalid" (1): it says nothing about
  # the diagram. Blocking on it would let a broken tool reject a valid spec.
  local dir
  dir="$(fake_merman 'case "$1" in parse) echo "stub: exploded" >&2; exit 7 ;; esac')"
  printf '```mermaid\nflowchart LR\n  A --> B\n```\n' > "$TMP/spec.md"
  run env BOUCLE_MERMAID_BIN="$dir/merman-cli" "$REPO_ROOT/bin/check-mermaid" "$TMP/spec.md"
  [ "$status" -eq 0 ]
  assert_output --partial "WARN $TMP/spec.md:2"
  refute_output --partial "FAIL"
  refute_output --partial "OK"
}

@test "check-mermaid: a hung position lookup cannot stall the verdict" {
  # The line and column of a rejected fence come from a second call
  # (`merman-cli lint`), which is a nicety on top of a verdict the gate
  # already has. It runs under the same time limit as the parse: a lookup
  # that hangs must cost the limit, not the job, and must not change the
  # verdict it decorates.
  command -v timeout > /dev/null 2>&1 || skip "timeout not installed"
  local dir started elapsed
  dir="$(fake_merman 'case "$1" in
  parse) echo "Diagram parse error (flowchart-v2): stub rejection" >&2; exit 1 ;;
  lint) sleep 30 ;;
esac')"
  printf '```mermaid\nflowchart LR\n  A[bad (label)]\n```\n' > "$TMP/spec.md"
  started="$(date +%s)"
  run env BOUCLE_MERMAID_BIN="$dir/merman-cli" BOUCLE_MERMAID_TIMEOUT_MS=1000 \
    "$REPO_ROOT/bin/check-mermaid" "$TMP/spec.md"
  elapsed=$(($(date +%s) - started))
  [ "$status" -eq 1 ]
  assert_output --partial "FAIL $TMP/spec.md:2 — Diagram parse error (flowchart-v2): stub rejection"
  [ "$elapsed" -lt 10 ] || fail "the hung lint stalled the gate for ${elapsed}s"
}

@test "check-mermaid: a parse that exceeds the time limit is a WARN, never a FAIL" {
  # Same class: a hung parser says nothing about the diagram. One second of
  # real waiting is the price of proving the limit is enforced.
  command -v timeout > /dev/null 2>&1 || skip "timeout not installed"
  local dir
  dir="$(fake_merman 'case "$1" in parse) sleep 10 ;; esac')"
  printf '```mermaid\nflowchart LR\n  A --> B\n```\n' > "$TMP/spec.md"
  run env BOUCLE_MERMAID_BIN="$dir/merman-cli" BOUCLE_MERMAID_TIMEOUT_MS=1000 \
    "$REPO_ROOT/bin/check-mermaid" "$TMP/spec.md"
  [ "$status" -eq 0 ]
  assert_output --partial "WARN $TMP/spec.md:2"
  assert_output --partial "timed out"
  refute_output --partial "FAIL"
}

@test "check-mermaid: a binary the cache holds under another name is never used" {
  # The cache is keyed by the pinned release. After a pin bump, a runner that
  # keeps its scratch directory must not keep answering with the binary of
  # the previous release: the unversioned name this cache used to hold is
  # ignored, and with the download forbidden the check is unavailable.
  mkdir -p "$TMP/cache"
  dir="$(fake_merman 'case "$1" in parse) echo "stale binary ran" >&2; exit 7 ;; esac')"
  cp "$dir/merman-cli" "$TMP/cache/merman-cli"
  printf '```mermaid\nflowchart LR\n  A --> B\n```\n' > "$TMP/spec.md"
  run env PATH="$(stub_path sh dirname mkdir awk grep sed tr cut cat mktemp rm head find uname)" \
    BOUCLE_MERMAID_INSTALL=false BOUCLE_MERMAID_CACHE="$TMP/cache" \
    "$REPO_ROOT/bin/check-mermaid" "$TMP/spec.md"
  [ "$status" -eq 3 ]
  assert_output --partial "unavailable"
  refute_output --partial "stale binary ran"
  refute_output --partial "FAIL"
}

@test "check-mermaid: a binary the cache holds under the pinned release is used without a download" {
  # Same key on both sides: what the download writes and what a later run
  # reads is <cache>/merman-cli-<MERMAN_VERSION>. The stub answers with exit 7,
  # so the WARN line proves it is the cached binary that ran.
  local dir version
  mkdir -p "$TMP/cache"
  dir="$(fake_merman 'case "$1" in parse) echo "cached binary ran" >&2; exit 7 ;; esac')"
  version="$(sed -n 's/^MERMAN_VERSION="\([^"]*\)"$/\1/p' "$REPO_ROOT/bin/check-mermaid")"
  [ -n "$version" ] || fail "no MERMAN_VERSION in bin/check-mermaid"
  cp "$dir/merman-cli" "$TMP/cache/merman-cli-${version}"
  printf '```mermaid\nflowchart LR\n  A --> B\n```\n' > "$TMP/spec.md"
  run env PATH="$(stub_path sh dirname mkdir awk grep sed tr cut cat mktemp rm head find uname)" \
    BOUCLE_MERMAID_INSTALL=false BOUCLE_MERMAID_CACHE="$TMP/cache" \
    "$REPO_ROOT/bin/check-mermaid" "$TMP/spec.md"
  [ "$status" -eq 0 ]
  assert_output --partial "WARN $TMP/spec.md:2 — merman-cli exited 7: cached binary ran"
  refute_output --partial "unavailable"
}

# ── bin/check-mermaid: verdicts (need the real parser) ─────────────────

@test "check-mermaid: rejects the erDiagram that shipped in a real spec" {
  have_parser || skip "merman-cli unavailable"
  # Verbatim shape of the failure: an erDiagram attribute line whose third
  # token is a bare path. The grammar allows `type name [PK|FK|UK]
  # [\"comment\"]` and nothing else.
  cat > "$TMP/spec.md" << 'EOF'
## Diagram

```mermaid
erDiagram
    open_source_md {
        string file src/content/open-source/open-source.md
    }
    open_source_md ||--|| open_source_collection : validated by
```
EOF
  run "$REPO_ROOT/bin/check-mermaid" "$TMP/spec.md"
  [ "$status" -eq 1 ]
  # The FAIL line names the fence: line 4 is the first line of its body.
  assert_output --partial "FAIL $TMP/spec.md:4"
  assert_output --regexp 'FAIL [^ ]+ — (line [0-9]+, column [0-9]+: )?(Diagram )?parse error'
}

@test "check-mermaid: accepts the same diagram once the path is quoted" {
  have_parser || skip "merman-cli unavailable"
  cat > "$TMP/spec.md" << 'EOF'
```mermaid
erDiagram
    open_source_md {
        string file "src/content/open-source/open-source.md"
    }
    open_source_md ||--|| open_source_collection : validated by
```
EOF
  run "$REPO_ROOT/bin/check-mermaid" "$TMP/spec.md"
  [ "$status" -eq 0 ]
  assert_output --partial "OK"
}

@test "check-mermaid: an unknown diagram type is a failure, not a pass" {
  have_parser || skip "merman-cli unavailable"
  printf '```mermaid\nnotADiagram\n  A --> B\n```\n' > "$TMP/spec.md"
  run "$REPO_ROOT/bin/check-mermaid" "$TMP/spec.md"
  [ "$status" -eq 1 ]
  assert_output --partial "FAIL"
}

@test "check-mermaid: an empty fence is a failure" {
  have_parser || skip "merman-cli unavailable"
  printf '```mermaid\n```\n' > "$TMP/spec.md"
  run "$REPO_ROOT/bin/check-mermaid" "$TMP/spec.md"
  [ "$status" -eq 1 ]
  assert_output --partial "empty mermaid fence"
}

@test "check-mermaid: ignores non-mermaid fences" {
  have_parser || skip "merman-cli unavailable"
  printf '```\nerDiagram\n  a { string b c }\n```\n\n```sh\nnot mermaid\n```\n' > "$TMP/spec.md"
  run "$REPO_ROOT/bin/check-mermaid" "$TMP/spec.md"
  [ "$status" -eq 0 ]
  refute_output --partial "FAIL"
}

@test "check-mermaid: skips a template placeholder instead of failing it" {
  have_parser || skip "merman-cli unavailable"
  # templates/triage.md ships `{{mermaid_body}}` — a file that is never
  # rendered as-is must not turn the repo's own check red forever.
  printf '```mermaid\n{{mermaid_body}}\n```\n' > "$TMP/spec.md"
  run "$REPO_ROOT/bin/check-mermaid" "$TMP/spec.md"
  [ "$status" -eq 0 ]
  assert_output --partial "SKIP"
}

@test "check-mermaid: reads stdin with -" {
  have_parser || skip "merman-cli unavailable"
  run bash -c "printf '\`\`\`mermaid\nflowchart LR\n  A --> B\n\`\`\`\n' | '$REPO_ROOT/bin/check-mermaid' -"
  [ "$status" -eq 0 ]
  assert_output --partial "<stdin>"
}

@test "check-mermaid: a tilde fence with a mermaid info string is a diagram" {
  have_parser || skip "merman-cli unavailable"
  printf '~~~mermaid\nnotADiagram\n~~~\n' > "$TMP/spec.md"
  run "$REPO_ROOT/bin/check-mermaid" "$TMP/spec.md"
  [ "$status" -eq 1 ]
  assert_output --partial "FAIL $TMP/spec.md:2"
}

@test "check-mermaid: a mermaid fence nested in a plain code block is not a diagram" {
  have_parser || skip "merman-cli unavailable"
  # The shape GitHub's own docs recommend for showing a fence in a document:
  # a four-backtick block wrapping a three-backtick one. The inner block is
  # text the reader sees, not a diagram the forge renders — so a broken
  # diagram inside it must not fail the document.
  cat > "$TMP/spec.md" << 'INNER_EOF'
Some output format:

````
```mermaid
flowkart LR
  A --> B
```
````
INNER_EOF
  run "$REPO_ROOT/bin/check-mermaid" "$TMP/spec.md"
  [ "$status" -eq 0 ]
  refute_output --partial "FAIL"
  refute_output --partial "OK"
}

@test "check-mermaid: a closing fence shorter than the opener does not close it" {
  have_parser || skip "merman-cli unavailable"
  # Opened with four backticks: the three-backtick line inside is body text,
  # so the fence runs to the second four-backtick line. The diagram before the
  # short closer is VALID and the text after it is not — which is what makes
  # this test able to fail. An earlier version put the invalid diagram first;
  # it reported FAIL whether the closer rule was `k >= fl` or a broken
  # `k >= 3`, so it could not detect a regression in the rule it names.
  # Measured both ways on this input: correct rule FAIL, `k >= 3` OK.
  printf '````mermaid\nflowchart LR\n  A --> B\n```\nthis line is not mermaid at all\n````\n' > "$TMP/spec.md"
  run "$REPO_ROOT/bin/check-mermaid" "$TMP/spec.md"
  [ "$status" -eq 1 ]
  assert_output --partial "FAIL $TMP/spec.md:2"
}

@test "check-mermaid: an invalid theme colour is a failure" {
  have_parser || skip "merman-cli unavailable"
  # The triage template ships an init directive full of hex colours, so a
  # typo'd one is a realistic way to produce an error box. This is the case
  # `merman-cli lint` lets through and only a real parse rejects.
  cat > "$TMP/spec.md" << 'INNER_EOF'
```mermaid
%%{init: {"theme":"base","themeVariables":{"background":"#ffffff","primaryColor":"#zzzzzz","primaryTextColor":"#0d1117"}}}%%
flowchart LR
  A --> B
```
INNER_EOF
  run "$REPO_ROOT/bin/check-mermaid" "$TMP/spec.md"
  [ "$status" -eq 1 ]
  assert_output --partial "Unsupported color format"
}

@test "check-mermaid: a valid theme directive does not fail the diagram" {
  have_parser || skip "merman-cli unavailable"
  cat > "$TMP/spec.md" << 'INNER_EOF'
```mermaid
%%{init: {"theme":"base","themeVariables":{"background":"#ffffff","primaryColor":"#f5c842","primaryTextColor":"#0d1117"}}}%%
flowchart LR
  A --> B
```
INNER_EOF
  run "$REPO_ROOT/bin/check-mermaid" "$TMP/spec.md"
  [ "$status" -eq 0 ]
  assert_output --partial "OK   $TMP/spec.md:2"
}

@test "check-mermaid: stdin gives the same verdict as the same markdown in a file" {
  have_parser || skip "merman-cli unavailable"
  local good bad
  good="$(printf '```mermaid\nflowchart LR\n  A --> B\n```\n' | "$REPO_ROOT/bin/check-mermaid" -)"
  bad="$(printf '```mermaid\nflowchart LR\n  A[bad (label)]\n```\n' | "$REPO_ROOT/bin/check-mermaid" -; printf 'rc=%s' "$?")"
  printf '%s\n' "$good" | grep -q '^OK   <stdin>:2$'
  printf '%s\n' "$bad" | grep -q '^FAIL <stdin>:2'
  printf '%s\n' "$bad" | grep -q 'rc=1$'
}

@test "check-mermaid: every Mermaid diagram in this repo's own docs parses" {
  have_parser || skip "merman-cli unavailable"
  # Dogfood: the engine's own charter docs are the diagrams the agents copy
  # from. A broken one there teaches the failure the gate exists to catch.
  # .jcode/agents/triage.md is included on purpose: it shows the agent its
  # output format as a ```mermaid block nested inside a plain code block, and
  # the forge renders that as code. The regex extractor used to report it as
  # a broken diagram; CommonMark-aware extraction must not.
  cd "$REPO_ROOT"
  run bash -c 'git ls-files "*.md" | xargs bin/check-mermaid'
  [ "$status" -eq 0 ]
  refute_output --partial "FAIL"
}

# ── check_diagram_syntax_gate: the block/pass decision ─────────────────

# Build a fake BOUCLE_HOME whose bin/check-mermaid exits with $1 and prints
# $2, so the gate's logic is tested with no parser and no network.
fake_home() {
  local exit_code="$1" out="${2:-}"
  mkdir -p "$TMP/home/bin"
  cat > "$TMP/home/bin/check-mermaid" << EOF
#!/usr/bin/env sh
printf '%s\n' '$out'
exit $exit_code
EOF
  chmod +x "$TMP/home/bin/check-mermaid"
  echo "$TMP/home"
}

# The gate under test, with the forge mocked. \$1 = BOUCLE_HOME, \$2 = the
# comment body, \$3 = how many diagram-invalid notes already exist.
run_gate() {
  run bash -c "
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    forge_issue_get() { :; }
    source lib/boucle.sh
    source lib/boucle-ci/gates.sh
    BOUCLE_HOME='$1'
    forge_issue_notes() { printf '%s' '$(printf '[%s]' "$(_invalid_notes "${3:-0}")")'; }
    set_boucle_label() { echo \"LABEL:\$1:\$2\"; }
    forge_issue_note() { echo \"NOTE:\$1:\$2\"; }
    check_diagram_syntax_gate 42 \"\$(cat '$2')\"
    echo \"RC=\$?\"
  "
}

# N notes carrying the diagram-invalid marker, as a JSON array body.
_invalid_notes() {
  local n="$1" i out=""
  for i in $(seq 1 "$n"); do
    [ -n "$out" ] && out="$out,"
    out="$out{\"id\":$i,\"body\":\"<!-- boucle:diagram-invalid v=1 rounds=0 -->\"}"
  done
  printf '%s' "$out"
}

@test "gate: a spec with no Mermaid fence never calls the checker" {
  local home
  home="$(fake_home 1 'FAIL should not be reached')"
  printf '## TL;DR\nno diagram here\n' > "$TMP/body.md"
  cd "$REPO_ROOT"
  run_gate "$home" "$TMP/body.md" 0
  assert_output --partial "RC=0"
  refute_output --partial "LABEL:42:boucle:triage"
}

@test "gate: a parsing diagram passes without touching labels" {
  local home
  home="$(fake_home 0 'OK   /tmp/x.md:3')"
  printf '## Diagram\n```mermaid\nflowchart LR\n  A --> B\n```\n' > "$TMP/body.md"
  cd "$REPO_ROOT"
  run_gate "$home" "$TMP/body.md" 0
  assert_output --partial "RC=0"
  assert_output --partial "diagram syntax OK"
  refute_output --partial "LABEL:42:boucle:triage"
}

@test "gate: a broken diagram blocks, re-triggers triage, and posts the error" {
  local home
  home="$(fake_home 1 'FAIL /tmp/x.md:12 — Parse error on line 20')"
  printf '## Diagram\n```mermaid\nerDiagram\n  a { string b c/d }\n```\n' > "$TMP/body.md"
  cd "$REPO_ROOT"
  run_gate "$home" "$TMP/body.md" 0
  assert_output --partial "RC=1"
  assert_output --partial "LABEL:42:boucle:triage"
  assert_output --partial "<!-- boucle:diagram-invalid v=1 rounds=0 -->"
  # The human and the next triage round both need the parser's own message.
  assert_output --partial "Parse error on line 20"
}

@test "gate: an unavailable parser passes (fail-open on infrastructure)" {
  local home
  home="$(fake_home 3 'check-mermaid: node not found')"
  printf '## Diagram\n```mermaid\nflowchart LR\n  A --> B\n```\n' > "$TMP/body.md"
  cd "$REPO_ROOT"
  run_gate "$home" "$TMP/body.md" 0
  assert_output --partial "RC=0"
  assert_output --partial "unavailable"
  refute_output --partial "LABEL:42:boucle:triage"
}

@test "gate: a missing checker passes (fail-open)" {
  cd "$REPO_ROOT"
  printf '## Diagram\n```mermaid\nflowchart LR\n  A --> B\n```\n' > "$TMP/body.md"
  run_gate "$TMP/no-such-home" "$TMP/body.md" 0
  assert_output --partial "RC=0"
  refute_output --partial "LABEL:42:boucle:triage"
}

@test "gate: the retry bound hands the spec to the human instead of looping" {
  local home
  home="$(fake_home 1 'FAIL /tmp/x.md:12 — Parse error on line 20')"
  printf '## Diagram\n```mermaid\nerDiagram\n  a { string b c/d }\n```\n' > "$TMP/body.md"
  cd "$REPO_ROOT"
  # Two rounds already spent (BOUCLE_DIAGRAM_SYNTAX_MAX_RETRIES default 2).
  run_gate "$home" "$TMP/body.md" 2
  assert_output --partial "RC=0"
  refute_output --partial "LABEL:42:boucle:triage"
  assert_output --partial "state=exhausted"
}

@test "gate: BOUCLE_DIAGRAM_SYNTAX_GATE=false disables it" {
  local home
  home="$(fake_home 1 'FAIL /tmp/x.md:12 — Parse error')"
  printf '## Diagram\n```mermaid\nerDiagram\n  a { string b c/d }\n```\n' > "$TMP/body.md"
  cd "$REPO_ROOT"
  run bash -c "
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    forge_issue_get() { :; }
    source lib/boucle.sh
    source lib/boucle-ci/gates.sh
    BOUCLE_HOME='$home'
    BOUCLE_DIAGRAM_SYNTAX_GATE=false
    forge_issue_notes() { echo '[]'; }
    set_boucle_label() { echo \"LABEL:\$1:\$2\"; }
    forge_issue_note() { echo \"NOTE:\$1:\$2\"; }
    check_diagram_syntax_gate 42 \"\$(cat '$TMP/body.md')\"
    echo \"RC=\$?\"
  "
  assert_output --partial "RC=0"
  refute_output --partial "LABEL:42:boucle:triage"
}

# ── Theme block: one palette, three files, no derived colors ──────────
#
# The `%%{init}%%` line is duplicated by construction: templates/triage.md
# is the spec skeleton, .jcode/agents/triage.md is what the agent reads, and
# templates/diagram-theme.md is the documented source of truth. Nothing at
# runtime reconciles them, so a fix applied to one and not the others ships
# a diagram that renders differently depending on which file the agent
# happened to follow.

THEME_FILES=(templates/diagram-theme.md templates/triage.md .jcode/agents/triage.md)

theme_line() {
  grep -m1 -h '^%%{init:' "$REPO_ROOT/$1"
}

@test "diagram theme: the init block is byte-identical across the three files" {
  local ref
  ref="$(theme_line "${THEME_FILES[0]}")"
  [ -n "$ref" ] || { echo "no %%{init:}%% line in ${THEME_FILES[0]}"; false; }
  local f
  for f in "${THEME_FILES[@]}"; do
    local line
    line="$(theme_line "$f")"
    [ "$line" = "$ref" ] || {
      echo "theme drift in $f"
      echo "expected: $ref"
      echo "found:    $line"
      false
    }
  done
}

@test "diagram theme: background is opaque, never transparent" {
  # Mermaid does not paint `background` — it COMPUTES with it, via khroma.
  # lighten("transparent", 12) returns hsla(0, 0%, 12%, 0): alpha zero.
  # Everything derived from it inherits that alpha and vanishes —
  # attributeBackgroundColorOdd/Even (erDiagram rows) and the xychart plot
  # area were fully transparent, leaving #0d1117 text on the bare comment
  # surface. Verified against mermaid 11.17.2, re-verified on 12.0.0.
  local f
  for f in "${THEME_FILES[@]}"; do
    run grep -c '"background":"transparent"' "$REPO_ROOT/$f"
    assert_output "0"
  done
}

@test "diagram theme: every text color is pinned, none left to mermaid" {
  # Unpinned, mermaid fills the gaps with values nobody chose:
  # titleColor ||= tertiaryTextColor = invert(tertiaryColor) = #17190a.
  local ref
  ref="$(theme_line "${THEME_FILES[0]}")"
  local key
  for key in textColor titleColor nodeTextColor secondaryTextColor \
    tertiaryTextColor labelTextColor actorTextColor signalTextColor \
    noteTextColor attributeBackgroundColorOdd attributeBackgroundColorEven; do
    echo "$ref" | grep -q "\"$key\":" || {
      echo "theme variable not pinned: $key"
      false
    }
  done
}

@test "diagram theme: the canonical block parses as JSON" {
  # A malformed init directive is not a parse error for Mermaid — it is
  # SILENTLY IGNORED, and every diagram falls back to the default purple
  # theme. Nothing else in the pipeline would notice.
  command -v jq > /dev/null 2>&1 || skip "jq not installed"
  local ref json
  ref="$(theme_line "${THEME_FILES[0]}")"
  json="${ref#'%%{init: '}"
  json="${json%'}%%'}"
  run jq -e . <<< "$json"
  assert_success
}
