#!/usr/bin/env bash
# shellcheck shell=bash
# lib/boucle-ci/ops-common.sh — shared helpers of the agent-free ops lane
# (ops-observe collector, ops-apply job, ops e2e).
#
# Engine-owned: bin/update syncs it into consumers under .boucle/, so
# bin/check-boucle-sync keeps agents from editing it. An agent job never
# sources this file and never holds the credential it materialises (#191).
#
# Non-secret configuration (CI/CD variables or job env):
#   BOUCLE_OPS_INVENTORY        inventory path in the workspace
#                               (default: ops/inventory.yml)
#   BOUCLE_OPS_KNOWN_HOSTS      pinned host keys (default: ops/known_hosts)
#   BOUCLE_OPS_RUNS_ON          runner label of the credential-holding jobs
#   BOUCLE_OPS_RELEASE_ACTOR    GitHub login of the only account allowed to
#                               create release tags (GitHub only)
#   BOUCLE_OPS_RUNNER_IP        stable egress IP of that runner (authorized_keys from=)
#   BOUCLE_OPS_OBSERVE_USER      login of the observe identity (default: boucle-observe)
#   BOUCLE_OPS_APPLY_USER        login of the apply identity (default: boucle-ops)
#                               — an inventory ansible_user wins over both; the
#                               two identities are distinct system users because a
#                               sudoers rule cannot tell two keys of one user apart
#   BOUCLE_OPS_SSH_TIMEOUT      per-connection timeout, seconds (default: 10)
#   BOUCLE_RELEASE_TAG_PATTERN  glob of the tags that deploy (default: v*)
#
# Secret, environment-scoped, present ONLY in the ops-observe / ops-apply jobs:
#   BOUCLE_OPS_SSH_KEY          private key — one value per environment:
#                               ops-observe, ops-apply-staging, ops-apply-production
#
# The inventory is a plain Ansible YAML inventory (no boucle-owned format):
#   all:
#     children:
#       production:
#         hosts:
#           host1.example.org:
#             ansible_user: boucle-ops
#             ops_smoke: ["https://app.example.org/health", "systemctl is-active app"]
#       staging:
#         hosts: {}
# Declared host vars: ops_smoke (URL or command list), ops_tier, ops_wave.

# ── Configuration readers ─────────────────────────────────────────────────────

ops_inventory_path() {
  printf '%s\n' "${BOUCLE_OPS_INVENTORY:-ops/inventory.yml}"
}

ops_known_hosts_path() {
  printf '%s\n' "${BOUCLE_OPS_KNOWN_HOSTS:-ops/known_hosts}"
}

ops_release_tag_pattern() {
  printf '%s\n' "${BOUCLE_RELEASE_TAG_PATTERN:-v*}"
}

# ops_tag_matches <tag> <pattern> — glob match of one tag against one pattern.
ops_tag_matches() {
  local tag="${1:?usage: ops_tag_matches <tag> <pattern>}"
  local pattern="${2:?usage: ops_tag_matches <tag> <pattern>}"
  # shellcheck disable=SC2254 # the glob match is the point
  case "${tag}" in ${pattern}) return 0 ;; esac
  return 1
}

# The worker force-pushes boucle/<iid>/discarded-<sha> tags with the bot token;
# the release-tag protection MUST never cover them (#191).
ops_is_discarded_tag() {
  local tag="${1:?usage: ops_is_discarded_tag <tag>}"
  ops_tag_matches "${tag}" 'boucle/*/discarded-*'
}

# ops_is_release_tag <tag> — true only for a tag that deploys: it matches the
# release pattern AND is not a worker tag. A pattern that matched both is
# rejected by ops_release_pattern_is_safe, so the second test is the belt.
ops_is_release_tag() {
  local tag="${1:?usage: ops_is_release_tag <tag>}"
  ops_is_discarded_tag "${tag}" && return 1
  ops_tag_matches "${tag}" "$(ops_release_tag_pattern)"
}

