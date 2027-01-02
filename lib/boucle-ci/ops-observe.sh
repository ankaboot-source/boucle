#!/usr/bin/env bash
# shellcheck shell=bash
# lib/boucle-ci/ops-observe.sh — ops-observe stage: agent-free fleet collector
# (#204). Runs over SSH with the observe identity against the default-branch
# inventory, never invokes bin/jc, and holds the host credential only for the
# duration of the job.
#
# Contract (see LOOP.md §"Fleet snapshot: ops-observe (#204)"):
#   bin/boucle-ci ops-observe [--e2e] [--group <g>]…
#     --group defaults to `production` and `staging` (repeatable).
#     --e2e collects, then runs every `ops_smoke` check of the production
#           hosts; exit 0 = PASS, anything else = FAIL.
#
# Read-only by construction: the probe prints `KEY=VALUE` lines and runs ONE
# privileged command — the exact `sudo -n docker ps --format {{json .}}`
# vector allowed by the observe user's sudoers rule. Nothing on any host is
# written, restarted or installed.
#
# Inputs (set by the CI job):
#   BOUCLE_OPS_SSH_KEY     private key of the observe identity (environment
#                          `ops-observe`; NEVER exposed to an agent job)
#   BOUCLE_OPS_TARGET      `observe` (the job sets it; any other value refuses)
#   BOUCLE_ISSUE           optional — when set, one collapsed snapshot note is
#                          posted/updated on the issue
#   BOUCLE_ROLE            `e2e` — hand the collector result to the shared
#                          command-mode e2e verdict path
#   BOUCLE_DEFAULT_BRANCH  inventory and known_hosts are read from this branch
#   BOUCLE_OPS_INVENTORY / BOUCLE_OPS_KNOWN_HOSTS / BOUCLE_OPS_OBSERVE_USER
#   BOUCLE_OPS_SSH_TIMEOUT (see lib/boucle-ci/ops-common.sh)
#
# Outputs:
#   $BOUCLE_WORKSPACE/ops-snapshot.json — array of per-host facts
#   $BOUCLE_WORKSPACE/ops-snapshot.md   — collapsed Markdown (also the note)
#   `fleet: ok=N unreachable=N failed=N` on --e2e

# The probe MUST stay identical to ops_docker_ps_cmd in ops-common.sh (the
# sudoers rule is per argument vector). Asserted before every run.
OPS_OBSERVE_DOCKER_PS_CMD='docker ps --format {{json .}}'

# ops-readiness.sh owns the human-facing readiness note (contract §5). Source
# it defensively so a directly-sourced stage file (tests) still finds it; in
# lib/boucle-ci.sh every stage file is sourced anyway.
if ! declare -F ops_readiness_note_body > /dev/null 2>&1; then
  _ops_observe_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  # shellcheck source=ops-readiness.sh
  if [ -f "${_ops_observe_dir}/ops-readiness.sh" ]; then
    . "${_ops_observe_dir}/ops-readiness.sh"
  fi
  unset _ops_observe_dir
fi

# Trap handler (defined before it is armed — shell-safety rule). It must keep
# ops_key_load's guarantee: the materialised private key is ALWAYS wiped, and
# the private temporary directory holding the default-branch inventory and
# the probe goes with it.
ops_observe_cleanup() {
  ops_key_wipe
  if [ -n "${OPS_OBSERVE_TMP:-}" ]; then
    rm -rf "${OPS_OBSERVE_TMP}"
  fi
  OPS_OBSERVE_TMP=""
}

# ops_observe_probe — POSIX sh probe carried by the collector and fed to
# `ssh ... sh -s`. It prints `KEY=VALUE` lines only; each value is a single
# line and bounded. The one sudo call is the observe identity's only allowed
# command. `container=` carries the raw `docker ps --format {{json .}}` object
# (JSON escaping stays docker's responsibility).
ops_observe_probe() {
  cat << 'PROBE'
set -u
# Pending and security updates, read with no privilege at all (the observe
# identity has no package-management right). Two sources, in order of
# precision:
#   1. apt-check (update-notifier): prints "<pending>;<security>" and is
#      executable by any user. It is what Ubuntu's own motd reads.
#   2. the world-readable file apt-check maintains, whose wording differs
#      between releases ("<n> packages can be updated." / "<n> updates can be
#      applied immediately." and, when stated, "<n> of these updates are
#      security updates." or "<n> updates are security updates.").
# An unstated count stays `-` (unknown), never 0: a host whose exposure could
# not be read MUST NOT look healthy. The ESM line ("additional security
# updates ... with ESM Apps") is not read: it counts packages Ubuntu Pro
# would install, not pending security updates of the installed system.
ua=/var/lib/update-notifier/updates-available
apt_check=/usr/lib/update-notifier/apt-check
pending_updates=-
security_updates=-
if [ -x "$apt_check" ]; then
  ac_out=$("$apt_check" 2>/dev/null | tr '\0' ';' | tr -d ' \n')
  case "$ac_out" in
    [0-9]*\;[0-9]*)
      pending_updates=${ac_out%%;*}
      security_updates=${ac_out#*;}
      ;;
  esac
fi
if [ "$pending_updates" = "-" ] && [ -r "$ua" ]; then
  pending_updates=$(sed -n -e 's/^\([0-9][0-9]*\) packages can be updated.*/\1/p' -e 's/^\([0-9][0-9]*\) updates can be applied immediately.*/\1/p' "$ua" 2>/dev/null | head -n 1)
  [ -n "$pending_updates" ] || pending_updates=-
fi
if [ "$security_updates" = "-" ] && [ -r "$ua" ]; then
  security_updates=$(sed -n -e 's/^\([0-9][0-9]*\) of these updates are security updates.*/\1/p' -e 's/^\([0-9][0-9]*\) updates are security updates.*/\1/p' "$ua" 2>/dev/null | head -n 1)
  [ -n "$security_updates" ] || security_updates=-
fi
printf 'pending_updates=%s\n' "$pending_updates"
printf 'security_updates=%s\n' "$security_updates"

os=unknown
if [ -r /etc/os-release ]; then
  os=$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | head -n 1 | tr -d '"')
  [ -n "$os" ] || os=unknown
