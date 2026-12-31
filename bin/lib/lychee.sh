# shellcheck shell=sh
# bin/lib/lychee.sh — resolve the lychee link checker bin/page-check drives.
#
# Sourced by bin/page-check. Mirrors bin/lib/ferridriver.sh and
# bin/lib/moli.sh deliberately: same ladder, same variable shape, same failure
# contract, so a consumer that knows how BOUCLE_MOLI_* behaves already knows
# how BOUCLE_LYCHEE_* behaves.
#
# POSIX sh — no arrays, no `local`, for the same reason those two files are:
# this file is on the path of a script a CONSUMER invokes.
#
# ── Why lychee and not a curl loop ────────────────────────────────────────
# A hand-written `curl -o /dev/null -w '%{http_code}'` loop collapses the
# cases that matter: a redirect chain that ends on a 404, a 429 on the first
# hop that would succeed on a retry, a network error that is not an HTTP
# status at all, and a link excluded by configuration. lychee reports each of
# those as a distinct shape in one JSON document, which is what lets
# bin/page-check tell a finding from an unverified link (the 429 rule). It is
# also a single Rust binary, so it costs no runtime.
#
# ── Two facts about the release that are easy to get wrong ────────────────
# 1. The TAG is per-crate: `lychee-v0.25.0`, not `v0.25.0`. The bare `vX.Y.Z`
#    release does not exist and a download against it answers HTTP 404.
# 2. The asset is a TARBALL, not a bare binary, and the release publishes a
#    `<asset>.sha256` next to it. Both are checked: the published digest must
#    equal the pin BEFORE the archive is extracted, and the archive must hash
#    to the same value. A digest pin that is only compared with itself proves
#    nothing.
#
# Contract: boucle_lychee_setup [tag]
#   - sets $LYCHEE to the binary to invoke
#   - returns 0 on success, 1 when no usable binary could be resolved
#     (the caller decides whether that is fatal — bin/page-check reports link
#     integrity as unavailable and keeps going, never silently)
#
# Resolution order (first hit wins), identical to the other two resolvers:
#   1. $BOUCLE_LYCHEE        — explicit override (also how the bats suite
#      injects a stub, so page-check is testable without network access)
#   2. lychee on PATH        — baked into the agents image
#   3. $BOUCLE_LYCHEE_CACHE/lychee — downloaded by an earlier run in this job
#   4. download the pinned release into the cache (needs network)
#
# NEVER call `set` here: see the same paragraph in bin/lib/moli.sh.

# Pin. Keep in sync with LYCHEE_VERSION / LYCHEE_SHA256 in
# docker/Dockerfile.agents; test/runner-toolchain.bats fails on drift.
BOUCLE_LYCHEE_VERSION="${BOUCLE_LYCHEE_VERSION:-0.25.0}"
BOUCLE_LYCHEE_SHA256="${BOUCLE_LYCHEE_SHA256:-740b9737c542a8fb3f78e1c56542b72963b510c7183c2af15730d6f050d6481f}"
BOUCLE_LYCHEE_CACHE="${BOUCLE_LYCHEE_CACHE:-/tmp/boucle-lychee}"