# ops_release_pattern_is_safe <pattern> — exit 0 when the pattern is non-empty
# and matches no worker tag, so tag protection cannot block the worker.
# Samples: boucle/<iid>/discarded-<sha>, any iid, any sha.
ops_release_pattern_is_safe() {
  local pattern="${1:?usage: ops_release_pattern_is_safe <pattern>}"
  local sample
  [ -n "${pattern}" ] || return 1
  for sample in 'boucle/1/discarded-0' 'boucle/12/discarded-abc123' \
    'boucle/123456/discarded-0123456789abcdef' 'boucle/9999999/discarded-x'; do
    ops_tag_matches "${sample}" "${pattern}" && return 1
  done
  return 0
}

# ── Inventory (plain Ansible YAML, read from the default branch) ──────────────

# ops_inventory_query <hosts|hostvar|sshuser> <args...> — one python3 reader
# for the inventory (PyYAML). Exit codes: 0 ok, 2 inventory missing,
# 3 unparsable, 4 PyYAML unavailable, 5 group, host or var not found.
#   hosts   <group>            → sorted hostnames, one per line
#   hostvar <host> <var>       → value: a list one item per line, else one line
#   sshuser <host>             → ansible_user of the host, or nothing
ops_inventory_query() {
  local path
  path="$(ops_inventory_path)"
  [ -f "${path}" ] || {
    echo "[boucle] ops: inventory not found: ${path}" >&2
    return 2
  }
  python3 - "${path}" "$@" << 'PY'
import sys

path, mode = sys.argv[1], sys.argv[2]
try:
    import yaml
except ImportError:
    sys.stderr.write("python3 PyYAML is required to read the ops inventory\n")
    sys.exit(4)
try:
    with open(path, "r", encoding="utf-8") as handle:
        data = yaml.safe_load(handle) or {}
except Exception as exc:  # noqa: BLE001 - any parse failure is unparsable
    sys.stderr.write("inventory unparsable: %s\n" % exc)
    sys.exit(3)
if not isinstance(data, dict):
    sys.exit(3)


def hosts_of(group_node):
    hosts = group_node.get("hosts") if isinstance(group_node, dict) else None
    if not isinstance(hosts, dict):
        return {}
    return hosts


def find_group(tree, group):
    """Return the {hosts: {...}} mapping of a group in both YAML shapes."""
    if not isinstance(tree, dict):
        return {}
    children = tree.get("all", {}).get("children") if isinstance(tree.get("all"), dict) else None
    if isinstance(children, dict) and isinstance(children.get(group), dict):
        return hosts_of(children[group])
    if isinstance(tree.get(group), dict):
        return hosts_of(tree[group])
    return {}


def find_host(tree, host):
    for group in tree.get("all", {}).get("children", {}) if isinstance(tree.get("all"), dict) else {}:
        found = find_group(tree, group).get(host)
        if found is not None:
            return found
    for key, node in tree.items():
        if isinstance(node, dict) and isinstance(node.get("hosts"), dict) and host in node["hosts"]:
            return node["hosts"][host]
    return None


def dump(value):
    if isinstance(value, list):
        for item in value:
            print(item)
        return
    if value is None:
        return
    print(value)


if mode == "hosts":
    group = sys.argv[3]
    hosts = find_group(data, group)
    for name in sorted(hosts):
        print(name)
    sys.exit(0)
if mode == "hostvar":
    host, var = sys.argv[3], sys.argv[4]
    node = find_host(data, host)
    if node is None or not isinstance(node, dict) or var not in node:
        sys.exit(5)
    dump(node[var])
    sys.exit(0)
if mode == "sshuser":
    node = find_host(data, sys.argv[3])
    if isinstance(node, dict) and node.get("ansible_user"):
        print(node["ansible_user"])
    sys.exit(0)
sys.exit(5)
PY
}

# ops_inventory_hosts <group> — hostnames of an inventory group, one per line.
# An absent or empty group prints nothing and exits 0: "no staging hosts" is a
# legitimate state (the ops-apply push run is then a deliberate no-op).
ops_inventory_hosts() {
  local group="${1:?usage: ops_inventory_hosts <group>}"
  ops_inventory_query hosts "${group}"
}

