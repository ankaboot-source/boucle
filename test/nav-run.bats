#!/usr/bin/env bats
# test/nav-run.bats — bin/nav-run, the functional-navigation runner.
#
# The runner is the seam between a consumer's stage and two external binaries:
# `moli serve` (the browser) and `ferridriver test` (the runner that executes
# the TypeScript specs). What is under test here is the WIRING, not the
# behaviour of either binary:
#
#   * $BASE reaches the spec through a throwaway TOML overlay, never through
#     an environment variable (`process.env` is undefined inside
#     ferridriver's runtime, measured — see the header of bin/nav-run);
#   * one `moli serve` per run, started with the two load-bearing flags
#     --realtime and --resource, and killed on every exit path;
#   * the endpoint handed to ferridriver is the one moli advertised on
#     /json/version — the runner probes the CDP endpoint, not /status;
#   * ferridriver's exit status is forwarded, never swallowed.
#
# No browser and no network: both binaries are stubs written into a temp PATH
# head. A stub CLI cannot advertise a WebSocket endpoint unless something
# answers HTTP on the port the runner picked, so the moli stub's `serve`
# execs a ~20-line python server (the idiom the removed test/nav-assert.bats
# used for the same reason). `exec` keeps ONE process, so the PID nav-run's
# EXIT trap kills is the server itself — that is what makes the "no leaked
# process" assertions meaningful rather than decorative.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  export BOUCLE_HOME="$PWD"
  NAV_RUN="$BOUCLE_HOME/bin/nav-run"

  # Everything bin/nav-run writes (the moli log, the baseURL overlay) lands
  # under $TMPDIR; keep it in the test dir so nothing survives the run.
  export TMPDIR="$BATS_TEST_TMPDIR/tmp"
  mkdir -p "$TMPDIR"

  STUB_DIR="$BATS_TEST_TMPDIR/stub"
  mkdir -p "$STUB_DIR"
  export STUB_DIR

  # ── Stub moli ─────────────────────────────────────────────────────────
  # Two subcommands, both load-bearing:
  #   fetch --help  → prints --viewport, or bin/lib/moli.sh refuses the stub
  #                   (the capability probe is deliberate: see its header)
  #   serve …       → records its argv and execs the CDP server below
  cat > "$STUB_DIR/moli" << 'MOLI_EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${STUB_MOLI_LOG:?STUB_MOLI_LOG unset}"
here="$(cd "$(dirname "$0")" && pwd)"
case "${1:-}" in
  fetch)
    echo 'Usage: moli fetch [OPTIONS] <URL>'
    echo '      --viewport <WIDTHxHEIGHT>  Size the window in CSS pixels'
    exit 0
    ;;
  serve)
    # --port is the only flag read: nav-run picks the port, so the stub must
    # answer on THAT port or the readiness probe validates nothing.
    port=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --port)
          port="$2"
          shift 2
          ;;
        *) shift ;;
      esac
    done
    ws="ws://127.0.0.1:${port}/devtools/browser/boucle-stub"
    printf '%s\n' "$$" > "${STUB_MOLI_PID:?STUB_MOLI_PID unset}"
    printf '%s\n' "$ws" > "${STUB_MOLI_WS:?STUB_MOLI_WS unset}"
    # exec: one process, so killing the recorded PID kills the server.
    exec python3 "$here/stub-cdp.py" "$port" "$ws"
    ;;
  --version) echo 'moli 1.1.36 (stub)' ;;
  *)
    echo "stub moli: unexpected args: $*" >&2
    exit 99
    ;;
esac
MOLI_EOF
  chmod +x "$STUB_DIR/moli"

  # The CDP endpoint nav-run actually reads: GET /json/version, body
  # {"webSocketDebuggerUrl": "…"}. It stays up until killed — the runner
  # retries the probe while the process is alive, and gives up when it dies.
  cat > "$STUB_DIR/stub-cdp.py" << 'PY'
import http.server
import json
import sys

port, ws = int(sys.argv[1]), sys.argv[2]


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = json.dumps({'webSocketDebuggerUrl': ws}).encode()
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


