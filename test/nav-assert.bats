#!/usr/bin/env bats
# test/nav-assert.bats — bin/nav-assert, the assertion layer over WebDriver Classic.
#
# The test that matters is "nav_is FAILs on a hidden element". The browser's
# element-state endpoints are QUERIES, not assertions, and the trap survived
# the change of engine (agent-browser → moli serve, issue #391). Under
# WebDriver:
#
#   GET element/<visible>/displayed      → {"value": true},  HTTP 200
#   GET element/<display:none>/displayed → {"value": false}, HTTP 200  ← trap
#   POST element with an absent selector → {"value":{"error":"no such element"}}
#
# A parcours built on "did the request succeed" therefore reports PASS on a
# broken UI. Everything else here guards that property's edges.
#
# No browser is needed: BOUCLE_MOLI injects a stub. nav-assert drives WebDriver
# over plain HTTP, so the stub is a stub SERVER, not a stub CLI — the stub
# binary's `serve` subcommand execs a routed WebDriver server that reproduces
# the measured response shapes quoted above, and its `fetch --help` prints
# --viewport so bin/lib/moli.sh's capability probe accepts it. That keeps the
# suite runnable on any runner, and keeps the probe itself under test (see
# "a moli without fetch --viewport is rejected").

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  export BOUCLE_HOME="$PWD"

  # Stub Moli. Two subcommands, both load-bearing:
  #   fetch --help   → prints --viewport, or bin/lib/moli.sh refuses the
  #                    override (the probe is deliberate: see its header)
  #   serve …        → execs the routed WebDriver server below. `exec` keeps
  #                    one process, so the PID nav-assert's EXIT trap kills IS
  #                    the server — nothing is orphaned holding the port.
  cat > "$BATS_TEST_TMPDIR/moli" << 'MOLI_EOF'
#!/usr/bin/env bash
here="$(cd "$(dirname "$0")" && pwd)"
case "${1:-}" in
  fetch)
    echo 'Usage: moli fetch [OPTIONS] <URL>'
    echo '      --viewport <WIDTHxHEIGHT>  Size the window in CSS pixels'
    exit 0
    ;;
  serve)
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
    exec python3 "$here/stub-webdriver.py" "$port"
    ;;
  --version) echo 'moli 1.1.36 (stub)' ;;
  *) exit 0 ;;
esac
MOLI_EOF
  chmod +x "$BATS_TEST_TMPDIR/moli"

  # Routed WebDriver Classic server. Selector policy, chosen to keep the one
  # property under test sharp:
  #   *ghost*, *nowhere*  → no such element: {"value":{"error":"no such element"}}
  #   *hidden*            → FOUND, not displayed: {"value": false}, HTTP 200 ← trap
  #   anything else       → FOUND, displayed:    {"value": true},  HTTP 200
  # A 404 status accompanies the error bodies because WebDriver uses one, and
  # nav-assert must read the BODY, not the status — that is the trap.
  cat > "$BATS_TEST_TMPDIR/stub-webdriver.py" << 'PY'
import http.server, json, socketserver, sys

ELEMENT_KEY = 'element-6066-11e4-a52e-4f735466cecf'


def state_for(sel):
    """The measured element state, or None for 'no such element'."""
    if 'ghost' in sel or 'nowhere' in sel:
        return None
    hidden = 'hidden' in sel
    return {
        'displayed': not hidden,
        'enabled': True,
        'selected': not hidden,
        'text': 'Merci pour votre message',
    }


seen = {}  # element id -> selector
page = {'url': 'about:blank'}
counter = [0]


