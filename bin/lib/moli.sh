# shellcheck shell=sh
# bin/lib/moli.sh — resolve the Moli binary used for rendering and navigation.
#
# Sourced by bin/render-preview (screenshots) and bin/nav-run (functional
# navigation checks). Single source of truth on purpose: the ladder below
# lived inline in render-preview until nav-run needed the same one, and
# two copies of a browser-resolution ladder drift the day a CI image changes
# its path.
#
# POSIX sh — render-preview is `#!/usr/bin/env sh`, so this file must stay
# sourceable by both sh and bash. No arrays, no `local`.
#
# ── Why Moli and not Chromium + agent-browser ────────────────────────────
# Measured on 2026-12-27 (issue #391), two viewports, full-page capture,
# identical sweep schedule, on a synthetic page and a real consumer page:
#
#   agent-browser 0.37.1 + Chrome 159   20.35 s /  909 MB / 13 processes
#   Moli 1.1.36 CLI, pure shell         11.05 s /   89 MB /  2 processes
#
# One Rust binary replaces a Chromium distribution (282 MB on disk) plus a
# Node daemon. There is NO daemon on the render path: one `moli fetch` per
# viewport, one process, which is why render-preview has no port allocation,
# no readiness probe and no teardown trap. nav-run DOES run `moli serve`,
# because a parcours holds one browser session across many assertions.
#
# Contract: boucle_moli_setup [tag]
#   - sets $MOLI to the binary to invoke
#   - returns 0 on success, 1 when no usable binary could be resolved
#     (the caller decides whether that is fatal — render-preview exits,
#     nav-run reports a FAIL verdict instead of dying silently)
#
# Resolution order (first hit wins):
#   1. $BOUCLE_MOLI        — explicit override (also how the bats suite
#      injects a stub, so the assertion layer is testable without a browser)
#   2. moli on PATH        — baked into the agents image
#   3. $BOUCLE_MOLI_CACHE/moli — downloaded by an earlier run in this job
#   4. download the pinned release into the cache (needs network)
#
# ── The capability probe, and why it is not a version comparison ─────────
# `moli fetch --viewport` landed in 1.1.29. Below it this whole design is
# unavailable: there is no way to size the window from the CLI, and every
# capture would come out at the default viewport. The probe asks the binary
# whether it has the flag rather than parsing `moli --version` and comparing
# numbers — a version string is a proxy for the capability, the flag is the
# capability. It runs for an explicit $BOUCLE_MOLI override too: an override
# pointing at an old binary is exactly the mistake worth catching, and a test
# stub costs one line to comply (`fetch --help` must print `--viewport`).
#
# NEVER call `set` here. Both callers set their OWN options before sourcing
# this file — bin/render-preview is `#!/usr/bin/env sh` running under `set -eu`,
# bin/nav-run runs under `set -uo pipefail` — and an option set at this depth
# silently overrides the ones the caller chose, from a file neither of them
# reads as a place where shell behaviour is configured. Guard every expansion
# individually instead.

# Pin. Keep in sync with MOLI_VERSION in docker/Dockerfile.agents;
# test/runner-toolchain.bats fails on drift. 1.1.36 is the floor that has
# been measured end to end: it also fixes `file://` navigation, WebDriver
# sendKeys without an explicit focus, and element click under --realtime.
BOUCLE_MOLI_VERSION="${BOUCLE_MOLI_VERSION:-1.1.36}"
BOUCLE_MOLI_CACHE="${BOUCLE_MOLI_CACHE:-/tmp/boucle-moli}"

# boucle_moli_download <dest-dir> <tag> — fetch and extract the release.
# Returns 0 and leaves an executable at <dest-dir>/moli, or returns 1.
boucle_moli_download() {
  _moli_dest="$1"
  _moli_tag="$2"
  _moli_asset="moli-x86_64-unknown-linux-gnu.tar.gz"
  _moli_url="https://github.com/lexmount/moli/releases/download/v${_moli_tag}/${_moli_asset}"

  command -v curl > /dev/null 2>&1 || return 1
  command -v tar > /dev/null 2>&1 || return 1

  # Extract into a dedicated empty directory: a release archive is untrusted
  # input and must not be unpacked over anything else.
  _moli_tmp="${_moli_dest}/.dl-$$"
  rm -rf "$_moli_tmp"
  mkdir -p "$_moli_tmp" || return 1

  if ! curl -fsSL --max-time 300 -o "${_moli_tmp}/${_moli_asset}" "$_moli_url"; then
    rm -rf "$_moli_tmp"
    return 1
  fi
  if ! tar xzf "${_moli_tmp}/${_moli_asset}" -C "$_moli_tmp"; then
    rm -rf "$_moli_tmp"
    return 1
  fi

  # Match on the NAME only — a tarball's mode bits are not a contract, and a
  # release packed without the executable bit would otherwise read as "no
  # binary in the archive". chmod below is what makes it runnable.
  _moli_found="$(find "$_moli_tmp" -type f -name moli 2> /dev/null | head -1)"
  if [ -z "$_moli_found" ]; then
    rm -rf "$_moli_tmp"
    return 1
  fi
  mv "$_moli_found" "${_moli_dest}/moli" || {
    rm -rf "$_moli_tmp"
    return 1
  }
  chmod +x "${_moli_dest}/moli"
  rm -rf "$_moli_tmp"
  return 0
}

boucle_moli_setup() {
  _moli_tag_label="${1:-moli}"

  if [ -n "${BOUCLE_MOLI:-}" ]; then
    MOLI="$BOUCLE_MOLI"
  elif command -v moli > /dev/null 2>&1; then
    MOLI="moli"
  elif [ -x "${BOUCLE_MOLI_CACHE}/moli" ]; then
    MOLI="${BOUCLE_MOLI_CACHE}/moli"
  elif [ "${BOUCLE_MOLI_DOWNLOAD:-true}" = "true" ] \
    && mkdir -p "$BOUCLE_MOLI_CACHE" \
    && boucle_moli_download "$BOUCLE_MOLI_CACHE" "$BOUCLE_MOLI_VERSION"; then
    MOLI="${BOUCLE_MOLI_CACHE}/moli"
  else
    echo "$_moli_tag_label: moli unavailable (not on PATH, no cache, download failed or disabled)" >&2
    return 1
  fi

  # Capability probe, not a version comparison. See the header.
  if ! "$MOLI" fetch --help 2> /dev/null | grep -q -- '--viewport'; then
    echo "$_moli_tag_label: moli at '$MOLI' has no 'fetch --viewport' — needs >= 1.1.29, found '$("$MOLI" --version 2> /dev/null || echo unknown)'" >&2
    return 1
  fi

  return 0
}