http.server.HTTPServer(('127.0.0.1', port), Handler).serve_forever()
PY

  # ── Stub ferridriver ──────────────────────────────────────────────────
  #   test --help  → prints --connect, or bin/lib/ferridriver.sh refuses it
  #   test …       → records argv one-per-line, keeps the --config overlay it
  #                  was handed, exits with $STUB_FERRIDRIVER_EXIT
  cat > "$STUB_DIR/ferridriver" << 'FERRIDRIVER_EOF'
#!/usr/bin/env bash
case "${1:-}" in
  test)
    for arg in "$@"; do
      if [ "$arg" = "--help" ]; then
        echo 'Usage: ferridriver test [--config FILE] [--connect WS] [--forbid-only]'
        exit 0
      fi
    done
    printf '%s\n' "$@" >> "${STUB_FERRIDRIVER_LOG:?STUB_FERRIDRIVER_LOG unset}"
    previous=""
    for arg in "$@"; do
      if [ "$previous" = "--config" ]; then
        cp "$arg" "${STUB_FERRIDRIVER_OVERLAY:?STUB_FERRIDRIVER_OVERLAY unset}"
      fi
      previous="$arg"
    done
    echo 'ferridriver stub: ran'
    exit "${STUB_FERRIDRIVER_EXIT:-0}"
    ;;
  --version) echo 'ferridriver 0.9.0 (stub)' ;;
  *)
    echo "stub ferridriver: unexpected args: $*" >&2
    exit 99
    ;;
esac
FERRIDRIVER_EOF
  chmod +x "$STUB_DIR/ferridriver"

  # ── Stub plumbing ─────────────────────────────────────────────────────
  export STUB_MOLI_LOG="$BATS_TEST_TMPDIR/moli.log"
  export STUB_MOLI_PID="$BATS_TEST_TMPDIR/moli.pid"
  export STUB_MOLI_WS="$BATS_TEST_TMPDIR/moli.ws"
  export STUB_FERRIDRIVER_LOG="$BATS_TEST_TMPDIR/ferridriver.log"
  export STUB_FERRIDRIVER_OVERLAY="$BATS_TEST_TMPDIR/overlay.toml"
  export STUB_FERRIDRIVER_EXIT=0

  # ── Runner environment ────────────────────────────────────────────────
  export BASE='http://127.0.0.1:8891'
  export BOUCLE_NAV_SPEC_DIR="$BATS_TEST_TMPDIR/specs"
  mkdir -p "$BOUCLE_NAV_SPEC_DIR"
  : > "$BOUCLE_NAV_SPEC_DIR/contact.spec.ts"
  # nav-run derives its port from this base *and its own PID*, so the port is
  # not predictable — every assertion reads the port moli was actually given.
  export BOUCLE_NAV_PORT_BASE=28400
  # Never download: the stub is first on PATH, and the one test that removes
  # it must fail as 'unavailable' rather than reach the network.
  export BOUCLE_MOLI_DOWNLOAD=false
  export BOUCLE_FERRIDRIVER_DOWNLOAD=false
  export BOUCLE_MOLI_CACHE="$BATS_TEST_TMPDIR/no-moli-cache"
  export BOUCLE_FERRIDRIVER_CACHE="$BATS_TEST_TMPDIR/no-ferridriver-cache"
  # PATH is the resolution seam under test, so the explicit overrides are off.
  unset BOUCLE_MOLI BOUCLE_FERRIDRIVER
  export PATH="$STUB_DIR:$PATH"
}

teardown() {
  # Never leak the stub server, even when an assertion fired before nav-run
  # could run its EXIT trap.
  if [ -n "${STUB_MOLI_PID:-}" ] && [ -s "$STUB_MOLI_PID" ]; then
    pid="$(cat "$STUB_MOLI_PID")"
    if [ -n "$pid" ]; then
      kill "$pid" 2> /dev/null || true
    fi
  fi
  return 0
}

# Every directory on PATH except a ferridriver that would answer the resolver
# before the ladder reaches the download branch. Without this, a runner image
# that bakes ferridriver into /usr/local/bin would turn the 'unavailable' case
# into a real run.
_path_without_ferridriver() {
  dirs=()
  IFS=: read -r -a dirs <<< "$PATH"
  out=""
  for dir in "${dirs[@]}"; do
    [ -n "$dir" ] || continue
    [ -x "$dir/ferridriver" ] && continue
    out="${out:+$out:}$dir"
  done
  printf '%s' "$out"
}