# ops_inventory_hostvar <host> <var> [default] — value of a host var; a list is
# printed one item per line. Prints the default (or nothing) when unset.
ops_inventory_hostvar() {
  local host="${1:?usage: ops_inventory_hostvar <host> <var> [default]}"
  local var="${2:?usage: ops_inventory_hostvar <host> <var> [default]}"
  local default="${3:-}"
  local out
  if ! out="$(ops_inventory_query hostvar "${host}" "${var}")"; then
    printf '%s\n' "${default}"
    return 0
  fi
  printf '%s\n' "${out}"
}

# ops_ssh_user <host> <default-user> — login used on a host by one identity:
# the inventory ansible_user wins, else the given identity default
# (${BOUCLE_OPS_OBSERVE_USER:-boucle-observe} for the collector,
# ${BOUCLE_OPS_APPLY_USER:-boucle-ops} for the apply job).
ops_ssh_user() {
  local host="${1:?usage: ops_ssh_user <host> <default-user>}"
  local default_user="${2:?usage: ops_ssh_user <host> <default-user>}"
  local user
  user="$(ops_inventory_query sshuser "${host}" 2> /dev/null || true)"
  printf '%s\n' "${user:-${default_user}}"
}

# The ONE privileged command of the observe identity. Its sudoers line,
# printed by bin/setup --profile ops, is
#   <observe user> ALL=(root) NOPASSWD: /usr/bin/docker ps --format {{json .}}
# The collector runs that exact argument vector, never a variant, so the
# sudoers rule is neither broader nor stale.
ops_docker_ps_cmd() {
  printf '%s\n' 'docker ps --format {{json .}}'
}

# ── SSH identity and host-key pinning ──────────────────────────────────────────

# ops_ssh_opts [extra opts...] — strict SSH options: BatchMode, IdentitiesOnly,
# pinned known_hosts only (no system-wide file may satisfy or veto the pin).
# Printed as a string to expand unquoted: `ssh $(ops_ssh_opts) host cmd`.
ops_ssh_opts() {
  printf -- '-o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o UpdateHostKeys=no -o UserKnownHostsFile=%s -o GlobalKnownHostsFile=/dev/null -o ConnectTimeout=%s %s' \
    "$(ops_known_hosts_path)" "${BOUCLE_OPS_SSH_TIMEOUT:-10}" "$*"
}

# ops_key_wipe — removes the materialised private key. Defined before any trap
# that references it (shell-safety rule: handler and its callees first).
ops_key_wipe() {
  [ -n "${OPS_KEY_DIR:-}" ] && rm -rf "${OPS_KEY_DIR}"
  OPS_KEY_DIR=""
  OPS_KEY_FILE=""
}

# ops_key_load — writes the job's BOUCLE_OPS_SSH_KEY into a 0600 file under a
# private mktemp directory, sets OPS_KEY_FILE, and arms an EXIT trap that
# wipes it. Fails closed when the job ran without its environment secret
# (an empty key means the environment did not attach: refuse, never prompt).
ops_key_load() {
  if [ -z "${BOUCLE_OPS_SSH_KEY:-}" ]; then
    echo "[boucle] ops: BOUCLE_OPS_SSH_KEY is empty — the job did not receive its environment secret; refusing." >&2
    return 1
  fi
  local dir
  dir="$(mktemp -d)" || return 1
  chmod 700 "${dir}" || {
    rm -rf "${dir}"
    return 1
  }
  printf '%s\n' "${BOUCLE_OPS_SSH_KEY}" > "${dir}/key" || {
    rm -rf "${dir}"
    return 1
  }
  chmod 600 "${dir}/key" || {
    rm -rf "${dir}"
    return 1
  }
  OPS_KEY_DIR="${dir}"
  OPS_KEY_FILE="${dir}/key"
  # shellcheck disable=SC2064 # expand now: the variables are set at this point
  trap 'ops_key_wipe' EXIT
}

