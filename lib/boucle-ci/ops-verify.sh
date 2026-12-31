#!/usr/bin/env bash
# shellcheck shell=bash
# lib/boucle-ci/ops-verify.sh — credential-free verification of ops MRs (#192).
#
# Runs on every boucle/* MR of an ops consumer. The job is CREDENTIAL-FREE by
# contract: no `environment:`, no BOUCLE_OPS_SSH_KEY, no SSH toward the fleet
# — executing a change before merge with a credential is exactly what #191
# forbids. test/ops-verify.bats statically asserts both CI job definitions
# hold no ops secret, and boucle_ci_ops_verify refuses to run if the secret
# leaked into its environment anyway (fail closed, never degrade).
#
# Three checks, whose combined exit code reaches the reviewer as a check
# suite (BOUCLE_MR_CHECKS) — a tool's verdict, never a model's:
#   1. ansible-lint over the repository;
#   2. ansible-playbook --syntax-check over every playbook;
#   3. Molecule converge + idempotence per role shipping a scenario, on a
#      container whose image matches the OS release the fleet snapshot
#      (#204, ops-snapshot.json) reports for each inventory group. A group
#      with no matching image is UNCERTAIN, never PASS.
#
# Verdict lines on stdout: `OPS-VERIFY: <check> PASS|FAIL|UNCERTAIN <detail>`.
# Any FAIL exits 1; UNCERTAIN alone exits 0 (the reviewer grades it).
#
# Non-secret configuration:
#   BOUCLE_OPS_DATA_GLOBS  comma-separated globs of data-only paths used by
#                          the MR classification (default:
#                          group_vars/**,host_vars/**,**/compose*.y*ml)

# ops-common.sh owns the inventory reader. lib/boucle-ci.sh sources every
# stage file anyway; this is for tests that source this file directly.
if ! declare -F ops_inventory_hosts > /dev/null 2>&1; then
  _ops_verify_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  # shellcheck source=ops-common.sh
  if [ -f "${_ops_verify_dir}/ops-common.sh" ]; then
    . "${_ops_verify_dir}/ops-common.sh"
  fi
  unset _ops_verify_dir
fi

# ── MR classification: data-only vs code (#192) ───────────────────────────────

ops_verify_data_globs() {
  printf '%s\n' "${BOUCLE_OPS_DATA_GLOBS:-group_vars/**,host_vars/**,**/compose*.y*ml}"
}

# ops_glob_match <path> <glob> — one path against one classification glob.
# `**` is normalized to `*` (a bash case `*` crosses `/`), and a leading
# `**/` also matches at the repository root (zero directories).
ops_glob_match() {
  local path="${1:?usage: ops_glob_match <path> <glob>}"
  local glob="${2:?usage: ops_glob_match <path> <glob>}"
  glob="${glob//\*\*/*}"
  # shellcheck disable=SC2254 # the glob match is the point
  case "${path}" in ${glob}) return 0 ;; esac
  case "${glob}" in
    \*/*)
      # shellcheck disable=SC2254 # the glob match is the point
      case "${path}" in ${glob#\*/}) return 0 ;; esac
      ;;
  esac
  return 1
}

# ops_path_is_data <path> — true when the path matches one of the data globs.
ops_path_is_data() {
  local path="${1:?usage: ops_path_is_data <path>}"
  local glob
  local -a globs
  IFS=',' read -r -a globs <<< "$(ops_verify_data_globs)"
  for glob in "${globs[@]}"; do
    [ -n "${glob}" ] || continue
    if ops_glob_match "${path}" "${glob}"; then
      return 0
    fi
  done
  return 1
}

# ops_mr_classify — reads the MR's touched paths on stdin (one per line) and
# prints `data` (EVERY path matches a data glob) or `code` (anything else).
# An empty list classifies `code`: fail closed toward the stricter review —
# the empty-MR guard normally catches it first.
ops_mr_classify() {
  local path any=0
  while IFS= read -r path; do
    [ -n "${path}" ] || continue
    any=1
    if ! ops_path_is_data "${path}"; then
      printf 'code\n'
      return 0
    fi
  done
  if [ "${any}" -eq 1 ]; then
    printf 'data\n'
  else
    printf 'code\n'
  fi
}

