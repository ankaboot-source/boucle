# shellcheck shell=sh
# bin/lib/ferridriver.sh — resolve the ferridriver binary that runs parcours specs.
#
# Sourced by bin/nav-run. Mirrors bin/lib/moli.sh deliberately: same ladder,
# same variable shape, same failure contract, so a consumer that knows how
# BOUCLE_MOLI_* behaves already knows how BOUCLE_FERRIDRIVER_* behaves.
#
# POSIX sh — no arrays, no `local`, for the same reason bin/lib/moli.sh is:
# this file is on the path of a script a CONSUMER invokes.
#
# ── Why ferridriver and not a hand-written DSL ───────────────────────────
# bin/nav-assert was 428 lines of bash speaking WebDriver Classic over
# curl + jq. It had no auto-wait, no role/label locators and produced no
# versionable artifact, and `tests/nav/` was empty in all five consumers:
# the feature shipped and nobody ever opted in.
#
# ferridriver 0.9.0 is a statically linked Rust binary with a
# Playwright-compatible API. It bundles TypeScript specs and runs them as
# QuickJS bytecode on an engine embedded in the binary — no Node involved.
# Measured on 2026-12-29 against `moli serve --realtime --resource`,
# in a project with NO node_modules and NO package.json:
#
#   ✓ tests/bare.spec.ts > sans node_modules (260ms)   1 passed (263ms)
#
# `ldd` reports `statically linked`. The `node_modules/*.d.ts` files
# `ferridriver init` writes are editor completion only — the run resolves
# `@ferridriver/test` inside the binary. The spec DIALECT is Playwright's, which
# is where the resemblance stops: an unedited spec does not load under
# `playwright test` (that import resolves nowhere on npm) and the runner's CDP
# connection to `moli serve` fails. Only the `playwright-core` library drives
# the same endpoint (`chromium.connectOverCDP`, measured). Measured 2026-12-30
# with Playwright 1.66.1 — see LOOP.md §Functional navigation checks.
#
# Contract: boucle_ferridriver_setup [tag]
#   - sets $FERRIDRIVER to the binary to invoke
#   - returns 0 on success, 1 when no usable binary could be resolved
#     (the caller decides whether that is fatal)
#
# Resolution order (first hit wins), identical to Moli's:
#   1. $BOUCLE_FERRIDRIVER            — explicit override (also how the bats
#      suite injects a stub, so nav-run is testable without a real runner)
#   2. ferridriver on PATH            — baked into the agents image
#   3. $BOUCLE_FERRIDRIVER_CACHE/…    — downloaded by an earlier run in this job
#   4. download the pinned release into the cache (needs network)
#
# NEVER call `set` here: see the same paragraph in bin/lib/moli.sh.

# Pin. Keep in sync with FERRIDRIVER_VERSION / FERRIDRIVER_SHA256 in
# docker/Dockerfile.agents; test/runner-toolchain.bats fails on drift.
# Pre-1.0 and breaking changes are announced between minor versions, so the
# pin is the contract: never widen it without re-running the parcours suite.
BOUCLE_FERRIDRIVER_VERSION="${BOUCLE_FERRIDRIVER_VERSION:-0.9.0}"
BOUCLE_FERRIDRIVER_SHA256="${BOUCLE_FERRIDRIVER_SHA256:-290f3bfe006eb249ce2725c24c38796eca48cb52d2cdb487b0ed090f19911776}"
BOUCLE_FERRIDRIVER_CACHE="${BOUCLE_FERRIDRIVER_CACHE:-/tmp/boucle-ferridriver}"

