#!/usr/bin/env bats
# test/worker-branch-reuse.bats — the worker reuses the issue's OPEN MR branch.
#
# Incident (consumer issue #432): two worker runs on the same issue computed
# two different slugs (the locale-dependent boucle_branch_name bug), pushed
# two branches and opened two MRs. Even with a deterministic slug the worker
# must not fork a second branch when an OPEN MR already exists for the issue
# (a title edited after the first run changes the slug too): the open MR's
# source_branch is the durable record of where the issue's work lives.
#
# These tests extract the "branch checkout" block of lib/boucle-ci/worker.sh,
# wrap it in a function, and drive it in a real git sandbox with the forge
# helpers stubbed. They assert observable git state, not source shape.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
}

# Extract the branch-checkout block: from the "Branch checkout" banner up to
# (excluding) the "Restore engine-owned CI file" banner.
extract_branch_checkout() {
  awk '
    /# ── Branch checkout/ { p = 1 }
    /# ── Restore engine-owned CI file/ { exit }
    p { print }
  ' lib/boucle-ci/worker.sh
}

# Build a sandbox: a bare origin with `main` plus a commit on `mr_branch`,
# and a clone whose local checkout is `main` (no local branch named after
# the MR branch — the fresh-runner case).
#   build_sandbox <tmpdir> <mr_branch>
build_sandbox() {
  local tmp="$1" mr_branch="$2"
  git init -q --bare "$tmp/origin.git"
  git -C "$tmp/origin.git" symbolic-ref HEAD refs/heads/main
  git init -q -b main "$tmp/seed"
  git -C "$tmp/seed" config user.email bot@boucle.local
  git -C "$tmp/seed" config user.name up-bot
  printf '# project\n' > "$tmp/seed/README.md"
  git -C "$tmp/seed" add README.md
  git -C "$tmp/seed" commit -qm "init"
  if [ -n "$mr_branch" ]; then
    git -C "$tmp/seed" checkout -q -b "$mr_branch"
    printf '# first iteration work\n' > "$tmp/seed/WORK.md"
    git -C "$tmp/seed" add WORK.md
    git -C "$tmp/seed" commit -qm "feat: first iteration (#432)"
    git -C "$tmp/seed" checkout -q main
  fi
  git -C "$tmp/seed" remote add origin "$tmp/origin.git"
  git -C "$tmp/seed" push -q origin main
  [ -n "$mr_branch" ] && git -C "$tmp/seed" push -q origin "$mr_branch"
  git clone -q "$tmp/origin.git" "$tmp/clone"
  git -C "$tmp/clone" config user.email bot@boucle.local
  git -C "$tmp/clone" config user.name up-bot
}

# Run the extracted block inside the sandbox.
#   run_checkout_block <tmpdir> <mr_json> <recomputed> <want_reset>
# mr_json is what forge_mr_get returns (empty string = no open MR at all).
# Stubs record the forge lookup argument and any recompute/conflict event in
# $tmp/calls; the resolved BRANCH lands in $tmp/branch.
run_checkout_block() {
  local tmp="$1" mr_json="$2" recomputed="$3" want_reset="$4"
  {
    printf '%s\n' \
      'set -uo pipefail' \
      'BOUCLE_ISSUE=432' \
      'BOUCLE_DEFAULT_BRANCH=main' \
      "want_reset=$want_reset" \
      'boucle_branch_name() { printf "%s\n" recompute >> "$CALLS"; printf "%s\n" "$RECOMPUTED"; }' \
      'forge_mr_lookup_by_branch() { printf "lookup:%s\n" "$1" >> "$CALLS"; [ -n "$MR_JSON" ] && printf "%s\n" "77"; }' \
      'forge_mr_get() { printf "%s\n" "$MR_JSON"; }' \
      'boucle_worker_rebase_conflict() { printf "%s\n" conflict >> "$CALLS"; }' \
      'run_checkout() {'
    extract_branch_checkout
    printf '%s\n' \
      '}' \
      'run_checkout' \
      'printf "%s\n" "$BRANCH" > "$OUTDIR/branch"' \
      'printf "%s\n" "$DISCARDED_SHA" > "$OUTDIR/discarded_sha"'
  } > "$tmp/checkout.sh"
  (
    cd "$tmp/clone" || exit 1
    CALLS="$tmp/calls" OUTDIR="$tmp" RECOMPUTED="$recomputed" MR_JSON="$mr_json" \
      bash "$tmp/checkout.sh"
  )
}