fi
printf 'os=%s\n' "$(printf '%s' "$os" | tr '\n\r|' '  /' | cut -c 1-200)"

kernel=$(uname -r 2>/dev/null || printf 'unknown')
printf 'kernel=%s\n' "$(printf '%s' "$kernel" | tr '\n\r|' '  /' | cut -c 1-120)"

if [ -e /var/run/reboot-required ] || [ -e /run/reboot-required ]; then
  printf 'reboot_required=yes\n'
else
  printf 'reboot_required=no\n'
fi

if command -v systemctl >/dev/null 2>&1; then
  systemctl --failed --no-legend --plain 2>/dev/null | awk 'NF {print $1}' | head -n 20 |
    while IFS= read -r unit; do
      printf 'failed_unit=%s\n' "$unit"
    done
fi

# Age of the reboot-required marker (#475): the gate decides on the marker's
# AGE, not its mere existence. No marker => no line (the gate reads an absent
# reboot_since as "no pending reboot"); an unreadable marker stays empty.
reboot_marker=
for m in /var/run/reboot-required /run/reboot-required; do
  if [ -e "$m" ]; then reboot_marker=$m; break; fi
done
if [ -n "$reboot_marker" ]; then
  reboot_since=$(stat -c %Y "$reboot_marker" 2> /dev/null || stat -f %m "$reboot_marker" 2> /dev/null || printf '')
  case "$reboot_since" in
    '' | *[!0-9]*) reboot_since= ;;
  esac
  printf 'reboot_since=%s\n' "$reboot_since"
fi

# Baseline posture facts (#475), read with no privilege at all — the observe
# identity has no right to change anything, and posture is advisory. Every
# fact stays `unknown` when it cannot be read: unknown is a fact about the
# probe, never about the host, and the advisories stay silent on it.
posture_unattended=unknown
if [ -x /usr/bin/apt-get ] || [ -x /usr/bin/dpkg ]; then
  # apt family: unattended-upgrades is configured in 20auto-upgrades.
  if grep -Eq '^[[:space:]]*APT::Periodic::Unattended-Upgrade[[:space:]]+"1"' /etc/apt/apt.conf.d/20auto-upgrades 2> /dev/null; then
    posture_unattended=yes
  else
    posture_unattended=no
  fi
fi
printf 'posture_unattended_updates=%s\n' "$posture_unattended"

posture_firewall=unknown
fw_seen=no
if command -v systemctl >/dev/null 2>&1; then
  for fw in ufw firewalld nftables iptables; do
    fw_state=$(systemctl is-active "$fw" 2> /dev/null || printf 'unknown')
    case "$fw_state" in
      active) posture_firewall=yes; fw_seen=yes; break ;;
      unknown) : ;;
      *) fw_seen=yes ;;
    esac
  done
fi
if [ "$fw_seen" = no ]; then
  posture_firewall=unknown
fi
printf 'posture_firewall=%s\n' "$posture_firewall"