# boucle_ferridriver_download <dest-dir> <tag> — fetch, verify and extract.
# Returns 0 and leaves an executable at <dest-dir>/ferridriver, or returns 1.
#
# The musl target is deliberate: statically linked, so it runs on the slim
# Debian base and on an Alpine runner without a libc question.
boucle_ferridriver_download() {
  _fd_dest="$1"
  _fd_tag="$2"
  _fd_asset="ferridriver-${_fd_tag}-x86_64-unknown-linux-musl.tar.gz"
  _fd_url="https://github.com/salamaashoush/ferridriver/releases/download/v${_fd_tag}/${_fd_asset}"

  command -v curl > /dev/null 2>&1 || return 1
  command -v tar > /dev/null 2>&1 || return 1

  # Extract into a dedicated empty directory: a release archive is untrusted
  # input and must not be unpacked over anything else.
  _fd_tmp="${_fd_dest}/.dl-$$"
  rm -rf "$_fd_tmp"
  mkdir -p "$_fd_tmp" || return 1

  if ! curl -fsSL --max-time 600 -o "${_fd_tmp}/${_fd_asset}" "$_fd_url"; then
    rm -rf "$_fd_tmp"
    return 1
  fi

  # Verify BEFORE extracting. The release publishes a .sha256 next to the
  # asset; the pin above is that digest, recorded here so a swapped release
  # fails loudly instead of running.
  if [ -n "$BOUCLE_FERRIDRIVER_SHA256" ] && command -v sha256sum > /dev/null 2>&1; then
    if ! printf '%s  %s\n' "$BOUCLE_FERRIDRIVER_SHA256" "${_fd_tmp}/${_fd_asset}" \
      | sha256sum -c - > /dev/null 2>&1; then
      rm -rf "$_fd_tmp"
      return 1
    fi
  fi

  if ! tar xzf "${_fd_tmp}/${_fd_asset}" -C "$_fd_tmp"; then
    rm -rf "$_fd_tmp"
    return 1
  fi

  # Match on the NAME only — a tarball's mode bits are not a contract.
  _fd_found="$(find "$_fd_tmp" -type f -name ferridriver 2> /dev/null | head -1)"
  if [ -z "$_fd_found" ]; then
    rm -rf "$_fd_tmp"
    return 1
  fi
  mv "$_fd_found" "${_fd_dest}/ferridriver" || {
    rm -rf "$_fd_tmp"
    return 1
  }
  chmod +x "${_fd_dest}/ferridriver"
  rm -rf "$_fd_tmp"
  return 0
}

boucle_ferridriver_setup() {
  _fd_tag_label="${1:-ferridriver}"

  if [ -n "${BOUCLE_FERRIDRIVER:-}" ]; then
    FERRIDRIVER="$BOUCLE_FERRIDRIVER"
  elif command -v ferridriver > /dev/null 2>&1; then
    FERRIDRIVER="ferridriver"
  elif [ -x "${BOUCLE_FERRIDRIVER_CACHE}/ferridriver" ]; then
    FERRIDRIVER="${BOUCLE_FERRIDRIVER_CACHE}/ferridriver"
  elif [ "${BOUCLE_FERRIDRIVER_DOWNLOAD:-true}" = "true" ] \
    && mkdir -p "$BOUCLE_FERRIDRIVER_CACHE" \
    && boucle_ferridriver_download "$BOUCLE_FERRIDRIVER_CACHE" "$BOUCLE_FERRIDRIVER_VERSION"; then
    FERRIDRIVER="${BOUCLE_FERRIDRIVER_CACHE}/ferridriver"
  else
    echo "$_fd_tag_label: ferridriver unavailable (not on PATH, no cache, download failed or disabled)" >&2
    return 1
  fi

  # Capability probe, not a version comparison — same reasoning as Moli's.
  # `test --connect` is what the whole design rests on: without it the runner
  # would have to launch its own browser, which is the Chromium distribution
  # this engine exists to avoid. A test stub complies with one line.
  if ! "$FERRIDRIVER" test --help 2> /dev/null | grep -q -- '--connect'; then
    echo "$_fd_tag_label: ferridriver at '$FERRIDRIVER' has no 'test --connect' — found '$("$FERRIDRIVER" --version 2> /dev/null || echo unknown)'" >&2
    return 1
  fi

  return 0
}