@test "worker: an open MR on a differently-named branch is reused, no new branch is created" {
  local tmp mr_branch="boucle/432-r-ponses-aux-formulaire-je-rejoins"
  tmp=$(mktemp -d)
  build_sandbox "$tmp" "$mr_branch"
  local mr_json="{\"source_branch\":\"$mr_branch\"}"
  run run_checkout_block "$tmp" "$mr_json" "boucle/432-reponses-aux-formulaire-je-rejoins" 0
  assert_success
  # The MR branch is checked out…
  run bash -c 'git -C "$1" symbolic-ref --short HEAD' -- "$tmp/clone"
  assert_output "$mr_branch"
  # …and the freshly computed name was NEVER turned into a branch.
  run git -C "$tmp/clone" show-ref --verify --quiet "refs/heads/boucle/432-reponses-aux-formulaire-je-rejoins"
  assert_failure
  # The lookup used the protocol key (prefix match), and the slug was not
  # recomputed at all.
  run cat "$tmp/calls"
  assert_output --partial "lookup:boucle/432"
  refute_output --partial "recompute"
  # The MR branch keeps its prior commit: no reset on the preserve path.
  run git -C "$tmp/clone" log --oneline -1
  assert_output --partial "first iteration (#432)"
  rm -rf "$tmp"
}

@test "worker: GitHub-shaped MR JSON (head.ref) is honoured too" {
  local tmp mr_branch="boucle/432-old-slug"
  tmp=$(mktemp -d)
  build_sandbox "$tmp" "$mr_branch"
  run run_checkout_block "$tmp" "{\"head\":{\"ref\":\"$mr_branch\"}}" "boucle/432-new-slug" 0
  assert_success
  run bash -c 'git -C "$1" symbolic-ref --short HEAD' -- "$tmp/clone"
  assert_output "$mr_branch"
  rm -rf "$tmp"
}

@test "worker: no open MR falls back to the computed slug, created from origin/default" {
  local tmp
  tmp=$(mktemp -d)
  build_sandbox "$tmp" ""
  run run_checkout_block "$tmp" "" "boucle/432-computed-slug" 0
  assert_success
  run bash -c 'git -C "$1" symbolic-ref --short HEAD' -- "$tmp/clone"
  assert_output "boucle/432-computed-slug"
  run cat "$tmp/calls"
  assert_output --partial "lookup:boucle/432"
  assert_output --partial "recompute"
  rm -rf "$tmp"
}

@test "worker: an MR of ANOTHER issue (prefix collision) never captures the checkout" {
  # forge_mr_lookup_by_branch prefix-matches textually: "boucle/432" also
  # matches "boucle/4320-…". A branch from issue #4320 must not be checked
  # out for #432 — fall back to the computed name.
  local tmp
  tmp=$(mktemp -d)
  build_sandbox "$tmp" "boucle/4320-other-issue"
  run run_checkout_block "$tmp" '{"source_branch":"boucle/4320-other-issue"}' "boucle/432-computed-slug" 0
  assert_success
  run bash -c 'git -C "$1" symbolic-ref --short HEAD' -- "$tmp/clone"
  assert_output "boucle/432-computed-slug"
  run cat "$tmp/calls"
  assert_output --partial "recompute"
  rm -rf "$tmp"
}

