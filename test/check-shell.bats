#!/usr/bin/env bats
# test/check-shell.bats — the shell safety gate's own regression suite.
#
# The gate exists because five unset-variable / inherited-environment defects
# reached a consumer in one window. These tests pin the detection classes:
# unquoted expansion, unbound variables, syntax errors, an EXIT trap armed
# before its handler is defined, and a browser invocation that drops the
# resource flag its image-dependent assertions rest on.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
}

write_fixture() {
  local dir="$1" name="$2" body="$3"
  mkdir -p "$dir"
  printf '%s\n' "$body" > "$dir/$name"
  chmod +x "$dir/$name"
  printf '%s\n' "$dir/$name"
}

@test "check-shell accepts a clean script" {
  tmp=$(mktemp -d)
  file=$(write_fixture "$tmp" clean.sh '#!/usr/bin/env bash
set -euo pipefail
value="a b"
printf "%s\n" "$value"')
  run bin/check-shell "$file"
  assert_success
  assert_output --partial "OK: shell safety gate"
  rm -rf "$tmp"
}

@test "check-shell rejects an unquoted expansion (SC2086)" {
  # The info-level quoting class `make lint` used to skip at
  # --severity=warning. This is the class that produced unbound/empty command
  # arguments on failure paths.
  tmp=$(mktemp -d)
  file=$(write_fixture "$tmp" unquoted.sh '#!/usr/bin/env bash
set -euo pipefail
items="a b"
printf "%s\n" $items')
  run bin/check-shell "$file"
  assert_failure
  assert_output --partial "SC2086"
  assert_output --partial "FAIL: shell safety gate"
  rm -rf "$tmp"
}

@test "check-shell rejects an unbound variable (SC2154)" {
  tmp=$(mktemp -d)
  file=$(write_fixture "$tmp" unbound.sh '#!/usr/bin/env bash
set -euo pipefail
echo "$UNDECLARED"')
  run bin/check-shell "$file"
  assert_failure
  assert_output --partial "SC2154"
  rm -rf "$tmp"
}

@test "check-shell rejects a syntax error via bash -n" {
  tmp=$(mktemp -d)
  file=$(write_fixture "$tmp" broken.sh '#!/usr/bin/env bash
if then
  echo broken
fi')
  run bin/check-shell "$file"
  assert_failure
  assert_output --partial "FAIL: shell safety gate"
  rm -rf "$tmp"
}

@test "check-shell rejects an EXIT trap armed before its handler is defined" {
  # The consumer window's health-record defect: the trap ran before the
  # extractor functions existed, so every measured field was silently empty.
  tmp=$(mktemp -d)
  file=$(write_fixture "$tmp" trap-late.sh '#!/usr/bin/env bash
set -euo pipefail
trap extract EXIT
extract() { echo "extracted"; }')
  run bin/check-shell "$file"
  assert_failure
  assert_output --partial "trap handler 'extract' is defined later"
  rm -rf "$tmp"
}

@test "check-shell accepts a trap handler defined before it is armed" {
  tmp=$(mktemp -d)
  file=$(write_fixture "$tmp" trap-early.sh '#!/usr/bin/env bash
set -euo pipefail
extract() { echo "extracted"; }
trap extract EXIT')
  run bin/check-shell "$file"
  assert_success
  rm -rf "$tmp"
}

@test "check-shell rejects a quoted EXIT trap handler defined later" {
  tmp=$(mktemp -d)
  file=$(write_fixture "$tmp" trap-quoted.sh '#!/usr/bin/env bash
set -euo pipefail
trap '"'"'extract'"'"' EXIT
extract() { echo "extracted"; }')
  run bin/check-shell "$file"
  assert_failure
  assert_output --partial "trap handler 'extract' is defined later"
  rm -rf "$tmp"
}

@test "check-shell ignores an inline EXIT trap body" {
  # An inline body is not a named handler; it must not be mistaken for a
  # function that is missing or defined late.
  tmp=$(mktemp -d)
  file=$(write_fixture "$tmp" trap-inline.sh '#!/usr/bin/env bash
set -euo pipefail
tmpfile=""
trap '"'"'rm -f "$tmpfile"'"'"' EXIT')
  run bin/check-shell "$file"
  assert_success
  rm -rf "$tmp"
}

@test "check-shell routes .bats files to bats --count, not bash -n" {
  # .bats is bats DSL: bash -n rejects every `@test` block and shellcheck
  # reports bats idioms as defects. The gate must run bats' gather phase on
  # them so a valid suite passes instead of failing on syntax that is not bash.
  tmp=$(mktemp -d)
  file=$(write_fixture "$tmp" sample.bats '#!/usr/bin/env bats

@test "a valid bats file" {
  [ 1 -eq 1 ]
}')
  run bin/check-shell "$file"
  assert_success
  assert_output --partial ">> bats --count"
  assert_output --partial "OK: shell safety gate"
  rm -rf "$tmp"
}

@test "check-shell rejects a .bats file whose test body is not valid" {
  # bats --count parses test bodies during the gather phase, so a malformed
  # block must still fail the gate — .bats is checked, not ignored.
  tmp=$(mktemp -d)
  file=$(write_fixture "$tmp" broken.bats '#!/usr/bin/env bats

@test "broken" {
  if then
    echo x
  fi
}')
  run bin/check-shell "$file"
  assert_failure
  assert_output --partial "FAIL: shell safety gate"
  rm -rf "$tmp"
}

@test "check-shell rejects a case with no *) assigning a variable used after esac" {
  # #282: the case matched bare states while the value kept the prefix, no
  # arm matched, and the job died on "TARGET: unbound variable".
  tmp=$(mktemp -d)
  file=$(write_fixture "$tmp" case-missing.sh '#!/usr/bin/env bash
set -euo pipefail
state="approval"
case "$state" in
  approval) TARGET="done" ;;
  working) TARGET="human" ;;
esac
echo "$TARGET"')
  run bin/check-shell "$file"
  assert_failure
  assert_output --partial "[case-exhaustive]"
  assert_output --partial 'assigns "TARGET"'
  rm -rf "$tmp"
}

@test "check-shell accepts a case with a *) fallback" {
  tmp=$(mktemp -d)
  file=$(write_fixture "$tmp" case-default.sh '#!/usr/bin/env bash
set -euo pipefail
state="approval"
case "$state" in
  approval) TARGET="done" ;;
  *) TARGET="human" ;;
esac
echo "$TARGET"')
  run bin/check-shell "$file"
  assert_success
  rm -rf "$tmp"
}

@test "check-shell accepts a variable assigned before the case" {
  # The numeric-guard idiom assigns the variable unconditionally first, so
  # no branch can leave it unset.
  tmp=$(mktemp -d)
  file=$(write_fixture "$tmp" case-preassigned.sh '#!/usr/bin/env bash
set -euo pipefail
n=5
case "$n" in *[!0-9]*) n=0 ;; esac
echo "$n"')
  run bin/check-shell "$file"
  assert_success
  rm -rf "$tmp"
}

@test "check-shell honours the documented case-exhaustive suppression marker" {
  tmp=$(mktemp -d)
  file=$(write_fixture "$tmp" case-suppressed.sh '#!/usr/bin/env bash
set -euo pipefail
state="approval"
# boucle:case-exhaustive-ok # exhaustive over a closed vocabulary; the after-esac use reassigns first.
case "$state" in
  approval) TARGET="done" ;;
esac
echo "$TARGET"')
  run bin/check-shell "$file"
  assert_success
  rm -rf "$tmp"
}

@test "check-shell rejects a bare expansion of a payload-derived variable" {
  # #305: a payload variant that omits the field turns a bare expansion into
  # `VAR: unbound variable` — a hard job kill with no skip reason. The lint
  # must fire on the new call site before a consumer finds it.
  tmp=$(mktemp -d)
  file=$(write_fixture "$tmp" payload-bare.sh '#!/usr/bin/env bash
set -euo pipefail
# reads BOUCLE_TRIGGER_PAYLOAD
echo "$MR_NOTE_SOURCE_BRANCH"')
  run bin/check-shell "$file"
  assert_failure
  assert_output --partial "[payload-expansion]"
  assert_output --partial 'payload-derived variable $MR_NOTE_SOURCE_BRANCH'
  rm -rf "$tmp"
}

@test "check-shell accepts a defaulted payload-derived expansion" {
  tmp=$(mktemp -d)
  file=$(write_fixture "$tmp" payload-default.sh '#!/usr/bin/env bash
set -euo pipefail
# reads BOUCLE_TRIGGER_PAYLOAD
echo "${MR_NOTE_SOURCE_BRANCH:-}"')
  run bin/check-shell "$file"
  assert_success
  rm -rf "$tmp"
}

@test "check-shell accepts a payload-derived variable initialised before use" {
  tmp=$(mktemp -d)
  file=$(write_fixture "$tmp" payload-init.sh '#!/usr/bin/env bash
set -euo pipefail
# reads BOUCLE_TRIGGER_PAYLOAD
MR_NOTE_SOURCE_BRANCH=""
echo "$MR_NOTE_SOURCE_BRANCH"')
  run bin/check-shell "$file"
  assert_success
  rm -rf "$tmp"
}

@test "check-shell rejects a moli invocation with no resource flag" {
  # lesson #129: without --resource Moli skips optional resource families
  # (images first) and reports each skipped one as a loaded resource, so the
  # page renders with no images and nothing fails. The invocation spans
  # continuation lines, so the finding must land on the line it STARTS on —
  # not on the line that happens to carry the other flags.
  tmp=$(mktemp -d)
  file=$(write_fixture "$tmp" moli-continued.sh '#!/usr/bin/env bash
set -uo pipefail
URL=http://127.0.0.1/
port=9400
moli serve \
  --realtime \
  --port "$port" \
  --lazy
echo "$URL"')
  run bin/check-shell "$file"
  assert_failure
  assert_output --partial "moli-continued.sh:5:"
  assert_output --partial "[moli-resource]"
  assert_output --partial "--resource"
  rm -rf "$tmp"
}

@test "check-shell accepts a moli invocation carrying --resource" {
  tmp=$(mktemp -d)
  file=$(write_fixture "$tmp" moli-resource.sh '#!/usr/bin/env bash
set -uo pipefail
URL=http://127.0.0.1/
moli fetch --resource --dump screenshot_full "$URL" > /dev/null')
  run bin/check-shell "$file"
  assert_success
  assert_output --partial "OK: shell safety gate"
  rm -rf "$tmp"
}

@test "check-shell accepts a resource flag on a continuation line" {
  # The flag is routinely written below the invocation, and the binary is
  # routinely reached through a variable: the check must decide on the WHOLE
  # command and still recognise "$MOLI" as the browser.
  tmp=$(mktemp -d)
  file=$(write_fixture "$tmp" moli-flag-late.sh '#!/usr/bin/env bash
set -uo pipefail
URL=http://127.0.0.1/
MOLI=moli
"$MOLI" fetch \
  --dump screenshot_full \
  --resource \
  "$URL" > /dev/null')
  run bin/check-shell "$file"
  assert_success
  assert_output --partial "OK: shell safety gate"
  rm -rf "$tmp"
}