# The EXIT trap's job, asserted on the PID the stub recorded for itself.
# `exec` makes that PID the python server, so `kill -0` succeeding here means
# a real browser would still be holding its port for the rest of the job.
_assert_stub_moli_gone() {
  [ -s "$STUB_MOLI_PID" ] || fail 'moli serve was never started (no PID recorded)'
  pid="$(cat "$STUB_MOLI_PID")"
  [ -n "$pid" ] || fail 'the moli stub recorded an empty PID'
  if kill -0 "$pid" 2> /dev/null; then
    fail "moli (pid $pid) is still running after bin/nav-run exited — the EXIT trap leaked it"
  fi
}

# ── Preflight ─────────────────────────────────────────────────────────
# A run that cannot happen must say why, must be a FAIL verdict rather than a
# crash, and must not start a browser it has no use for.

@test "an unset BASE exits 1 with a clear message and starts nothing" {
  run env -u BASE "$NAV_RUN"
  assert_failure
  # 1, not any non-zero: a preflight failure is a reported FAIL verdict; a
  # crash (127) or a signal would leave the reviewer with no evidence line.
  [ "$status" -eq 1 ]
  assert_output --partial 'BASE is unset'
  [ ! -e "$STUB_MOLI_LOG" ] || fail 'moli was invoked although the run had no URL'
  [ ! -e "$STUB_FERRIDRIVER_LOG" ] || fail 'ferridriver was invoked although the run had no URL'
}

@test "a missing spec directory is 'nothing to run': exit 0, nothing invoked" {
  # Not an error: a consumer with no parcours yet is the normal state, and a
  # missing directory must not read as a broken browser.
  export BOUCLE_NAV_SPEC_DIR="$BATS_TEST_TMPDIR/no-such-specs"
  run "$NAV_RUN"
  assert_success
  assert_output --partial 'nothing to run'
  [ ! -e "$STUB_MOLI_LOG" ] || fail 'moli was invoked for an empty spec directory'
  [ ! -e "$STUB_FERRIDRIVER_LOG" ] || fail 'ferridriver was invoked for an empty spec directory'
}

@test "with downloads disabled and no ferridriver on PATH, the run fails as unavailable and never starts moli" {
  rm -f "$STUB_DIR/ferridriver"
  PATH="$(_path_without_ferridriver)"
  export PATH
  export BOUCLE_FERRIDRIVER_DOWNLOAD=false

  run "$NAV_RUN"
  assert_failure
  [ "$status" -eq 1 ]
  assert_output --partial 'ferridriver unavailable'
  # moli is resolved first (the ladder order is part of the contract), so its
  # `fetch --help` probe ran — but no browser was started for a run that
  # cannot produce a verdict.
  if [ -e "$STUB_MOLI_LOG" ] && grep -q '^serve' "$STUB_MOLI_LOG"; then
    fail "moli serve was started although no runner was available: $(cat "$STUB_MOLI_LOG")"
  fi
  [ ! -e "$STUB_MOLI_PID" ] || fail 'moli served although no runner was available'
}

# ── The run ───────────────────────────────────────────────────────────