# boucle_ops_classify_mr <mr_iid> — computes the data/code class of an MR
# from its touched paths, labels it `ops:data` or `ops:code` (replacing the
# other, keeping everything else), and exports BOUCLE_OPS_MR_CLASS for the
# reviewer prompt (bin/jc injects it as an established fact). The class is
# deterministic — computed by this stage, never by a model; the label write
# is fail-open (a label API hiccup must never block a review), the export
# never is.
boucle_ops_classify_mr() {
  local mr_iid="${1:?usage: boucle_ops_classify_mr <mr_iid>}"
  local paths class
  paths="$(forge_mr_changed_paths "${mr_iid}" 2> /dev/null || true)"
  class="$(printf '%s\n' "${paths}" | ops_mr_classify)"
  export BOUCLE_OPS_MR_CLASS="${class}"
  echo "[boucle] ops: MR ${mr_iid} classified ops:${class} ($(printf '%s\n' "${paths}" | grep -c '[^[:space:]]' || true) touched path(s))"
  local current cleaned labels
  current="$(forge_mr_labels_get "${mr_iid}" 2> /dev/null || true)"
  cleaned="$(printf '%s' "${current}" | tr ',' '\n' \
    | grep -v -e '^ops:data$' -e '^ops:code$' -e '^$' \
    | paste -sd, - || true)"
  if [ -n "${cleaned}" ]; then
    labels="${cleaned},ops:${class}"
  else
    labels="ops:${class}"
  fi
  # Label idempotence (operating principle 5): skip the PUT when the label
  # set is unchanged — a no-op write pollutes the label-event history.
  local sorted_current sorted_new
  sorted_current="$(printf '%s' "${current}" | tr ',' '\n' | sort | paste -sd, - || true)"
  sorted_new="$(printf '%s' "${labels}" | tr ',' '\n' | sort | paste -sd, - || true)"
  if [ "${sorted_current}" != "${sorted_new}" ]; then
    forge_mr_labels_set "${mr_iid}" "${labels}" || true
  fi
}

# ── Fleet-snapshot → container image mapping ──────────────────────────────────

# ops_verify_image_for_os <os-pretty-name> — the container image matching the
# OS release a host reports (ops-snapshot.json `.os`, from PRETTY_NAME).
# Prints nothing when no image maps: the caller reports UNCERTAIN, never PASS.
ops_verify_image_for_os() {
  local os="${1:?usage: ops_verify_image_for_os <os>}"
  local v=""
  case "${os}" in
    Ubuntu\ *)
      v="$(printf '%s' "${os}" | grep -oE '[0-9][0-9]\.[0-9][0-9]' | head -n 1 || true)"
      [ -n "${v}" ] && printf 'ubuntu:%s\n' "${v}"
      ;;
    Debian\ *)
      v="$(printf '%s' "${os}" | grep -oE '[0-9]+' | head -n 1 || true)"
      [ -n "${v}" ] && printf 'debian:%s\n' "${v}"
      ;;
  esac
  return 0
}

# ops_verify_group_image <group> <snapshot.json> — the ONE container image the
# fleet snapshot justifies for an inventory group: every host of the group
# reports an OS release mapping to the SAME image. Prints nothing when the
# snapshot is missing, a host is unknown to it, an OS maps to no image, or
# two hosts map to different images — the caller reports UNCERTAIN, never
# PASS (#192).
ops_verify_group_image() {
  local group="${1:?usage: ops_verify_group_image <group> <snapshot.json>}"
  local snapshot="${2:?usage: ops_verify_group_image <group> <snapshot.json>}"
  [ -f "${snapshot}" ] || return 0
  local host os image result=""
  while IFS= read -r host; do
    [ -n "${host}" ] || continue
    os="$(jq -r --arg h "${host}" '[.[] | select(.host == $h)] | first | .os // empty' "${snapshot}" 2> /dev/null || true)"
    [ -n "${os}" ] || return 0
    image="$(ops_verify_image_for_os "${os}")"
    [ -n "${image}" ] || return 0
    if [ -z "${result}" ]; then
      result="${image}"
    elif [ "${result}" != "${image}" ]; then
      return 0
    fi
  done < <(ops_inventory_hosts "${group}")
  if [ -n "${result}" ]; then
    printf '%s\n' "${result}"
  fi
  return 0
}