# ops_smoke_host <host> <default_user> <scratch_dir> — run every inventory
# `ops_smoke` entry of one host with the identity the caller holds. URL
# entries are probed from the runner; anything else runs over SSH. Returns 1
# on any failure. The caller decides whether the host is reachable first: an
# unreachable or mismatched host is never contacted again.
#
# Shared by the collector's e2e (observe identity) and the rollout's canary
# waves (apply identity, #193): one definition, so a smoke check means the
# same thing whichever job ran it.
ops_smoke_host() {
  local host="${1:?usage: ops_smoke_host <host> <default_user> <scratch_dir>}"
  local default_user="${2:?usage: ops_smoke_host <host> <default_user> <scratch_dir>}"
  local scratch="${3:?usage: ops_smoke_host <host> <default_user> <scratch_dir>}"
  local user ssh_opts check rc stderr_text
  local failed=0
  user="$(ops_ssh_user "${host}" "${default_user}")"
  ssh_opts="$(ops_ssh_opts -i "${OPS_KEY_FILE}")"
  while IFS= read -r check; do
    [ -n "${check}" ] || continue
    case "${check}" in
      http://* | https://*)
        if curl -fsS -m 10 -o /dev/null "${check}" > /dev/null 2>&1; then
          echo "smoke: ${host} PASS: ${check}"
        else
          echo "smoke: ${host} FAIL: ${check}"
          failed=1
        fi
        ;;
      *)
        rc=0
        # shellcheck disable=SC2086 # ops_ssh_opts is a string of ssh options meant to word-split
        # shellcheck disable=SC2029 # inventory command: it MUST reach the host unexpanded by the runner
        ssh ${ssh_opts} "${user}@${host}" "${check}" > /dev/null 2> "${scratch}/smoke.err" || rc=$?
        if [ "${rc}" -eq 0 ]; then
          echo "smoke: ${host} PASS: ${check}"
        else
          stderr_text="$(head -c 1000 "${scratch}/smoke.err" 2> /dev/null || true)"
          if [ -n "${stderr_text}" ] && ops_ssh_is_host_key_failure "${stderr_text}"; then
            echo "[boucle] ops: HOST KEY MISMATCH host=${host} presented=$(ops_host_fingerprint "${host}" 2> /dev/null || echo unknown) — refusing (fail closed)." >&2
          fi
          echo "smoke: ${host} FAIL: ${check}"
          failed=1
        fi
        ;;
    esac
  done < <(ops_inventory_hostvar "${host}" ops_smoke 2> /dev/null || true)
  return "${failed}"
}

# ops_host_fingerprint <host> — the ed25519 fingerprint a host presents NOW
# (ssh-keyscan), for the fail-closed message. Prints nothing when unreachable.
ops_host_fingerprint() {
  local host="${1:?usage: ops_host_fingerprint <host>}"
  ssh-keyscan -T 5 -t ed25519 "${host}" 2> /dev/null | ssh-keygen -E sha256 -lf - 2> /dev/null | awk '{print $2" "$4}'
}

# ops_host_key_mismatch <host> — exit 1 and print the fail-closed line naming
# the host and its current fingerprint. The caller stops: nothing else runs on
# that host, and nothing is applied anywhere.
ops_host_key_mismatch() {
  local host="${1:?usage: ops_host_key_mismatch <host>}"
  local fingerprint
  fingerprint="$(ops_host_fingerprint "${host}")"
  echo "[boucle] ops: HOST KEY MISMATCH host=${host} pinned=$(ops_known_hosts_path) presented=${fingerprint:-unknown} — refusing (fail closed)."
  return 1
}

# ops_ssh_is_host_key_failure <ssh stderr> — true when the SSH error is a host
# key problem (changed key, unknown host), as opposed to a network failure.
ops_ssh_is_host_key_failure() {
  local stderr_text="${1:?usage: ops_ssh_is_host_key_failure <text>}"
  case "${stderr_text}" in
    *"REMOTE HOST IDENTIFICATION HAS CHANGED"* | *"Host key verification failed"* | *"host key for"*"has changed"* | *"No ED25519 host key is known for"*)
      return 0
      ;;
  esac
  return 1
}