@test "the run starts moli serve with --realtime and --resource and hands ferridriver the advertised endpoint" {
  run "$NAV_RUN" --grep contact
  assert_success
  assert_output --partial "against $BASE"

  # Both flags are load-bearing, neither is a tuning knob: without --realtime
  # a viewport change after load leaves computed styles stale, and without
  # --resource Moli reports every skipped image as loaded (naturalWidth 0), so
  # every image-dependent layout collapses with no error (moli#2080).
  serve_line="$(grep '^serve ' "$STUB_MOLI_LOG" 2> /dev/null || true)"
  [ -n "$serve_line" ] || fail "moli was never asked to serve: $(cat "$STUB_MOLI_LOG" 2> /dev/null)"
  case "$serve_line" in
    *--realtime*) ;;
    *) fail "moli serve was started without --realtime: $serve_line" ;;
  esac
  case "$serve_line" in
    *--resource*) ;;
    *) fail "moli serve was started without --resource: $serve_line" ;;
  esac

  # ferridriver receives exactly the fixed invocation followed by the caller's
  # arguments, verbatim and in order.
  [ -s "$STUB_FERRIDRIVER_LOG" ] || fail 'ferridriver test was never invoked'
  argv=()
  mapfile -t argv < "$STUB_FERRIDRIVER_LOG"
  [ "${#argv[@]}" -eq 8 ] \
    || fail "expected 8 argv entries, got ${#argv[@]}: $(printf '%s ' "${argv[@]}")"
  [ "${argv[0]}" = 'test' ] || fail "first argv entry is '${argv[0]}', expected 'test'"
  [ "${argv[1]}" = '--config' ] || fail "expected --config, got '${argv[1]}'"
  [ "${argv[3]}" = '--connect' ] || fail "expected --connect, got '${argv[3]}'"
  [ "${argv[5]}" = '--forbid-only' ] || fail "expected --forbid-only, got '${argv[5]}'"
  [ "${argv[6]}" = '--grep' ] || fail "the caller's '--grep' was not forwarded verbatim: '${argv[6]}'"
  [ "${argv[7]}" = 'contact' ] || fail "the caller's 'contact' was not forwarded verbatim: '${argv[7]}'"

  # --connect must be the endpoint moli actually published on /json/version:
  # a runner attached to anything else tests a browser the suite never opened.
  [ -s "$STUB_MOLI_WS" ] || fail 'the moli stub advertised no endpoint'
  advertised="$(tail -1 "$STUB_MOLI_WS")"
  [ "${argv[4]}" = "$advertised" ] \
    || fail "--connect is '${argv[4]}', moli advertised '$advertised'"

  # …and on the port moli was started on.
  port="$(printf '%s\n' "$serve_line" | sed -n 's/.*--port \([0-9][0-9]*\).*/\1/p')"
  [ -n "$port" ] || fail "no --port in the moli invocation: $serve_line"
  case "$advertised" in
    *":${port}/"*) ;;
    *) fail "moli advertised '$advertised' but was started on port $port" ;;
  esac

  # The overlay carries $BASE as the TOML key the spec runtime reads, and it
  # lives outside the repo under test — boucle must never write into the
  # consumer it is testing.
  case "${argv[2]}" in
    "$TMPDIR"/*) ;;
    *) fail "the --config overlay is outside \$TMPDIR ('${argv[2]}'): nav-run must not write into the repo under test" ;;
  esac
  [ -s "$STUB_FERRIDRIVER_OVERLAY" ] || fail 'ferridriver was handed no readable --config overlay'
  grep -qxF '[test.use]' "$STUB_FERRIDRIVER_OVERLAY" \
    || fail "the overlay has no [test.use] table: $(cat "$STUB_FERRIDRIVER_OVERLAY")"
  expected_base="baseURL = \"$BASE\""
  grep -qxF "$expected_base" "$STUB_FERRIDRIVER_OVERLAY" \
    || fail "the overlay does not carry '$expected_base': $(cat "$STUB_FERRIDRIVER_OVERLAY")"
}

@test "ferridriver's exit status is forwarded, never swallowed" {
  export STUB_FERRIDRIVER_EXIT=7
  run "$NAV_RUN"
  [ "$status" -eq 7 ] \
    || fail "bin/nav-run exited $status although ferridriver exited 7 — the verdict was masked"
  assert_output --partial 'ferridriver stub: ran'
}

# ── Teardown ──────────────────────────────────────────────────────────
# The browser is a direct child on purpose (setsid would orphan it). A leaked
# server holds its port for the rest of the executor's life, so the trap is
# asserted on both exit paths: a passing run and a failing one.

@test "no moli process survives a successful run" {
  run "$NAV_RUN"
  assert_success
  _assert_stub_moli_gone
}

@test "no moli process survives a ferridriver failure" {
  export STUB_FERRIDRIVER_EXIT=1
  run "$NAV_RUN"
  [ "$status" -eq 1 ]
  _assert_stub_moli_gone
}
