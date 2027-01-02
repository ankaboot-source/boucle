#!/usr/bin/env bash
# shellcheck shell=bash
# lib/boucle-ci/ops-readiness.sh — human-facing readiness guidance of the ops
# lane (#204, contract §5). When the fleet cannot be managed, boucle tells the
# human IN THE ISSUE exactly what is missing and the exact command that fixes
# it. It NEVER suggests weakening a safety rule (no "disable
# StrictHostKeyChecking", no root key, no password auth).
#
# The note is ONE per issue, updated in place:
#   marker `<!-- boucle:ops-readiness v=1 -->`
#   title  `## Before boucle can manage this fleet`
# It lists ONLY the missing items, and is rewritten to the single
# "Prerequisites met for every inventory host on <date>" line once every host
# observes OK. It is never created when there is nothing to report and no
# earlier note exists.
#
# Consumers of this file: lib/boucle-ci/ops-observe.sh (snapshot path and
# job-level refusals). It holds no credential and runs no command.

# ops_readiness_observe_pubkey_line — the complete `authorized_keys` line of
# the observe identity (contract §3 options + type + key + comment).
# `BOUCLE_OPS_OBSERVE_PUBKEY` is written by bin/setup --profile ops as ordinary
# public CI/CD material; when it is unset, derive the public key from the
# materialised private key (no new secret).
ops_readiness_observe_pubkey_line() {
  local user="${BOUCLE_OPS_OBSERVE_USER:-boucle-observe}"
  local runner_ip="${BOUCLE_OPS_RUNNER_IP:-<BOUCLE_OPS_RUNNER_IP>}"
  local line="${BOUCLE_OPS_OBSERVE_PUBKEY:-}"
  local derived=""

  if [ -n "${line}" ]; then
    printf '%s\n' "${line}"
    return 0
  fi
  if [ -n "${OPS_KEY_FILE:-}" ] && [ -f "${OPS_KEY_FILE}" ] && command -v ssh-keygen > /dev/null 2>&1; then
    derived="$(ssh-keygen -y -f "${OPS_KEY_FILE}" 2> /dev/null || true)"
  fi
  printf 'from="%s",no-agent-forwarding,no-port-forwarding,no-X11-forwarding %s %s\n' \
    "${runner_ip}" "${derived:-<BOUCLE_OPS_OBSERVE_PUBKEY value>}" "${user}"
}

# ops_readiness_apply_pubkey_line — the complete `authorized_keys` line of the
# apply identity. Empty when `BOUCLE_OPS_APPLY_PUBKEY` is unset: the note then
# points at bin/setup, which prints the exact line.
ops_readiness_apply_pubkey_line() {
  printf '%s\n' "${BOUCLE_OPS_APPLY_PUBKEY:-}"
}

# ops_readiness_met_line — the all-clear sentence (single line, dated UTC).
ops_readiness_met_line() {
  printf 'Prerequisites met for every inventory host on %s.\n' "$(date -u +%Y-%m-%d)"
}

# ops_readiness_has_missing <json_file> — true when any host is non-OK.
ops_readiness_has_missing() {
  local json_file="${1:?usage: ops_readiness_has_missing <json_file>}"
  [ -f "${json_file}" ] || return 1
  jq -e '[.[] | select(.status != "OK")] | length > 0' "${json_file}" > /dev/null 2>&1
}

