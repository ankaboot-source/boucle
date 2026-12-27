#!/usr/bin/env bash
# shellcheck shell=bash
# lib/boucle-ci/ops-observe.sh — ops-observe stage: agent-free fleet collector
# (#204). Runs over SSH with the observe identity against the default-branch
# inventory, never invokes bin/jc, and holds the host credential only for the
# duration of the job. This stub fails closed until #204 lands.
boucle_ci_ops_observe() {
  echo "[boucle] ops-observe: not implemented (#204)" >&2
  return 1
}