class Handler(http.server.BaseHTTPRequestHandler):
    # Quiet: the server's access log would land in the test output.
    def log_message(self, *args):
        pass

    def _json(self, payload, code=200):
        # Compact separators on purpose: nav-assert greps for `"ready":true`
        # on /status, and json.dumps' default ", " separator would not match.
        body = json.dumps(payload, separators=(',', ':')).encode()
        self.send_response(code)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _read_json(self):
        try:
            n = int(self.headers.get('Content-Length') or 0)
        except ValueError:
            n = 0
        raw = self.rfile.read(n) if n else b''
        try:
            return json.loads(raw or b'{}')
        except ValueError:
            return {}

    def _parts(self):
        return self.path.split('?', 1)[0].strip('/').split('/')

    def do_GET(self):
        p = self._parts()
        if p == ['status']:
            return self._json({'value': {'ready': True, 'message': ''}})
        if len(p) == 3 and p[0] == 'session' and p[2] == 'url':
            return self._json({'value': page['url']})
        if len(p) == 5 and p[2] == 'element':
            sel = seen.get(p[3])
            st = state_for(sel) if sel is not None else None
            if st is None:
                return self._json(
                    {'value': {'error': 'stale element reference',
                               'message': 'unknown element id'}}, 404)
            endpoint = p[4]
            if endpoint == 'text':
                return self._json({'value': st['text']})
            if endpoint in ('displayed', 'enabled', 'selected'):
                return self._json({'value': st[endpoint]})
            return self._json(
                {'value': {'error': 'unknown command', 'message': endpoint}}, 404)
        return self._json(
            {'value': {'error': 'unknown command', 'message': self.path}}, 404)

    def do_POST(self):
        p = self._parts()
        body = self._read_json()
        if p == ['session']:
            return self._json({'value': {'sessionId': 'stub-session',
                                         'capabilities': {}}})
        if len(p) == 3 and p[2] == 'url':
            page['url'] = body.get('url') or 'about:blank'
            return self._json({'value': None})
        if len(p) == 3 and p[2] == 'element':
            sel = body.get('value') or ''
            if state_for(sel) is None:
                return self._json(
                    {'value': {'error': 'no such element',
                               'message': 'no such element: ' + sel}}, 404)
            counter[0] += 1
            eid = 'e%d' % counter[0]
            seen[eid] = sel
            return self._json({'value': {ELEMENT_KEY: eid}})
        if len(p) == 5 and p[2] == 'element':
            # click / value: an ACTION does report an error for a missing
            # element, which is exactly the asymmetry nav-assert relies on.
            if p[3] not in seen:
                return self._json(
                    {'value': {'error': 'stale element reference',
                               'message': 'unknown element id'}}, 404)
            return self._json({'value': None})
        if p[2:] == ['window', 'rect']:
            return self._json({'value': {'x': body.get('x', 0),
                                         'y': body.get('y', 0),
                                         'width': body.get('width', 0),
                                         'height': body.get('height', 0)}})
        return self._json(
            {'value': {'error': 'unknown command', 'message': self.path}}, 404)

    def do_DELETE(self):
        self._read_json()
        return self._json({'value': None})


socketserver.TCPServer.allow_reuse_address = True
with socketserver.TCPServer(('127.0.0.1', int(sys.argv[1])), Handler) as httpd:
    httpd.serve_forever()
PY

  export BOUCLE_MOLI="$BATS_TEST_TMPDIR/moli"
  export BASE="http://preview.example.test"
}

# Run a parcours body with nav-assert sourced, in its own bash so the EXIT
# trap fires and sets the status the way a real parcours does.
run_parcours() {
  run bash -c "
    export BOUCLE_HOME='$BOUCLE_HOME' BOUCLE_MOLI='$BOUCLE_MOLI' BASE='$BASE'
    source '$BOUCLE_HOME/bin/nav-assert'
    $1
  "
}

# ── Syntax ────────────────────────────────────────────────────────────

@test "bin/nav-assert parses without syntax error" {
  run bash -n bin/nav-assert
  assert_success
}

@test "bin/lib/moli.sh parses without syntax error" {
  # POSIX sh: render-preview is #!/usr/bin/env sh and sources the same file.
  run sh -n bin/lib/moli.sh
  assert_success
}

# ── The trap: a false assertion must FAIL ─────────────────────────────

@test "nav_is FAILs on a hidden element (WebDriver answers false with HTTP 200)" {
  run_parcours 'nav_is visible "#hidden-box" "Le bandeau est affiché"'
  assert_failure
  assert_output --partial "NAV: FAIL — Le bandeau est affiché (expected visible, got false)"
  assert_output --partial "0 passed, 1 failed"
}

@test "nav_is PASSes on a visible element" {
  run_parcours 'nav_is visible "#vis-title" "Le titre est affiché"'
  assert_success
  assert_output --partial "NAV: PASS — Le titre est affiché"
  assert_output --partial "1 passed, 0 failed"
}

@test "nav_is FAILs on an absent element" {
  run_parcours 'nav_is visible "#nowhere" "Le formulaire est affiché"'
  assert_failure
  assert_output --partial "NAV: FAIL — Le formulaire est affiché (element not found)"
}

@test "nav_is FAILs on an unknown state instead of testing something else" {
  run_parcours 'nav_is green "#vis-title" "Le titre est vert"'
  assert_failure
  assert_output --partial 'unknown state "green"'
}

# ── Empty parcours must never read as PASS ────────────────────────────

@test "a parcours with zero assertions exits non-zero" {
  run_parcours 'true'
  assert_failure
  assert_output --partial "no assertion ran — treated as FAIL"
}

@test "nav_viewport alone is not an assertion" {
  run_parcours 'nav_viewport 390 844'
  assert_failure
  assert_output --partial "no assertion ran"
}

# ── Assertions accumulate instead of aborting ─────────────────────────

@test "a failing assertion does not stop the parcours" {
  run_parcours '
    nav_is visible "#hidden-box" "Critère A"
    nav_is visible "#vis-title"  "Critère B"
    nav_is visible "#nowhere"    "Critère C"
  '
  assert_failure
  assert_output --partial "NAV: FAIL — Critère A"
  assert_output --partial "NAV: PASS — Critère B"
  assert_output --partial "NAV: FAIL — Critère C"
  assert_output --partial "1 passed, 2 failed"
}

# ── Actions ───────────────────────────────────────────────────────────
# Actions DO report an error for a missing element, so their verdict is
# trustworthy — but they are still recorded, never fatal.

@test "nav_open resolves a relative path against \$BASE" {
  run_parcours 'nav_open "/contact"'
  assert_success
  assert_output --partial "NAV: PASS — Ouvre http://preview.example.test/contact"
}