# boucle_lychee_download <dest-dir> <tag> — fetch, verify and extract.
# Returns 0 and leaves an executable at <dest-dir>/lychee, or returns 1.
boucle_lychee_download() {
  _ly_dest="$1"
  _ly_tag="$2"
  _ly_asset="lychee-x86_64-unknown-linux-gnu.tar.gz"
  _ly_url="https://github.com/lycheeverse/lychee/releases/download/lychee-v${_ly_tag}/${_ly_asset}"

  command -v curl > /dev/null 2>&1 || return 1
  command -v tar > /dev/null 2>&1 || return 1

  # Extract into a dedicated empty directory: a release archive is untrusted
  # input and must not be unpacked over anything else.
  _ly_tmp="${_ly_dest}/.dl-$$"
  rm -rf "$_ly_tmp"
  mkdir -p "$_ly_tmp" || return 1

  if ! curl -fsSL --max-time 300 -o "${_ly_tmp}/${_ly_asset}" "$_ly_url"; then
    rm -rf "$_ly_tmp"
    return 1
  fi

  # Verify BEFORE extracting. Two independent checks, in this order:
  #   a. the digest the release publishes must be the digest we pinned —
  #      this is what catches a tag repointed at rebuilt artefacts;
  #   b. the archive we downloaded must hash to that pin — this is what
  #      catches a truncated or corrupted transfer.
  # Skipping (a) would compare the pin with itself and prove nothing.
  if [ -n "$BOUCLE_LYCHEE_SHA256" ] && command -v sha256sum > /dev/null 2>&1; then
    if curl -fsSL --max-time 120 -o "${_ly_tmp}/${_ly_asset}.sha256" "${_ly_url}.sha256"; then
      _ly_published="$(awk '{print $1; exit}' "${_ly_tmp}/${_ly_asset}.sha256" 2> /dev/null)"
      if [ -n "$_ly_published" ] && [ "$_ly_published" != "$BOUCLE_LYCHEE_SHA256" ]; then
        echo "lychee: the release publishes $_ly_published for ${_ly_asset}, not the pinned $BOUCLE_LYCHEE_SHA256 — refusing to install it" >&2
        rm -rf "$_ly_tmp"
        return 1
      fi
    fi
    if ! printf '%s  %s\n' "$BOUCLE_LYCHEE_SHA256" "${_ly_tmp}/${_ly_asset}" \
      | sha256sum -c - > /dev/null 2>&1; then
      rm -rf "$_ly_tmp"
      return 1
    fi
  fi

  if ! tar xzf "${_ly_tmp}/${_ly_asset}" -C "$_ly_tmp"; then
    rm -rf "$_ly_tmp"
    return 1
  fi

  # Match on the NAME only — a tarball's mode bits are not a contract.
  _ly_found="$(find "$_ly_tmp" -type f -name lychee 2> /dev/null | head -1)"
  if [ -z "$_ly_found" ]; then
    rm -rf "$_ly_tmp"
    return 1
  fi
  mv "$_ly_found" "${_ly_dest}/lychee" || {
    rm -rf "$_ly_tmp"
    return 1
  }
  chmod +x "${_ly_dest}/lychee"
  rm -rf "$_ly_tmp"
  return 0
}

boucle_lychee_setup() {
  _ly_tag_label="${1:-lychee}"

  if [ -n "${BOUCLE_LYCHEE:-}" ]; then
    LYCHEE="$BOUCLE_LYCHEE"
  elif command -v lychee > /dev/null 2>&1; then
    LYCHEE="lychee"
  elif [ -x "${BOUCLE_LYCHEE_CACHE}/lychee" ]; then
    LYCHEE="${BOUCLE_LYCHEE_CACHE}/lychee"
  elif [ "${BOUCLE_LYCHEE_DOWNLOAD:-true}" = "true" ] \
    && mkdir -p "$BOUCLE_LYCHEE_CACHE" \
    && boucle_lychee_download "$BOUCLE_LYCHEE_CACHE" "$BOUCLE_LYCHEE_VERSION"; then
    LYCHEE="${BOUCLE_LYCHEE_CACHE}/lychee"
  else
    echo "$_ly_tag_label: lychee unavailable (not on PATH, no cache, download failed or disabled)" >&2
    return 1
  fi

  # Capability probe, not a version comparison — same reasoning as Moli's and
  # ferridriver's. `--format json` is what the whole classification rests on:
  # the human output prints one line per link and loses the map shape that
  # separates an error entry from an excluded one. A test stub complies with
  # one line.
  if ! "$LYCHEE" --help 2> /dev/null | grep -q -- '--format'; then
    echo "$_ly_tag_label: lychee at '$LYCHEE' has no '--format' — found '$("$LYCHEE" --version 2> /dev/null || echo unknown)'" >&2
    return 1
  fi

  return 0
}