# _ops_readiness_observe_item <host> — the exact observe-identity block.
_ops_readiness_observe_item() {
  local host="$1"
  local user="${BOUCLE_OPS_OBSERVE_USER:-boucle-observe}"
  local line
  line="$(ops_readiness_observe_pubkey_line)"
  cat << EOF
### Observe identity not accepted on \`${host}\`

The SSH key of the observe identity was refused (\`Permission denied\`). Install
the account, its public key and its ONE allowed sudo rule on \`${host}\`:

\`\`\`sh
sudo useradd --create-home --shell /bin/bash ${user}   # only if the account does not exist yet
sudo install -d -m 700 -o ${user} -g ${user} /home/${user}/.ssh
echo '${line}' | sudo tee -a /home/${user}/.ssh/authorized_keys
sudo chown ${user}:${user} /home/${user}/.ssh/authorized_keys && sudo chmod 600 /home/${user}/.ssh/authorized_keys
echo '${user} ALL=(root) NOPASSWD: /usr/bin/docker ps --format {{json .}}' | sudo tee /etc/sudoers.d/${user}
sudo chmod 440 /etc/sudoers.d/${user}
\`\`\`

EOF
}

# _ops_readiness_network_item <host> — firewall / liveness guidance.
_ops_readiness_network_item() {
  local host="$1"
  local runner_ip="${BOUCLE_OPS_RUNNER_IP:-<BOUCLE_OPS_RUNNER_IP>}"
  cat << EOF
### SSH unreachable from the runner to \`${host}\`

Open TCP port 22 from \`${runner_ip}\` (the runner's stable egress IP) to
\`${host}:22\` in the firewall / security group, and confirm the host is up
(console or out-of-band check). Then re-run the collector.

EOF
}

# _ops_readiness_hostkey_item <host> <fingerprint> — re-pin, never weaken.
_ops_readiness_hostkey_item() {
  local host="$1" fingerprint="$2"
  cat << EOF
### Host key mismatch on \`${host}\`

The host presented \`${fingerprint:-unknown}\` instead of the key pinned in
\`ops/known_hosts\`. Confirm on the host's console that it was reinstalled or
that its SSH host keys were rotated. If neither happened, treat it as a
compromise: rotate the host credentials before re-pinning. Never disable
\`StrictHostKeyChecking\`. Once confirmed, review the new fingerprint and
re-pin:

\`\`\`sh
bin/setup --profile ops --ops-accept-fingerprints
\`\`\`

EOF
}

# _ops_readiness_unknown_item <host> — an unclassified SSH failure.
_ops_readiness_unknown_item() {
  local host="$1"
  cat << EOF
### Unknown SSH failure on \`${host}\`

The collector could not classify the failure. Check the host's SSH service and
the runner's network path to \`${host}:22\`, then re-run the collector.

EOF
}

# _ops_readiness_condition_item <condition> — a job-level refusal that happened
# BEFORE any SSH connection (contract §5).
_ops_readiness_condition_item() {
  local condition="$1"
  case "${condition}" in
    secret)
      cat << 'EOF'
### The observe SSH key is not available to the job

The `ops-observe` environment secret `BOUCLE_OPS_SSH_KEY` is missing or empty,
so the collector refused before contacting any host. Run the ops setup, which
generates/reuses the observe key and stores it as an environment-scoped secret
for the `ops-observe` environment:

```sh
bin/setup --profile ops
```

EOF
      ;;
    inventory)
      cat << 'EOF'
### The fleet inventory is missing from the default branch

The collector refuses to guess a host list: nothing that names a host may come
from a pull-request branch. Create and commit the inventory through the ops
setup (it also creates `ops/known_hosts`):

```sh
bin/setup --profile ops
# then commit ops/inventory.yml (and ops/known_hosts) to the default branch
```

EOF
      ;;
    known_hosts)
      cat << 'EOF'
### The pinned host keys are missing or empty

SSH host-key pinning is mandatory — the collector never falls back to an
unpinned or weakened check. Re-run the ops setup, which scans the inventory
hosts with `ssh-keyscan`, shows the fingerprints for confirmation and writes
`ops/known_hosts`:

```sh
bin/setup --profile ops
# commit ops/known_hosts to the default branch
```

EOF
      ;;
    *)
      cat << 'EOF'
### The ops job could not read its configuration

Run the ops setup (it provisions the inventory, the pinned host keys and the
environment-scoped observe key), then re-run the collector:

```sh
bin/setup --profile ops
```

EOF
      ;;
  esac
}

# _ops_readiness_apply_item — the apply identity, listed ONCE as a prerequisite
# of the next release. `BOUCLE_OPS_APPLY_PUBKEY` is optional: when unset, point
# at bin/setup, which prints the exact line and sudoers rule.
_ops_readiness_apply_item() {
  local user="${BOUCLE_OPS_APPLY_USER:-boucle-ops}"
  local line
  line="$(ops_readiness_apply_pubkey_line)"
  cat << EOF
### Apply identity — to confirm before the next release

The observe identity is read-only. The next \`ops-apply\` rollout needs the
separate \`${user}\` account, its public key and passwordless sudo. This item
stays "to confirm" until a successful apply is recorded for the fleet.

EOF
  if [ -n "${line}" ]; then
    cat << EOF
\`\`\`sh
sudo useradd --create-home --shell /bin/bash ${user}   # only if the account does not exist yet
sudo install -d -m 700 -o ${user} -g ${user} /home/${user}/.ssh
echo '${line}' | sudo tee -a /home/${user}/.ssh/authorized_keys
sudo chown ${user}:${user} /home/${user}/.ssh/authorized_keys && sudo chmod 600 /home/${user}/.ssh/authorized_keys
echo '${user} ALL=(ALL:ALL) NOPASSWD:ALL' | sudo tee /etc/sudoers.d/${user}
sudo chmod 440 /etc/sudoers.d/${user}
\`\`\`
EOF
  else
    cat << EOF
Run the ops setup to print the exact \`BOUCLE_OPS_APPLY_PUBKEY\` line and the
passwordless-sudo rule, then install them on \`${user}\`:

\`\`\`sh
bin/setup --profile ops
sudo useradd --create-home --shell /bin/bash ${user}
echo '${user} ALL=(ALL:ALL) NOPASSWD:ALL' | sudo tee /etc/sudoers.d/${user}
sudo chmod 440 /etc/sudoers.d/${user}
\`\`\`
EOF
  fi
  printf '\n'
}

# ops_readiness_note_body <json_file|""> <job_condition|""> — the complete note
# body on stdout. With no missing item it emits the dated all-clear line; the
# caller decides whether an all-clear may be CREATED (it never is — only an
# existing note is rewritten).
ops_readiness_note_body() {
  local json_file="${1:-}"
  local job_condition="${2:-}"
  local missing=0
  local host="" status="" cause="" fingerprint=""

  printf '%s\n' '<!-- boucle:ops-readiness v=1 -->'
  printf '%s\n\n' '## Before boucle can manage this fleet'

  if [ -n "${job_condition}" ]; then
    _ops_readiness_condition_item "${job_condition}"
    missing=1
  fi

  if [ -n "${json_file}" ] && [ -f "${json_file}" ]; then
    while IFS=$'\t' read -r host status cause fingerprint; do
      [ -n "${host}" ] || continue
      case "${status}" in
        HOST_KEY_MISMATCH)
          _ops_readiness_hostkey_item "${host}" "${fingerprint}"
          missing=1
          ;;
        UNREACHABLE)
          case "${cause}" in
            auth)
              _ops_readiness_observe_item "${host}"
              missing=1
              ;;
            network)
              _ops_readiness_network_item "${host}"
              missing=1
              ;;
            *)
              _ops_readiness_unknown_item "${host}"
              missing=1
              ;;
          esac
          ;;
      esac
    done < <(jq -r '
      .[]
      | select(.status != "OK")
      | [.host, .status, (.cause // ""), (.fingerprint // "")]
      | @tsv
    ' "${json_file}" 2> /dev/null || true)
  fi

  # Baseline posture advisories (#475): advisory ONLY, appended after the
  # blocking items and printed for an all-clear body too. Unknown posture
  # facts are silent; only explicit bad evidence (root login on, password
  # auth on, no firewall, no automatic updates) is named, with its
  # remediation command. Posture never counts toward `missing`.
  if declare -F ops_posture_readiness_section > /dev/null 2>&1; then
    ops_posture_readiness_section "${json_file}"
  fi

  if [ "${missing}" -eq 0 ]; then
    printf '%s\n' "$(ops_readiness_met_line)"
    return 0
  fi

  _ops_readiness_apply_item
}

# ops_readiness_post_note <issue> <body_file> <create 1|0> — one note per
# issue, updated in place (marker `<!-- boucle:ops-readiness v=1 -->`). With
# create=0 an absent note stays absent (nothing to report, no earlier note).
ops_readiness_post_note() {
  local issue="${1:?usage: ops_readiness_post_note <issue> <body_file> <create>}"
  local body_file="${2:?usage: ops_readiness_post_note <issue> <body_file> <create>}"
  local create="${3:-1}"
  local note_id body

  if ! declare -F forge_issue_notes > /dev/null 2>&1; then
    return 0
  fi
  body="$(cat "${body_file}" 2> /dev/null || true)"
  [ -n "${body}" ] || return 0
  note_id="$(forge_issue_notes "${issue}" 2> /dev/null \
    | jq -r '[.[] | select((.body // "") | contains("<!-- boucle:ops-readiness"))] | first | .id // empty' 2> /dev/null || true)"

  if [ -n "${note_id}" ] && [ "${note_id}" != "null" ]; then
    if ! forge_issue_note_update "${issue}" "${note_id}" "${body}"; then
      echo "[boucle] ops: WARN — could not update the readiness note ${note_id} on issue #${issue}." >&2
    fi
  elif [ "${create}" = "1" ]; then
    if ! forge_issue_note "${issue}" "${body}"; then
      echo "[boucle] ops: WARN — could not post the readiness note on issue #${issue}." >&2
    fi
  fi
}