# ops_verify_playbooks — tracked YAML files whose top level is a play list
# (a `hosts:` entry), one path per line. Role internals never match: their
# task files carry no `hosts:` and roles/ is excluded outright.
ops_verify_playbooks() {
  local f
  git ls-files '*.yml' '*.yaml' 2> /dev/null \
    | while IFS= read -r f; do
      case "${f}" in roles/*) continue ;; esac
      if grep -qE '^[[:space:]]*-?[[:space:]]*hosts:' "${f}" 2> /dev/null; then
        printf '%s\n' "${f}"
      fi
    done
  return 0
}

# ── Stage entry point ─────────────────────────────────────────────────────────

boucle_ci_ops_verify() {
  echo "=== boucle ops-verify: credential-free ops MR verification (#192) ==="

  # Belt: the job rules exclude non-ops consumers; refuse a stray manual run.
  if [ "${BOUCLE_PROFILE:-}" != "ops" ]; then
    echo "[boucle] ops-verify: BOUCLE_PROFILE is not 'ops' — nothing to verify."
    return 0
  fi

  # Fail closed on the credential boundary: this job must NEVER hold the ops
  # secret. An attached environment is a CI configuration bug worth stopping
  # the pipeline for, never working around (#191).
  if [ -n "${BOUCLE_OPS_SSH_KEY:-}" ]; then
    echo "OPS-VERIFY: credential FAIL BOUCLE_OPS_SSH_KEY is present in a credential-free job — remove the environment from the ops-verify job definition (#192)."
    return 1
  fi

  local fail=0 tool
  for tool in ansible-lint ansible-playbook; do
    if ! command -v "${tool}" > /dev/null 2>&1; then
      echo "OPS-VERIFY: toolchain FAIL ${tool} is not installed on this runner — install ansible + ansible-lint (and molecule when a role ships a scenario)."
      fail=1
    fi
  done
  if [ "${fail}" -eq 1 ]; then
    return 1
  fi

  # 1. ansible-lint over the repository.
  if ansible-lint; then
    echo "OPS-VERIFY: ansible-lint PASS"
  else
    echo "OPS-VERIFY: ansible-lint FAIL see the lint log above"
    fail=1
  fi

  # 2. Syntax-check every playbook.
  local playbook
  while IFS= read -r playbook; do
    [ -n "${playbook}" ] || continue
    if ansible-playbook --syntax-check "${playbook}" > /dev/null; then
      echo "OPS-VERIFY: syntax-check PASS ${playbook}"
    else
      echo "OPS-VERIFY: syntax-check FAIL ${playbook}"
      fail=1
    fi
  done < <(ops_verify_playbooks)

  # 3. Molecule converge + idempotence per role scenario, on the images the
  # fleet snapshot (#204) justifies. One image per inventory group; a group
  # that maps to none is UNCERTAIN, never PASS (#192).
  local snapshot="${BOUCLE_WORKSPACE:-.}/ops-snapshot.json"
  local group image role_dir candidate seen
  local -a roles=() images=()
  for role_dir in roles/*/; do
    [ -d "${role_dir}molecule" ] || continue
    roles+=("${role_dir%/}")
  done
  for group in production staging; do
    # An absent or empty group is a legitimate state, not an UNCERTAIN.
    [ -n "$(ops_inventory_hosts "${group}" 2> /dev/null || true)" ] || continue
    image="$(ops_verify_group_image "${group}" "${snapshot}")"
    if [ -z "${image}" ]; then
      echo "OPS-VERIFY: molecule@${group} UNCERTAIN no container image matches the fleet snapshot for this group (missing snapshot, unknown OS release, or mixed releases) — never a PASS"
      continue
    fi
    seen=0
    for candidate in "${images[@]}"; do
      [ "${candidate}" = "${image}" ] && seen=1
    done
    [ "${seen}" -eq 0 ] && images+=("${image}")
  done
  if [ "${#roles[@]}" -eq 0 ]; then
    echo "OPS-VERIFY: molecule PASS no role ships a Molecule scenario (nothing to converge)"
  elif [ "${#images[@]}" -gt 0 ]; then
    if ! command -v molecule > /dev/null 2>&1; then
      echo "OPS-VERIFY: molecule FAIL molecule is not installed on this runner"
      fail=1
    else
      for image in "${images[@]}"; do
        for role_dir in "${roles[@]}"; do
          if (cd "${role_dir}" && MOLECULE_IMAGE="${image}" molecule converge \
            && MOLECULE_IMAGE="${image}" molecule idempotence); then
            echo "OPS-VERIFY: molecule PASS role=${role_dir} image=${image} (converge + idempotence)"
          else
            echo "OPS-VERIFY: molecule FAIL role=${role_dir} image=${image} — the failing or non-idempotent task is named in the Molecule log above"
            fail=1
          fi
        done
      done
    fi
  fi

  return "${fail}"
}
