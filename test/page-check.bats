#!/usr/bin/env bats
#
# test/page-check.bats — the default page-check battery (bin/page-check).
#
# The battery sits between the build and the reviewer: an a11y scan (axe-core
# injected before the page's own scripts) plus internal link integrity, diffed
# against the base build so a DOM shift does not become a false finding. It
# decides with an exit code, so what it must never do is decide *silently*.
#
# The stubs below are the contract, not a convenience:
#   - moli is invoked as `fetch --resource --document-start-script-file ...
#     --eval-file ... --layout <url>` and the stub rejects any other shape, so
#     dropping `--layout` (the thing that gives the page a real DOM) is a red
#     test;
#   - lychee receives its URLs as LINKS INSIDE ONE DOCUMENT, never as bare URL
#     arguments and never on stdin. Both facts are pinned: the stub refuses an
#     input it cannot read as a document, and `test 429` is the reason the URL
#     cannot be an argument (lychee treats a bare URL as a source page and
#     ABORTS the run when it answers 404 — the exact defect being reported).
#
# Every test drives the same three fixtures:
#   $STUB/pages/<slug>.json   what `moli fetch --layout <url>` prints
#   $STUB/links.json          what the lychee stub answers, per URL
#   $ROOT/bin/vendor/...      the real axe bundle, so the pin is exercised

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'

  ROOT="$BATS_TEST_DIRNAME/.."
  STUB="$BATS_TEST_TMPDIR/stub"
  mkdir -p "$STUB/bin" "$STUB/pages"
  export STUB_PAGES="$STUB/pages"
  export STUB_LINKS="$STUB/links.json"
  : > "$STUB/links.json"
  printf '{}\n' > "$STUB/links.json"

  cat > "$STUB/bin/moli" << 'MOLI'
#!/usr/bin/env bash
set -uo pipefail
if [ "${1:-}" != "fetch" ]; then
  echo "moli stub: expected 'fetch', got '$*'" >&2
  exit 64
fi
if [ "${2:-}" = "--help" ]; then
  printf 'Usage: moli fetch [--viewport WxH] [--layout]\n'
  exit 0
fi
layout="" eval_file="" axe="" resource=0
while [ $# -gt 0 ]; do
  case "$1" in
    fetch) shift ;;
    --resource) resource=1; shift ;;
    --document-start-script-file)
      axe="${2:-}"
      shift 2
      ;;
    --eval-file)
      eval_file="${2:-}"
      shift 2
      ;;
    --layout)
      layout="${2:-}"
      shift 2
      ;;
    *)
      echo "moli stub: unexpected argument '$1'" >&2
      exit 64
      ;;
  esac
done
[ "$resource" -eq 1 ] || { echo "moli stub: missing --resource" >&2; exit 64; }
[ -n "$layout" ] || { echo "moli stub: missing --layout" >&2; exit 64; }
[ -n "$eval_file" ] || { echo "moli stub: missing --eval-file" >&2; exit 64; }
[ -f "$axe" ] || { echo "moli stub: axe bundle not found at '$axe'" >&2; exit 64; }
slug="${layout#*://}"
slug="${slug#*/}"
slug="${slug%%#*}"
slug="${slug%%\?*}"
slug="${slug%/}"
[ -n "$slug" ] || slug="index"
slug="${slug//\//_}"
page="$STUB_PAGES/$slug.json"
if [ ! -f "$page" ]; then
  echo "moli stub: navigation failed for '$layout'" >&2
  exit 1
fi
cat "$page"
MOLI

  cat > "$STUB/bin/lychee" << 'LYCHEE'
#!/usr/bin/env bash
set -uo pipefail
if [ "${1:-}" = "--help" ]; then
  printf 'Usage: lychee [--format <FORMAT>] [inputs]...\n'
  exit 0