@test "worker: the reset retry strategy still discards a reused MR branch's work" {
  # The branch source changed; the retry strategies must not. reset truly
  # resets (the discarded head is published by the caller).
  local tmp mr_branch="boucle/432-old-slug"
  tmp=$(mktemp -d)
  build_sandbox "$tmp" "$mr_branch"
  # A runner that already ran the previous iteration holds the local branch.
  git -C "$tmp/clone" branch "$mr_branch" "origin/$mr_branch"
  run run_checkout_block "$tmp" "{\"source_branch\":\"$mr_branch\"}" "boucle/432-new-slug" 1
  assert_success
  run bash -c 'git -C "$1" symbolic-ref --short HEAD' -- "$tmp/clone"
  assert_output "$mr_branch"
  run bash -c 'git -C "$1" rev-parse HEAD' -- "$tmp/clone"
  local head_sha="$output"
  run bash -c 'git -C "$1" rev-parse origin/main' -- "$tmp/clone"
  [ "$head_sha" = "$output" ]
  run git -C "$tmp/clone" log --oneline -1
  refute_output --partial "first iteration (#432)"
  rm -rf "$tmp"
}

@test "worker: the reset retry strategy also fires on a fresh runner reusing an MR branch" {
  # Before the reuse change a fresh runner created the branch from the default
  # branch, so a contaminated iteration's commits never came back. Now they
  # do — reset must still discard them, or the #44 contamination fix silently
  # regresses on exactly the runners it was meant to protect.
  local tmp mr_branch="boucle/432-old-slug"
  tmp=$(mktemp -d)
  build_sandbox "$tmp" "$mr_branch"
  local contaminated_sha
  contaminated_sha=$(git -C "$tmp/clone" rev-parse "origin/$mr_branch")
  # No local branch: the block fetches the MR branch from origin.
  run run_checkout_block "$tmp" "{\"source_branch\":\"$mr_branch\"}" "boucle/432-new-slug" 1
  assert_success
  run bash -c 'git -C "$1" symbolic-ref --short HEAD' -- "$tmp/clone"
  assert_output "$mr_branch"
  run bash -c 'git -C "$1" rev-parse HEAD' -- "$tmp/clone"
  local head_sha="$output"
  run bash -c 'git -C "$1" rev-parse origin/main' -- "$tmp/clone"
  [ "$head_sha" = "$output" ]
  run bash -c 'git -C "$1" log --oneline -1' -- "$tmp/clone"
  refute_output --partial "first iteration (#432)"
  # The discarded head is recorded for the caller's tag/publish step.
  run cat "$tmp/discarded_sha"
  assert_output "$contaminated_sha"
  rm -rf "$tmp"
}

@test "worker: the preserve retry strategy rebases a reused MR branch onto origin/default" {
  local tmp mr_branch="boucle/432-old-slug"
  tmp=$(mktemp -d)
  build_sandbox "$tmp" "$mr_branch"
  # A runner that already ran the previous iteration holds the local branch.
  git -C "$tmp/clone" branch "$mr_branch" "origin/$mr_branch"
  # Advance origin/main so the reused branch is behind and a rebase is due.
  git -C "$tmp/seed" checkout -q main
  printf 'sibling\n' > "$tmp/seed/SIBLING.md"
  git -C "$tmp/seed" add SIBLING.md
  git -C "$tmp/seed" commit -qm "feat: sibling (#400)"
  git -C "$tmp/seed" push -q origin main
  git -C "$tmp/clone" fetch -q origin main
  run run_checkout_block "$tmp" "{\"source_branch\":\"$mr_branch\"}" "boucle/432-new-slug" 0
  assert_success
  run bash -c 'git -C "$1" symbolic-ref --short HEAD' -- "$tmp/clone"
  assert_output "$mr_branch"
  # Rebased onto the new tip: the prior commit is preserved, on top of it.
  run bash -c 'git -C "$1" log --oneline -2' -- "$tmp/clone"
  assert_output --partial "first iteration (#432)"
  assert_output --partial "sibling (#400)"
  run cat "$tmp/calls"
  refute_output --partial "conflict"
  rm -rf "$tmp"
}