@test "nav_open passes an absolute URL through unchanged" {
  run_parcours 'nav_open "https://elsewhere.example.test/x"'
  assert_success
  assert_output --partial "https://elsewhere.example.test/x"
}

@test "nav_click FAILs when the element is missing" {
  run_parcours 'nav_click "#ghost-button" "Le bouton est cliquable"'
  assert_failure
  assert_output --partial "NAV: FAIL — Le bouton est cliquable"
  assert_output --partial "element not found"
}

@test "nav_click PASSes on a present element" {
  run_parcours 'nav_click "#vis-button" "Le bouton est cliquable"'
  assert_success
  assert_output --partial "NAV: PASS — Le bouton est cliquable"
}

@test "nav_fill PASSes on a present field" {
  run_parcours 'nav_fill "#email" "a@b.test" "Le champ email accepte une saisie"'
  assert_success
  assert_output --partial "NAV: PASS — Le champ email accepte une saisie"
}

# ── Content ───────────────────────────────────────────────────────────

@test "nav_text PASSes when the substring is present" {
  run_parcours 'nav_text "#vis-confirm" "Merci" "Une confirmation s'"'"'affiche"'
  assert_success
  assert_output --partial "NAV: PASS — Une confirmation s'affiche"
}

@test "nav_text FAILs when the substring is absent" {
  run_parcours 'nav_text "#vis-confirm" "Erreur" "Un message d'"'"'erreur s'"'"'affiche"'
  assert_failure
  assert_output --partial 'expected to contain "Erreur"'
}

# ── Degraded browser ──────────────────────────────────────────────────
# A missing URL, a missing HTTP client or an unusable binary must produce a
# FAIL verdict, never a silent PASS and never an unbound-variable crash before
# any line is printed: a parcours that dies early leaves the reviewer with no
# evidence at all.

@test "an unset BASE FAILs every step instead of crashing" {
  run bash -c "
    export BOUCLE_HOME='$BOUCLE_HOME' BOUCLE_MOLI='$BOUCLE_MOLI'
    unset BASE
    source '$BOUCLE_HOME/bin/nav-assert' 2>/dev/null
    nav_open '/contact'
    nav_is visible '#vis-title' 'Le titre est affiché'
  "
  assert_failure
  assert_output --partial "NAV: FAIL — Ouvre /contact (BASE is unset"
  assert_output --partial "NAV: FAIL — Le titre est affiché (BASE is unset"
  assert_output --partial "0 passed, 2 failed"
}

@test "a missing jq FAILs every step instead of crashing" {
  run bash -c "
    export BOUCLE_HOME='$BOUCLE_HOME' BOUCLE_MOLI='$BOUCLE_MOLI' BASE='$BASE'
    export PATH=/nonexistent
    source '$BOUCLE_HOME/bin/nav-assert' 2>/dev/null
    nav_is visible '#vis-title' 'Le titre est affiché'
  "
  assert_failure
  assert_output --partial "jq is required by the WebDriver client"
}

@test "an unresolvable moli FAILs every step instead of crashing" {
  run bash -c "
    export BOUCLE_HOME='$BOUCLE_HOME' BASE='$BASE'
    export BOUCLE_MOLI='/nonexistent/moli' BOUCLE_MOLI_DOWNLOAD=false
    source '$BOUCLE_HOME/bin/nav-assert' 2>/dev/null
    nav_open '/contact'
    nav_is visible '#vis-title' 'Le titre est affiché'
  "
  assert_failure
  assert_output --partial "browser unavailable"
}

@test "a moli without fetch --viewport is rejected by the capability probe" {
  # The probe is not a version check by accident: an override pointing at a
  # pre-1.1.29 binary cannot size the window, so every capture would silently
  # come out at the default viewport. Fail loudly instead.
  cat > "$BATS_TEST_TMPDIR/old-moli" << 'OLD_EOF'
#!/usr/bin/env bash
echo 'Usage: moli fetch <URL>'
exit 0
OLD_EOF
  chmod +x "$BATS_TEST_TMPDIR/old-moli"
  run bash -c "
    export BOUCLE_HOME='$BOUCLE_HOME' BASE='$BASE'
    export BOUCLE_MOLI='$BATS_TEST_TMPDIR/old-moli'
    source '$BOUCLE_HOME/bin/nav-assert' 2>/dev/null
    nav_is visible '#vis-title' 'Le titre est affiché'
  "
  assert_failure
  assert_output --partial "browser unavailable"

  # And the diagnostic names the binary and the missing flag, so the operator
  # does not have to guess which moli on the runner was picked up.
  # `export`, not a command-prefix assignment: bash discards the latter for a
  # special builtin like `.`, and setup's exported BOUCLE_MOLI would win.
  run bash -c "
    export BOUCLE_MOLI='$BATS_TEST_TMPDIR/old-moli'
    . '$BOUCLE_HOME/bin/lib/moli.sh'
    boucle_moli_setup nav-assert
  "
  assert_failure
  assert_output --partial "has no 'fetch --viewport'"
}