fi
doc="" verbose=0
while [ $# -gt 0 ]; do
  case "$1" in
    --no-progress) shift ;;
    --format)
      [ "${2:-}" = "json" ] || { echo "lychee stub: --format must be json" >&2; exit 64; }
      shift 2
      ;;
    -v) verbose=1; shift ;;
    --max-retries)
      [ "${2:-}" = "2" ] || { echo "lychee stub: --max-retries must be 2" >&2; exit 64; }
      shift 2
      ;;
    --retry-wait-time)
      [ "${2:-}" = "1" ] || { echo "lychee stub: --retry-wait-time must be 1" >&2; exit 64; }
      shift 2
      ;;
    -)
      echo "lychee stub: stdin is not an input source for this gate" >&2
      exit 64
      ;;
    http://* | https://*)
      echo "lychee stub: a bare URL is a SOURCE document, not a link to check: '$1'" >&2
      exit 64
      ;;
    -*)
      echo "lychee stub: unexpected option '$1'" >&2
      exit 64
      ;;
    *)
      doc="$1"
      shift
      ;;
  esac
done
[ -f "$doc" ] || { echo "lychee stub: no input document" >&2; exit 64; }
[ "$verbose" -eq 1 ] || { echo "lychee stub: missing -v (success_map would stay empty)" >&2; exit 64; }

mapfile -t urls < <(sed -n 's/.*href="\([^"]*\)".*/\1/p' "$doc")
report="$STUB_TMPDIR/lychee.json"
jq -n --arg doc "$doc" --slurpfile canned "$STUB_LINKS" --argjson urls "$(printf '%s\n' "${urls[@]}" | jq -R -s 'split("\n") | map(select(length > 0))')" '
  ($canned[0] // {}) as $C
  | { success_map: { ($doc): [ $urls[] | select($C[.] == null)
                                | { url: ., status: { text: "200 OK", code: 200 } } ] },
      error_map: { ($doc): [ $urls[] | select($C[.] != null) as $u
                              | { url: $u,
                                  status: (if ($C[$u].code != null)
                                           then { text: ("Rejected status code: " + ($C[$u].code | tostring)),
                                                  code: $C[$u].code }
                                           else { text: $C[$u].details } end) } ] },
      excluded_map: {},
      detailed_stats: false }
' > "$report"
cat "$report"
jq -e '[.error_map[][]] | length > 0' "$report" > /dev/null || exit 0
exit 2
LYCHEE
  chmod +x "$STUB/bin/moli" "$STUB/bin/lychee"
  export STUB_TMPDIR="$BATS_TEST_TMPDIR"

  BASE="http://site.test/"
}

# page_json <violations-json> [<links-json>] [<dup-ids-json>] — one moli payload.
page_json() {
  jq -n --argjson v "$1" --argjson l "${2:-[]}" --argjson d "${3:-[]}" '
    { axe: { violations: $v, incomplete: [],
             counts: { violations: ($v | length), incomplete: 0, passes: 0, inapplicable: 0 },
             version: "4.14.1" },
      links: $l,
      dupIds: $d }'
}

# put_page <slug> <json>
put_page() {
  printf '%s\n' "$2" > "$STUB_PAGES/$1.json"
}

# violation <rule> <target> <html> — one axe violation object.
violation() {
  jq -n --arg id "$1" --arg t "$2" --arg h "$3" '
    { id: $id, nodes: [ { target: [ $t ], html: $h } ] }'
}

pc() {
  run env \
    BASE="$BASE" \
    PATH="$STUB/bin:$PATH" \
    STUB_PAGES="$STUB_PAGES" \
    STUB_LINKS="$STUB_LINKS" \
    STUB_TMPDIR="$STUB_TMPDIR" \
    BOUCLE_AXE_JS="${BOUCLE_AXE_JS_OVERRIDE:-$ROOT/bin/vendor/axe-core/axe.min.js}" \
    BOUCLE_LYCHEE="$STUB/bin/lychee" \
    "$ROOT/bin/page-check" "$@"
}

# ── a11y: new vs pre-existing ────────────────────────────────────────────