# sshd posture: the FIRST uncommented match wins, and sshd reads the drop-in
# directory (sshd_config.d) BEFORE sshd_config, so scan the drop-ins first.
# A keyword with no uncommented match anywhere stays unknown — sshd's own
# default applies, and boucle never guesses a default it did not read.
ssh_first_value() {
  kw=$1
  for f in /etc/ssh/sshd_config.d/*.conf /etc/ssh/sshd_config; do
    [ -r "$f" ] || continue
    val=$(sed -n -e "s/^[[:space:]]*${kw}[[:space:]]\{1,\}\(.*\)$/\1/p" "$f" 2> /dev/null | head -n 1)
    if [ -n "$val" ]; then
      printf '%s\n' "$val"
      return 0
    fi
  done
  return 0
}
posture_root=$(ssh_first_value PermitRootLogin)
posture_pass=$(ssh_first_value PasswordAuthentication)
case "$posture_root" in
  '' ) posture_root=unknown ;;
esac
case "$posture_pass" in
  '' ) posture_pass=unknown ;;
esac
printf 'posture_permit_root_login=%s\n' "$posture_root"
printf 'posture_password_auth=%s\n' "$posture_pass"

containers_out=
if containers_out=$(docker ps --format '{{json .}}' 2>/dev/null); then
  :
elif containers_out=$(sudo -n docker ps --format '{{json .}}' 2>/dev/null); then
  :
fi
if [ -n "$containers_out" ]; then
  printf '%s\n' "$containers_out" | head -n 100 |
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      printf 'container=%s\n' "$line"
    done
fi
PROBE
}

# ops_observe_usage — CLI help/usage error.
ops_observe_usage() {
  echo "Usage: boucle-ci ops-observe [--e2e] [--group <group>]..." >&2
  echo "  --e2e           collect, then run the production hosts' ops_smoke checks" >&2
  echo "  --group <g>     inventory group to collect (repeatable; default: production staging)" >&2
}

# ops_observe_prepare_inventory — point the inventory readers at the DEFAULT
# branch. When the workspace HEAD is that branch's commit, the checkout is
# trustworthy; otherwise materialise `git show origin/<default>:<path>` into a
# private temporary directory. Nothing that names a host is ever read from a
# pull-request branch.
ops_observe_prepare_inventory() {
  local ws="$1"
  local default_branch="${BOUCLE_DEFAULT_BRANCH:-main}"
  local ref="origin/${default_branch}"
  local inv_path kh_path inv_rel kh_rel head_sha ref_sha

  OPS_OBSERVE_REFUSAL=""
  if [ ! -d "${ws}/.git" ]; then
    OPS_OBSERVE_REFUSAL="checkout"
    echo "[boucle] ops-observe: ${ws} is not a git checkout — the inventory MUST come from the default branch; refusing." >&2
    return 1
  fi
  if ! head_sha=$(git -C "${ws}" rev-parse --verify HEAD 2> /dev/null); then
    OPS_OBSERVE_REFUSAL="checkout"
    echo "[boucle] ops-observe: cannot resolve HEAD in ${ws}; refusing." >&2
    return 1
  fi
  if ! ref_sha=$(git -C "${ws}" rev-parse --verify "${ref}" 2> /dev/null); then
    OPS_OBSERVE_REFUSAL="inventory"
    echo "[boucle] ops-observe: ${ref} is not available — fetch the default branch (and its remote-tracking ref) before collecting; refusing." >&2
    return 1
  fi

  inv_path="$(ops_inventory_path)"
  kh_path="$(ops_known_hosts_path)"
  case "${inv_path}" in
    "${ws}") inv_rel="" ;;
    "${ws}"/*) inv_rel="${inv_path#"${ws}"/}" ;;
    /*) inv_rel="" ;;
    *) inv_rel="${inv_path}" ;;
  esac
  case "${kh_path}" in
    "${ws}") kh_rel="" ;;
    "${ws}"/*) kh_rel="${kh_path#"${ws}"/}" ;;
    /*) kh_rel="" ;;
    *) kh_rel="${kh_path}" ;;
  esac

  if [ "${head_sha}" = "${ref_sha}" ]; then
    case "${inv_path}" in
      /*) ;;
      *) inv_path="${ws}/${inv_path}" ;;
    esac
    case "${kh_path}" in
      /*) ;;
      *) kh_path="${ws}/${kh_path}" ;;
    esac
    if [ ! -f "${inv_path}" ]; then
      OPS_OBSERVE_REFUSAL="inventory"
      echo "[boucle] ops-observe: inventory not found: ${inv_path}; refusing." >&2
      return 1
    fi
    if [ ! -f "${kh_path}" ]; then
      OPS_OBSERVE_REFUSAL="known_hosts"
      echo "[boucle] ops-observe: pinned host keys not found: ${kh_path}; refusing." >&2
      return 1
    fi
    export BOUCLE_OPS_INVENTORY="${inv_path}"
    export BOUCLE_OPS_KNOWN_HOSTS="${kh_path}"
    return 0
  fi

  # A pull-request (or any non-default) checkout: never trust its inventory.
  if [ -z "${inv_rel}" ] || [ -z "${kh_rel}" ]; then
    OPS_OBSERVE_REFUSAL="inventory"
    echo "[boucle] ops-observe: the inventory and known_hosts paths MUST be relative to the repository root when HEAD is not ${ref}; refusing." >&2
    return 1
  fi
  if ! git -C "${ws}" show "${ref}:${inv_rel}" > "${OPS_OBSERVE_TMP}/inventory.yml" 2> /dev/null; then
    OPS_OBSERVE_REFUSAL="inventory"
    echo "[boucle] ops-observe: inventory ${inv_rel} not found on ${ref}; refusing." >&2
    return 1
  fi
  if ! git -C "${ws}" show "${ref}:${kh_rel}" > "${OPS_OBSERVE_TMP}/known_hosts" 2> /dev/null; then
    OPS_OBSERVE_REFUSAL="known_hosts"
    echo "[boucle] ops-observe: pinned host keys ${kh_rel} not found on ${ref}; refusing." >&2
    return 1
  fi
  chmod 600 "${OPS_OBSERVE_TMP}/inventory.yml" "${OPS_OBSERVE_TMP}/known_hosts"
  export BOUCLE_OPS_INVENTORY="${OPS_OBSERVE_TMP}/inventory.yml"
  export BOUCLE_OPS_KNOWN_HOSTS="${OPS_OBSERVE_TMP}/known_hosts"
}

# ops_observe_classify_unreachable <ssh stderr> — classify an UNREACHABLE host
# by cause (contract §5): auth (the key was refused), network (timeout,
# connection refused, name resolution, route) or unknown. It never weakens a
# check: it only decides which human guidance the readiness note carries.
ops_observe_classify_unreachable() {
  local stderr_text="${1:-}"
  local lowered
  lowered="$(printf '%s' "${stderr_text}" | tr '[:upper:]' '[:lower:]')"
  case "${lowered}" in
    *"permission denied"* | *"too many authentication failures"* | *"authentication failed"*)
      echo "auth"
      ;;
    *"connection timed out"* | *"operation timed out"* | *"connection refused"* | \
      *"no route to host"* | *"network is unreachable"* | *"could not resolve hostname"* | \
      *"temporary failure in name resolution"* | *"name or service not known"* | \
      *"connection reset"* | *"connection closed"* | *"kex_exchange_identification"*)
      echo "network"
      ;;
    *)
      echo "unknown"
      ;;
  esac
}

# ops_observe_refuse <condition> — a job-level refusal BEFORE any SSH call
# (empty environment secret, missing inventory, missing/empty known_hosts).
# Names the condition loudly and, when an issue is in context, posts/updates
# the readiness note with the exact remediation.
ops_observe_refuse() {
  local condition="${1:?usage: ops_observe_refuse <condition>}"
  local body_file
  case "${condition}" in
    secret) echo "[boucle] ops-observe: BOUCLE_OPS_SSH_KEY is empty — the ops-observe environment secret did not attach." >&2 ;;
    inventory) echo "[boucle] ops-observe: the ops inventory is missing or empty on the default branch." >&2 ;;
    known_hosts) echo "[boucle] ops-observe: the pinned host keys (ops/known_hosts) are missing or empty." >&2 ;;
    *) echo "[boucle] ops-observe: the ops checkout or configuration is unreadable." >&2 ;;
  esac
  echo "[boucle] ops-observe: refusing before any SSH connection — condition: ${condition}." >&2
  if [ -n "${BOUCLE_ISSUE:-}" ] && [ -n "${OPS_OBSERVE_TMP:-}" ] && declare -F ops_readiness_note_body > /dev/null 2>&1; then
    body_file="${OPS_OBSERVE_TMP}/readiness.md"
    ops_readiness_note_body "" "${condition}" > "${body_file}" || true
    ops_readiness_post_note "${BOUCLE_ISSUE}" "${body_file}" 1 || true
  fi
  return 1
}

# ops_observe_post_readiness <json_file> <create 1|0> — snapshot-path readiness
# note (never the e2e's; the e2e fails on its exit code). create=0 lets an
# existing note be rewritten to the all-clear line, never a new all-clear note.
ops_observe_post_readiness() {
  local json_file="${1:?usage: ops_observe_post_readiness <json_file> <create>}"
  local create="${2:-1}"
  local body_file
  [ -n "${BOUCLE_ISSUE:-}" ] || return 0
  [ -n "${OPS_OBSERVE_TMP:-}" ] || return 0
  if ! declare -F ops_readiness_note_body > /dev/null 2>&1; then
    return 0
  fi
  body_file="${OPS_OBSERVE_TMP}/readiness.md"
  ops_readiness_note_body "${json_file}" "" > "${body_file}"
  # Posture advisories (#475) justify CREATING the note even when every host
  # is reachable: real advisories under an all-clear reachability line are
  # still worth posting once. The all-clear line alone is never created
  # (create stays 0 for it).
  if [ "${create}" -eq 0 ] \
    && grep -q '^## Baseline posture advisories$' "${body_file}" 2> /dev/null; then
    create=1
  fi
  ops_readiness_post_note "${BOUCLE_ISSUE}" "${body_file}" "${create}" || true
}

# ops_observe_json_host — one JSON object. Null facts for a host that was never
# fully observed; `fingerprint` is set only for a host-key mismatch.
ops_observe_json_host() {
  local host="$1" group="$2" status="$3" cause="$4" fingerprint="$5"
  local os="$6" kernel="$7" pending="$8" security="$9" reboot="${10}"
  local failed_json="${11}" containers_json="${12}" observed_at="${13}"
  local reboot_since="${14:-}" posture_json="${15:-}"
  [ -n "${posture_json}" ] || posture_json='{}'

  if [ "${status}" = "OK" ]; then
    jq -c -n \
      --arg host "${host}" --arg group "${group}" --arg status "${status}" --arg cause "${cause}" \
      --arg os "${os}" --arg kernel "${kernel}" \
      --arg pending_updates "${pending}" --arg security_updates "${security}" \
      --arg reboot_required "${reboot}" \
      --arg reboot_since "${reboot_since}" \
      --argjson failed_units "${failed_json}" --argjson containers "${containers_json}" \
      --argjson posture "${posture_json}" \
      --arg observed_at "${observed_at}" --arg fingerprint "${fingerprint}" \
      '{host: $host, group: $group, status: $status, cause: $cause, os: $os, kernel: $kernel,
        pending_updates: $pending_updates, security_updates: $security_updates,
        reboot_required: $reboot_required,
        reboot_since: (if $reboot_since == "" then null else ($reboot_since | tonumber? // null) end),
        posture: $posture,
        failed_units: $failed_units,
        containers: $containers, fingerprint: $fingerprint,
        observed_at: $observed_at, collector_version: "1"}'
  else
    jq -c -n \
      --arg host "${host}" --arg group "${group}" --arg status "${status}" --arg cause "${cause}" \
      --arg observed_at "${observed_at}" --arg fingerprint "${fingerprint}" \
      '{host: $host, group: $group, status: $status, cause: $cause, os: null, kernel: null,
        pending_updates: null, security_updates: null, reboot_required: null,
        reboot_since: null, posture: {},
        failed_units: [], containers: [], fingerprint: $fingerprint,
        observed_at: $observed_at, collector_version: "1"}'
  fi
}

# ops_observe_collect_host <host> <group> — ONE SSH session per host: the probe
# on stdin. Prints one JSON object on stdout; human diagnostics go to stderr.
# A host-key mismatch stops that host immediately (nothing else runs there).
ops_observe_collect_host() {
  local host="$1" group="$2"
  local user ssh_opts observed_at rc stderr_text
  local status="OK" cause="" fingerprint="" os="" kernel="" pending="-" security="-"
  local reboot="unknown" reboot_since="" failed_json='[]' containers_json='[]'
  # Baseline posture facts (#475), all read without privilege; absent stays
  # unknown and the readiness section stays silent about it.
  local p_unattended="unknown" p_firewall="unknown" p_root="unknown" p_password="unknown"
  local posture_json='{}'
  local out_file="${OPS_OBSERVE_TMP}/probe.out" err_file="${OPS_OBSERVE_TMP}/probe.err"
  local probe_line
  local failed_units=() container_lines=()

  user="$(ops_ssh_user "${host}" "${BOUCLE_OPS_OBSERVE_USER:-boucle-observe}")"
  ssh_opts="$(ops_ssh_opts -i "${OPS_KEY_FILE}")"
  observed_at="$(date -u +%Y-%m-%dT%H:%M:%SZ 2> /dev/null || echo unknown)"

  # A non-zero SSH status is DATA here (UNREACHABLE, host-key mismatch), not a
  # crash: under the caller's `set -e` (bin/boucle-ci) a bare `ssh …; rc=$?`
  # would exit the job before the diagnostic is printed. `|| rc=$?` is the
  # errexit-neutral form; an UNREACHABLE host is then listed, never fatal.
  rc=0
  # shellcheck disable=SC2086 # ops_ssh_opts is a string of ssh options meant to word-split
  ssh ${ssh_opts} "${user}@${host}" sh -s < "${probe_file}" > "${out_file}" 2> "${err_file}" || rc=$?

  if [ "${rc}" -ne 0 ]; then
    stderr_text="$(head -c 2000 "${err_file}" 2> /dev/null || true)"
    if [ -n "${stderr_text}" ] && ops_ssh_is_host_key_failure "${stderr_text}"; then
      status="HOST_KEY_MISMATCH"
      cause="host-key"
      fingerprint="$(ops_host_fingerprint "${host}" 2> /dev/null || true)"
      echo "[boucle] ops: HOST KEY MISMATCH host=${host} pinned=$(ops_known_hosts_path) presented=${fingerprint:-unknown} — refusing (fail closed)." >&2
    else
      status="UNREACHABLE"
      cause="$(ops_observe_classify_unreachable "${stderr_text}")"
      echo "[boucle] ops: UNREACHABLE host=${host} cause=${cause} rc=${rc}: $(printf '%s' "${stderr_text}" | head -n 1 | cut -c 1-200)" >&2
    fi
  else
    while IFS= read -r probe_line; do
      case "${probe_line}" in
        os=*) os="${probe_line#os=}" ;;
        kernel=*) kernel="${probe_line#kernel=}" ;;
        pending_updates=*) pending="${probe_line#pending_updates=}" ;;
        security_updates=*) security="${probe_line#security_updates=}" ;;
        reboot_required=*) reboot="${probe_line#reboot_required=}" ;;
        reboot_since=*) reboot_since="${probe_line#reboot_since=}" ;;
        posture_unattended_updates=*) p_unattended="${probe_line#posture_unattended_updates=}" ;;
        posture_firewall=*) p_firewall="${probe_line#posture_firewall=}" ;;
        posture_permit_root_login=*) p_root="${probe_line#posture_permit_root_login=}" ;;
        posture_password_auth=*) p_password="${probe_line#posture_password_auth=}" ;;
        failed_unit=*) failed_units+=("${probe_line#failed_unit=}") ;;
        container=*) container_lines+=("${probe_line#container=}") ;;
      esac
    done < <(head -c 262144 "${out_file}" 2> /dev/null || true)

    if [ "${#failed_units[@]}" -gt 0 ]; then
      printf '%s\n' "${failed_units[@]}" > "${OPS_OBSERVE_TMP}/failed"
      failed_json="$(jq -R -s -c 'split("\n") | map(select(length > 0))' < "${OPS_OBSERVE_TMP}/failed")"
    fi
    if [ "${#container_lines[@]}" -gt 0 ]; then
      printf '%s\n' "${container_lines[@]}" > "${OPS_OBSERVE_TMP}/containers"
      containers_json="$(jq -R -s -c '
        split("\n")
        | map(select(length > 0) | (fromjson? | select(type == "object")
            | {name: (.Names // ""), image: (.Image // ""), status: (.Status // "")}))
      ' < "${OPS_OBSERVE_TMP}/containers")" || containers_json='[]'
    fi
    [ -n "${os}" ] || os="unknown"
    [ -n "${kernel}" ] || kernel="unknown"
  fi

  posture_json="$(jq -c -n \
    --arg u "${p_unattended}" --arg f "${p_firewall}" \
    --arg r "${p_root}" --arg pw "${p_password}" \
    '{unattended_updates: $u, firewall: $f, permit_root_login: $r, password_auth: $pw}')"
  ops_observe_json_host "${host}" "${group}" "${status}" "${cause}" "${fingerprint}" \
    "${os}" "${kernel}" "${pending}" "${security}" "${reboot}" \
    "${failed_json}" "${containers_json}" "${observed_at}" \
    "${reboot_since}" "${posture_json}"
  rm -f "${out_file}" "${err_file}"
  return 0
}

# ops_observe_render_markdown <json_file> <out_file> — the collapsed Fleet
# snapshot. One table row per host; UNREACHABLE and HOST_KEY_MISMATCH stay
# visible (a mismatch row carries its fingerprint).
ops_observe_render_markdown() {
  local json_file="$1" out_file="$2"
  local total ok unreachable mismatch
  total="$(jq 'length' "${json_file}")"
  ok="$(jq '[.[] | select(.status == "OK")] | length' "${json_file}")"
  unreachable="$(jq '[.[] | select(.status == "UNREACHABLE")] | length' "${json_file}")"
  mismatch="$(jq '[.[] | select(.status == "HOST_KEY_MISMATCH")] | length' "${json_file}")"
  {
    printf '%s\n' '<!-- boucle:ops-snapshot v=1 -->'
    printf '%s\n\n' '## Fleet snapshot'
    printf '<details>\n'
    printf '<summary>Fleet snapshot — %s host(s): OK=%s UNREACHABLE=%s HOST_KEY_MISMATCH=%s</summary>\n\n' \
      "${total}" "${ok}" "${unreachable}" "${mismatch}"
    printf '| Host | Status | Cause | OS | Kernel | Pending updates | Security updates | Reboot | Failed units | Containers | Fingerprint |\n'
    printf '|---|---|---|---|---|---|---|---|---|---|---|\n'
    jq -r '
      .[]
      | [
          .host,
          .status,
          (if .cause == null or .cause == "" then "—" else .cause end),
          (if .os == null then "—" else .os end),
          (if .kernel == null then "—" else .kernel end),
          (if .pending_updates == null then "—" else .pending_updates end),
          (if .security_updates == null then "—" else .security_updates end),
          (if .reboot_required == null then "—" else .reboot_required end),
          (if (.failed_units | length) == 0 then "—"
           else (.failed_units | map(gsub("\\|"; "/")) | join(", ")) end),
          (if (.containers | length) == 0 then "—"
           else ([.containers[] | "\(.name | gsub("\\|"; "/")) (\(.image | gsub("\\|"; "/")))"]
                 | join("; ")) end),
          (if .fingerprint == "" then "—" else .fingerprint end)
        ]
      | map(tostring) | join(" | ")
    ' "${json_file}" | while IFS= read -r row; do
      printf '| %s |\n' "${row}"
    done
    printf '\n<em>Collected over SSH by the agent-free <code>ops-observe</code> job — read-only evidence; no agent holds a host credential.</em>\n'
    printf '</details>\n'
  } > "${out_file}"
}

# ops_observe_post_note <issue> <markdown_file> — ONE snapshot note per issue,
# updated in place (marker `<!-- boucle:ops-snapshot v=1 -->`). Best-effort: the
# artifact is the authoritative handover and a forge hiccup must not lose it.
ops_observe_post_note() {
  local issue="$1" md_file="$2"
  local note_id body
  if ! declare -F forge_issue_notes > /dev/null 2>&1; then
    echo "[boucle] ops-observe: forge layer unavailable — snapshot artifact only." >&2
    return 0
  fi
  body="$(cat "${md_file}")"
  note_id="$(forge_issue_notes "${issue}" 2> /dev/null \
    | jq -r '[.[] | select((.body // "") | contains("<!-- boucle:ops-snapshot"))] | first | .id // empty' 2> /dev/null || true)"
  if [ -n "${note_id}" ] && [ "${note_id}" != "null" ]; then
    if ! forge_issue_note_update "${issue}" "${note_id}" "${body}"; then
      echo "[boucle] ops-observe: WARN — could not update snapshot note ${note_id} on issue #${issue}." >&2
    fi
  else
    if ! forge_issue_note "${issue}" "${body}"; then
      echo "[boucle] ops-observe: WARN — could not post the snapshot note on issue #${issue}." >&2
    fi
  fi
}

# ops_observe_smoke_host <host> — run every inventory `ops_smoke` entry of a
# production host with the OBSERVE identity. The checks themselves are the
# shared ops_smoke_host (ops-common.sh, #193): the collector's e2e and the
# rollout's canary waves grade a host the same way, with their own identity.
ops_observe_smoke_host() {
  local host="$1"
  ops_smoke_host "${host}" "${BOUCLE_OPS_OBSERVE_USER:-boucle-observe}" "${OPS_OBSERVE_TMP}"
}

# ops_observe_run_e2e <json_file> — collect-then-smoke verdict. Prints the
# per-check lines, one `fleet: ok=N unreachable=N failed=N` summary, and the
# host+fingerprint of every mismatch. Returns 0 only when no host is
# UNREACHABLE/HOST_KEY_MISMATCH and every smoke check passed.
ops_observe_run_e2e() {
  local json_file="$1"
  local host status fingerprint production_hosts
  local ok_count=0 unreachable_count=0 failed_count=0 smoke_failed=0
  local smoke_failed_file="${OPS_OBSERVE_TMP}/smoke-failed"
  : > "${smoke_failed_file}"

  # The e2e smokes only the production group, whatever groups were collected.
  if ! production_hosts="$(ops_inventory_hosts production)"; then
    echo "[boucle] ops e2e: cannot read the production group — failing." >&2
    return 1
  fi
  if [ -z "${production_hosts}" ]; then
    echo "[boucle] ops e2e: no production hosts in the inventory — failing." >&2
    return 1
  fi

  while IFS= read -r host; do
    [ -n "${host}" ] || continue
    status="$(jq -r --arg h "${host}" '.[] | select(.host == $h) | .status' "${json_file}")"
    case "${status}" in
      OK)
        if ! ops_observe_smoke_host "${host}"; then
          printf '%s\n' "${host}" >> "${smoke_failed_file}"
          smoke_failed=1
        fi
        ;;
      UNREACHABLE)
        while IFS= read -r check; do
          [ -n "${check}" ] || continue
          echo "smoke: ${host} FAIL: ${check} (host UNREACHABLE)"
        done < <(ops_inventory_hostvar "${host}" ops_smoke 2> /dev/null || true)
        ;;
      HOST_KEY_MISMATCH)
        # Nothing else may run on that host — including its smoke commands.
        echo "[boucle] ops: HOST KEY MISMATCH host=${host} fingerprint=$(jq -r --arg h "${host}" '.[] | select(.host == $h) | .fingerprint // "unknown"' "${json_file}")" >&2
        ;;
    esac
  done <<< "${production_hosts}"

  while IFS= read -r host; do
    [ -n "${host}" ] || continue
    status="$(jq -r --arg h "${host}" '.[] | select(.host == $h) | .status' "${json_file}")"
    case "${status}" in
      UNREACHABLE) unreachable_count=$((unreachable_count + 1)) ;;
      HOST_KEY_MISMATCH) failed_count=$((failed_count + 1)) ;;
      *)
        if grep -qxF "${host}" "${smoke_failed_file}" 2> /dev/null; then
          failed_count=$((failed_count + 1))
        else
          ok_count=$((ok_count + 1))
        fi
        ;;
    esac
  done < <(jq -r '.[].host' "${json_file}")

  echo "fleet: ok=${ok_count} unreachable=${unreachable_count} failed=${failed_count}"
  if [ "${smoke_failed}" -ne 0 ] || [ "${unreachable_count}" -ne 0 ] || [ "${failed_count}" -ne 0 ]; then
    return 1
  fi
  return 0
}

# ops_observe_emit_verdict <exit_code> <evidence_file> — in an e2e role run,
# hand the precomputed result to the shared command-mode e2e stage (verdict +
# label routing). The e2e stage consumes the exit code; it does not re-run the
# collector. The agent e2e job carries no key and skips its own command.
ops_observe_emit_verdict() {
  local rc="$1" evidence_file="$2"
  if [ -z "${BOUCLE_ISSUE:-}" ] || [ "${BOUCLE_ROLE:-}" != "e2e" ]; then
    return 0
  fi
  if [ -z "${BOUCLE_E2E_COMMAND:-}" ]; then
    echo "[boucle] ops e2e: BOUCLE_E2E_COMMAND is empty — no e2e verdict posted." >&2
    return 0
  fi
  if ! declare -F boucle_ci_e2e > /dev/null 2>&1; then
    echo "[boucle] ops e2e: the e2e stage is unavailable — no verdict posted." >&2
    return 0
  fi
  export BOUCLE_OPS_E2E_EXIT="${rc}"
  export BOUCLE_OPS_E2E_EVIDENCE_FILE="${evidence_file}"
  boucle_ci_e2e || true
}

# boucle_ci_ops_observe — the stage entry point.
boucle_ci_ops_observe() {
  local e2e=0
  local -a groups=()
  local ws
  local group hosts_out host
  local seen=" " jsonl snapshot_json snapshot_md
  local probe_file e2e_rc mismatch_count non_ok_count readiness_create
  local -a host_list=()

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --e2e)
        e2e=1
        shift
        ;;
      --group)
        if [ "$#" -lt 2 ]; then
          ops_observe_usage
          return 2
        fi
        groups+=("$2")
        shift 2
        ;;
      --group=*)
        groups+=("${1#--group=}")
        shift
        ;;
      -h | --help)
        ops_observe_usage
        return 0
        ;;
      *)
        echo "[boucle] ops-observe: unknown argument: $1" >&2
        ops_observe_usage
        return 2
        ;;
    esac
  done
  if [ "${#groups[@]}" -eq 0 ]; then
    groups=(production staging)
  fi

  if [ -n "${BOUCLE_OPS_TARGET:-}" ] && [ "${BOUCLE_OPS_TARGET}" != "observe" ]; then
    echo "[boucle] ops-observe: refuses BOUCLE_OPS_TARGET=${BOUCLE_OPS_TARGET} (expected observe)." >&2
    return 1
  fi

  # The probe is only valid if the shared helper still prints the exact vector
  # the observe user's sudoers rule allows.
  if [ "$(ops_docker_ps_cmd)" != "${OPS_OBSERVE_DOCKER_PS_CMD}" ]; then
    echo "[boucle] ops-observe: ops_docker_ps_cmd changed without updating the probe — refusing (the sudoers rule is per argument vector)." >&2
    return 1
  fi

  ws="${BOUCLE_WORKSPACE:-$(pwd)}"
  export BOUCLE_WORKSPACE="${ws}"

  OPS_OBSERVE_TMP="$(mktemp -d)" || return 1
  chmod 700 "${OPS_OBSERVE_TMP}" || {
    rm -rf "${OPS_OBSERVE_TMP}"
    OPS_OBSERVE_TMP=""
    return 1
  }
  OPS_KEY_DIR=""
  OPS_KEY_FILE=""

  if ! ops_observe_prepare_inventory "${ws}"; then
    ops_observe_refuse "${OPS_OBSERVE_REFUSAL:-inventory}" || true
    ops_observe_cleanup
    return 1
  fi
  # Job-level conditions, all checked BEFORE any SSH connection: the inventory
  # and the pinned host keys must exist and be non-empty, then the environment
  # secret. Each refusal names its condition (contract §5).
  if [ ! -s "$(ops_inventory_path)" ]; then
    ops_observe_refuse "inventory" || true
    ops_observe_cleanup
    return 1
  fi
  if [ ! -s "$(ops_known_hosts_path)" ]; then
    ops_observe_refuse "known_hosts" || true
    ops_observe_cleanup
    return 1
  fi
  if [ -z "${BOUCLE_OPS_SSH_KEY:-}" ]; then
    ops_observe_refuse "secret" || true
    ops_observe_cleanup
    return 1
  fi
  if ! ops_key_load; then
    ops_observe_refuse "secret" || true
    ops_observe_cleanup
    return 1
  fi
  # Re-arm the trap AFTER ops_key_load (which arms its own EXIT trap): this
  # handler keeps the key wipe AND removes the private temporary directory.
  # Defined above, before the trap line (shell-safety rule).
  trap 'ops_observe_cleanup' EXIT

  probe_file="${OPS_OBSERVE_TMP}/probe.sh"
  ops_observe_probe > "${probe_file}"
  chmod 600 "${probe_file}"

  jsonl="${OPS_OBSERVE_TMP}/hosts.jsonl"
  : > "${jsonl}"
  for group in "${groups[@]}"; do
    if ! hosts_out="$(ops_inventory_hosts "${group}")"; then
      echo "[boucle] ops-observe: cannot read group '${group}' — refusing." >&2
      return 1
    fi
    while IFS= read -r host; do
      [ -n "${host}" ] || continue
      case "${seen}" in
        *" ${host} "*) continue ;;
      esac
      seen="${seen}${host} "
      host_list+=("${host}")
      ops_observe_collect_host "${host}" "${group}" >> "${jsonl}"
    done <<< "${hosts_out}"
  done

  snapshot_json="${ws}/ops-snapshot.json"
  snapshot_md="${ws}/ops-snapshot.md"
  jq -s '.' "${jsonl}" > "${snapshot_json}.tmp" || {
    echo "[boucle] ops-observe: cannot assemble the snapshot JSON — refusing." >&2
    return 1
  }
  mv "${snapshot_json}.tmp" "${snapshot_json}"
  ops_observe_render_markdown "${snapshot_json}" "${snapshot_md}.tmp"
  mv "${snapshot_md}.tmp" "${snapshot_md}"
  echo "ops-snapshot: ${#host_list[@]} host(s) → ${snapshot_json} (${snapshot_md})"

  if [ -n "${BOUCLE_ISSUE:-}" ]; then
    ops_observe_post_note "${BOUCLE_ISSUE}" "${snapshot_md}"
  fi

  # Snapshot mode: an unreachable host is a fact, not a job failure. A
  # host-key mismatch is a fail-closed security event.
  mismatch_count="$(jq '[.[] | select(.status == "HOST_KEY_MISMATCH")] | length' "${snapshot_json}")"
  if [ "${mismatch_count}" -gt 0 ]; then
    e2e_rc=1
  else
    e2e_rc=0
  fi

  # Readiness guidance is the SNAPSHOT path's concern (triage); the e2e's
  # concern is its exit code. Update an existing note to the all-clear line
  # when every host is OK, but never create an all-clear note out of nothing.
  if [ "${e2e}" -eq 0 ]; then
    non_ok_count="$(jq '[.[] | select(.status != "OK")] | length' "${snapshot_json}")"
    readiness_create=0
    if [ "${non_ok_count}" -gt 0 ]; then
      readiness_create=1
    fi
    ops_observe_post_readiness "${snapshot_json}" "${readiness_create}"
    # Patch-status gate (#475): the snapshot facts are DECIDED here — findings
    # publish to the unlabelled report issue (marker boucle:ops-posture v=1).
    # WARN-only: the gate never changes the observe exit code; the sweep's
    # verdict stays its own.
    if declare -F ops_posture_gate > /dev/null 2>&1; then
      ops_posture_gate "${snapshot_json}" || true
    fi
  fi

  if [ "${e2e}" -eq 1 ]; then
    if ops_observe_run_e2e "${snapshot_json}"; then
      echo "ops e2e: PASS"
    else
      echo "ops e2e: FAIL" >&2
      e2e_rc=1
    fi
    ops_observe_emit_verdict "${e2e_rc}" "${snapshot_md}"
  fi

  return "${e2e_rc}"
}
