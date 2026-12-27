#!/usr/bin/env bash
# shellcheck shell=bash
# lib/boucle-ci/ops-apply.sh — ops-apply stage: agent-free playbook rollout
# (#205). Applies the playbook at a release tag to production, or on push to
# the default branch to a non-empty staging group. Never invokes bin/jc. This
# stub fails closed until #205 lands.
boucle_ci_ops_apply() {
  echo "[boucle] ops-apply: not implemented (#205)" >&2
  return 1
}