@test "page-check: a new button-name violation exits 1 and is reported new" {
  put_page index "$(page_json '[]')"
  pc --dump-findings "$BATS_TEST_TMPDIR/base.json"

  put_page index "$(page_json "[$(violation button-name '#b1' '<button id="b1"></button>')]")"
  pc --base-findings "$BATS_TEST_TMPDIR/base.json"

  assert_failure 1
  assert_output --partial "PAGE: new  button-name /"
  assert_output --partial "PAGE SUMMARY: 1 new, 0 pre-existing, 0 informational"
  assert_output --partial "[boucle] page-check: 1 new finding(s)"
}

@test "page-check: the same finding at head and base is pre-existing and exits 0" {
  put_page index "$(page_json "[$(violation button-name '#b1' '<button id="b1"></button>')]")"
  pc --dump-findings "$BATS_TEST_TMPDIR/base.json"

  pc --base-findings "$BATS_TEST_TMPDIR/base.json"

  assert_success
  assert_output --partial "PAGE: pre-existing  button-name /"
  assert_output --partial "PAGE SUMMARY: 0 new, 1 pre-existing, 0 informational"
}

@test "page-check: an inserted element does not turn a pre-existing finding into a new one" {
  # The exact false positive the count-per-(rule, page) diff exists to absorb:
  # inserting a node before the offending one renames the CSS selector
  # (p:nth-child(1) -> p:nth-child(2)) without adding a defect.
  put_page index "$(page_json "[$(violation label 'p:nth-child(1) > input' '<input type="text">')]")"
  pc --dump-findings "$BATS_TEST_TMPDIR/base.json"

  put_page index "$(page_json "[$(violation label 'p:nth-child(2) > input' '<input type="text">')]")"
  pc --base-findings "$BATS_TEST_TMPDIR/base.json"

  assert_success
  assert_output --partial "PAGE SUMMARY: 0 new, 1 pre-existing, 0 informational"
}

@test "page-check: two identical violations are two findings, not one" {
  # Same rule, same selector, two nodes: the occurrence index is what keeps the
  # keys distinct. Without it, the second would silently collapse into the
  # first and a regression could hide behind its twin.
  put_page index "$(page_json "[$(jq -n '{id:"region", nodes:[{target:["main"],html:"<main>"},{target:["main"],html:"<main>"}]}')]" )"
  pc --dump-findings "$BATS_TEST_TMPDIR/dump.json"

  run jq -r '.["findings"] | map(.key) | sort | .[]' "$BATS_TEST_TMPDIR/dump.json"
  assert_success
  assert_output --partial "region >> main >> 0"
  assert_output --partial "region >> main >> 1"
}

# ── link integrity ───────────────────────────────────────────────────────

@test "page-check: an internal link answering 404 exits 1 and names the URL" {
  # The base has no broken link; the head does. lychee must answer through the
  # document path, not by being handed a bare URL (which it would fetch as a
  # SOURCE page and abort on, with no JSON at all).
  put_page index "$(page_json '[]' '[]')"
  pc --dump-findings "$BATS_TEST_TMPDIR/base.json"
  assert_success

  printf '{"http://site.test/missing.html": {"code": 404}}\n' > "$STUB_LINKS"
  put_page index "$(page_json '[]' '["http://site.test/missing.html"]')"
  pc --base-findings "$BATS_TEST_TMPDIR/base.json"
  assert_failure 1
  assert_output --partial "PAGE: new  link-status / HTTP 404 http://site.test/missing.html"
}

@test "page-check: an internal link answering 429 is unverified and never blocks" {
  # The 429 rule. A CDN answers a runner with 429 and a human with 200;
  # blocking on it would make the battery cry wolf on every consumer.
  put_page index "$(page_json '[]' '[]')"
  pc --dump-findings "$BATS_TEST_TMPDIR/base.json"
  assert_success

  printf '{"http://site.test/rate": {"code": 429}}\n' > "$STUB_LINKS"
  put_page index "$(page_json '[]' '["http://site.test/rate"]')"
  pc --base-findings "$BATS_TEST_TMPDIR/base.json"
  assert_success
  assert_output --partial "PAGE: unverified  link-unverified / http://site.test/rate (HTTP 429"
  assert_output --partial "PAGE SUMMARY: 0 new, 0 pre-existing, 1 informational"
}

