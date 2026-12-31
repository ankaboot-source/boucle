# shellcheck shell=sh
# bin/lib/axe.sh — resolve the vendored axe-core bundle bin/page-check injects.
#
# Sourced by bin/page-check. Mirrors bin/lib/moli.sh and
# bin/lib/ferridriver.sh deliberately: same pin shape, same failure contract,
# so a consumer that knows how BOUCLE_MOLI_* behaves already knows how
# BOUCLE_AXE_* behaves.
#
# POSIX sh — no arrays, no `local`, for the same reason those two files are.
#
# ── Why the bundle is VENDORED and not downloaded ─────────────────────────
# The two other tools on the page-check path (moli, lychee) are executables the
# agents image already bakes in, so a job resolves them from PATH and only
# falls back to a download on a runner without the image. axe-core is
# different in one decisive way: it is the ORACLE. A digest that CI re-checks
# at run time protects against a corrupted download; it does not protect
# against the upstream asset quietly changing what it reports. Vendoring the
# file in the repository is what makes the verdict reproducible from the git
# tree alone — the a11y findings of a given commit cannot change because npm
# republished 4.14.1 or because a CDN served something else.
#
# Hence: the file lives at bin/vendor/axe-core/axe.min.js, unmodified, with its
# MPL-2.0 LICENSE next to it (see NOTICE at the repo root). The pin below is
# the sha256 of that file; a test in test/runner-toolchain.bats fails when the
# two drift apart.
#
# Contract: boucle_axe_setup [tag]
#   - prints the path of the verified bundle on stdout
#   - returns 0 on success, 1 when the bundle is missing or does not match the
#     pin, with a diagnostic on stderr (the caller prefixes its
#     own context, like the other two resolvers)
#
# Resolution order (first hit wins):
#   1. $BOUCLE_AXE_JS        — explicit override (also how the bats suite
#      injects a synthetic bundle). STILL hash-checked: pointing the scan at a
#      different bundle is exactly the drift the pin exists to catch.
#   2. $BOUCLE_HOME/bin/vendor/axe-core/axe.min.js — the engine checkout
#      (bin/jc exports BOUCLE_HOME).
#   3. vendor/axe-core/axe.min.js next to the sourcing script's bin/
#      directory — a consumer invoking bin/page-check directly, with no
#      BOUCLE_HOME in its environment.
#
# NEVER call `set` here: see the same paragraph in bin/lib/moli.sh.

# Pin. Keep in sync with the vendored file and with the axe-core version the
# eval banner prints; test/runner-toolchain.bats fails on drift.
# 4.14.1 is the version measured end to end on 2026-12-31 (issue #459):
# `moli fetch --layout` + this bundle + a 130 ms eval, byte-identical output
# across viewports and scroll positions for the wcag2a/wcag2aa/best-practice
# tag set.
BOUCLE_AXE_VERSION="${BOUCLE_AXE_VERSION:-4.14.1}"
BOUCLE_AXE_SHA256="${BOUCLE_AXE_SHA256:-29348999450cdf2849a8e70b7912fc2da85a849da39c0d0d5394f51d4a9ed95c}"

# Test escape hatch, documented and OFF by default. A synthetic bundle cannot
# carry the real digest, so a test that exercises the page-check pipeline
# without the real oracle sets BOUCLE_AXE_SKIP_VERIFY=1. It is named here, in
# one place, so `grep BOUCLE_AXE_SKIP_VERIFY bin/ test/` answers "who skipped
# the pin".
boucle_axe_setup() {
  _axe_label="${1:-axe}"

  if [ -n "${BOUCLE_AXE_JS:-}" ]; then
    _axe_path="$BOUCLE_AXE_JS"
  elif [ -n "${BOUCLE_HOME:-}" ] && [ -f "${BOUCLE_HOME}/bin/vendor/axe-core/axe.min.js" ]; then
    _axe_path="${BOUCLE_HOME}/bin/vendor/axe-core/axe.min.js"
  else
    # $0 is the CALLER's path (POSIX sh has no BASH_SOURCE): bin/page-check
    # sources this file from bin/lib/, so the bundle sits under bin/vendor.
    _axe_path="$(dirname -- "$0")/vendor/axe-core/axe.min.js"
  fi

  if [ ! -f "$_axe_path" ]; then
    echo "$_axe_label: axe-core bundle not found at '$_axe_path' — the a11y scan cannot run" >&2
    return 1
  fi

  if [ "${BOUCLE_AXE_SKIP_VERIFY:-}" = "1" ]; then
    printf '%s\n' "$_axe_path"
    return 0
  fi

  if ! command -v sha256sum > /dev/null 2>&1; then
    echo "$_axe_label: sha256sum not found — cannot verify the axe-core bundle at '$_axe_path'" >&2
    return 1
  fi

  _axe_actual="$(sha256sum "$_axe_path" 2> /dev/null | awk '{print $1; exit}')"
  if [ "$_axe_actual" != "$BOUCLE_AXE_SHA256" ]; then
    echo "$_axe_label: axe-core bundle at '$_axe_path' does not match the pin (expected $BOUCLE_AXE_SHA256, found ${_axe_actual:-nothing}) — refusing to run an unverified oracle" >&2
    return 1
  fi

  printf '%s\n' "$_axe_path"
  return 0
}