@test "page-check: a network error without a status code is unverified" {
  put_page index "$(page_json '[]' '[]')"
  pc --dump-findings "$BATS_TEST_TMPDIR/base.json"
  assert_success
  printf '{"http://site.test/dead": {"details": "Connection refused"}}\n' > "$STUB_LINKS"
  put_page index "$(page_json '[]' '["http://site.test/dead"]')"
  pc --base-findings "$BATS_TEST_TMPDIR/base.json"
  assert_success
  assert_output --partial "PAGE: unverified  link-unverified / http://site.test/dead (network error:"
}

@test "page-check: an external link is not passed to lychee" {
  # Someone else's uptime is not this MR's defect, and a mailto: is not a
  # fetchable resource. Neither may appear as an unverified line either.
  put_page index "$(page_json '[]' '["https://elsewhere.test/page", "mailto:a@b.test"]')"
  pc
  assert_success
  assert_output --partial "PAGE SUMMARY: 0 new, 0 pre-existing, 0 informational"
}

@test "page-check: lychee unavailable is one informational line, never silence" {
  put_page index "$(page_json '[]' '["http://site.test/x"]')"
  run env \
    BASE="$BASE" \
    PATH="$STUB/bin:$PATH" \
    STUB_PAGES="$STUB_PAGES" \
    STUB_LINKS="$STUB_LINKS" \
    BOUCLE_AXE_JS="$ROOT/bin/vendor/axe-core/axe.min.js" \
    BOUCLE_LYCHEE="$BATS_TEST_TMPDIR/not-a-binary" \
    BOUCLE_LYCHEE_CACHE="$BATS_TEST_TMPDIR/no-cache" \
    BOUCLE_LYCHEE_DOWNLOAD=false \
    "$ROOT/bin/page-check"

  assert_success
  assert_output --partial "link integrity unavailable"
  assert_output --partial "PAGE SUMMARY: 0 new, 0 pre-existing, 1 informational"
}

# ── unavailable ─────────────────────────────────────────────────────────

@test "page-check: a missing axe bundle exits 2 with an unavailable message" {
  put_page index "$(page_json '[]')"
  BOUCLE_AXE_JS_OVERRIDE="$BATS_TEST_TMPDIR/no-such-axe.js"
  export BOUCLE_AXE_JS_OVERRIDE
  pc
  assert_failure 2
  assert_output --partial "[boucle] page-check: axe-core"
  assert_output --partial "unavailable"
}

@test "page-check: a corrupt axe bundle is refused, not trusted" {
  printf '/* tampered */\n' > "$BATS_TEST_TMPDIR/axe.min.js"
  BOUCLE_AXE_JS_OVERRIDE="$BATS_TEST_TMPDIR/axe.min.js"
  export BOUCLE_AXE_JS_OVERRIDE
  put_page index "$(page_json '[]')"
  pc
  assert_failure 2
  assert_output --partial "does not match the pin"
}

@test "page-check: axe.run rejecting is unavailable, never a pass" {
  # A rejected axe.run is printed as the eval value with exit 0. Trusting the
  # exit code here would report "0 new findings" on a page nothing scanned.
  put_page index '{"axe":{"error":"ReferenceError: axe is not defined"},"links":[],"dupIds":[]}'
  pc
  assert_failure 2
  assert_output --partial "axe.run did not return a result"
  assert_output --partial "ReferenceError"
}

@test "page-check: every page unreachable exits 2" {
  BASE="$BASE" pc
  assert_failure 2
  assert_output --partial "every page was unreachable"
}

@test "page-check: one unreachable page of two is informational, not fatal" {
  put_page index "$(page_json '[]')"
  run env \
    BASE="$BASE" \
    PATH="$STUB/bin:$PATH" \
    STUB_PAGES="$STUB_PAGES" \
    STUB_LINKS="$STUB_LINKS" \
    BOUCLE_PAGE_CHECK_PATHS="/ /missing" \
    BOUCLE_AXE_JS="$ROOT/bin/vendor/axe-core/axe.min.js" \
    BOUCLE_LYCHEE="$STUB/bin/lychee" \
    "$ROOT/bin/page-check"

  assert_success
  assert_output --partial "page-unreachable /missing"
}

# ── dump / compare round trip ───────────────────────────────────────────

@test "page-check: --dump-findings then --base-findings round-trips" {
  put_page index "$(page_json "[$(violation button-name '#b1' '<button id="b1"></button>')]" '[]' '[{"id":"x","count":2}]')"
  pc --dump-findings "$BATS_TEST_TMPDIR/dump.json"
  assert_success

  run jq -e '.version == 1 and (.findings | type) == "array" and (.findings | length) == 2' \
    "$BATS_TEST_TMPDIR/dump.json"
  assert_success

  pc --base-findings "$BATS_TEST_TMPDIR/dump.json"
  assert_success
  assert_output --partial "PAGE SUMMARY: 0 new, 2 pre-existing, 0 informational"
}

@test "page-check: a base file that does not exist degrades to uncompared, loudly" {
  put_page index "$(page_json "[$(violation button-name '#b1' '<button id="b1"></button>')]")"
  pc --base-findings "$BATS_TEST_TMPDIR/absent.json"
  assert_success
  assert_output --partial "does not exist — findings will be reported uncompared"
  assert_output --partial "PAGE: informational  button-name /"
}

# ── the CLI contract ─────────────────────────────────────────────────────

@test "page-check: --help works without BASE, and a missing BASE is exit 2" {
  run "$ROOT/bin/page-check" --help
  assert_success
  assert_output --partial "Usage: BASE=<url> bin/page-check"

  run env -u BASE "$ROOT/bin/page-check"
  assert_failure 2
  assert_output --partial "[boucle] page-check: BASE is required"

  run env BASE="not-a-url" "$ROOT/bin/page-check"
  assert_failure 2
  assert_output --partial "must be an absolute http(s) URL"
}

# ── real tools ───────────────────────────────────────────────────────────

@test "page-check: real moli + lychee against a served fixture" {
  [ "${BOUCLE_PAGE_CHECK_REAL:-}" = "1" ] || skip "set BOUCLE_PAGE_CHECK_REAL=1 to run the real-tool case"
  command -v moli > /dev/null 2>&1 || [ -n "${BOUCLE_MOLI:-}" ] || skip "moli is not on PATH"
  command -v lychee > /dev/null 2>&1 || [ -n "${BOUCLE_LYCHEE:-}" ] || skip "lychee is not on PATH"

  local site="$BATS_TEST_TMPDIR/site" port pid i
  mkdir -p "$site"
  cat > "$site/index.html" << 'HTML'
<!doctype html><html lang="en"><head><title>fixture</title></head><body>
<main><h1>fixture</h1><button id="unnamed"></button></main>
</body></html>
HTML
  port="$((18000 + RANDOM % 1000))"
  python3 -m http.server "$port" --directory "$site" > /dev/null 2>&1 &
  pid=$!
  # Poll readiness rather than sleeping a fixed amount: a slow runner would
  # otherwise turn this test into a flake.
  for i in $(seq 1 40); do
    curl -sf -o /dev/null "http://127.0.0.1:$port/" && break
    sleep 0.25
  done

  run env \
    BASE="http://127.0.0.1:$port/" \
    BOUCLE_AXE_JS="$ROOT/bin/vendor/axe-core/axe.min.js" \
    "$ROOT/bin/page-check" --dump-findings "$BATS_TEST_TMPDIR/real.json"
  local rc=$?
  kill "$pid" 2> /dev/null || true
  wait "$pid" 2> /dev/null || true

  [ "$rc" -eq 0 ] || fail "the base run exited $rc: $output"
  assert_output --partial "button-name"
  assert_output --partial "PAGE SUMMARY: 0 new, 0 pre-existing"
}
