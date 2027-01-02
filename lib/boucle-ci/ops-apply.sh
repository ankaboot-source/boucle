#!/usr/bin/env bash
# shellcheck shell=bash
# lib/boucle-ci/ops-apply.sh — ops-apply stage: agent-free playbook rollout
# (#205).
#
# Applies BOUCLE_OPS_PLAYBOOK at a release tag to the `production` inventory
# group, or on a push to the default branch to a non-empty `staging` group.
# Runs on the credential-holding runner (BOUCLE_OPS_RUNS_ON), never invokes
# bin/jc, never joins the loop's merge serialization, and holds the private
# key only for the duration of the process (ops_key_load / ops_key_wipe).
#
# Contract:
#   - BOUCLE_OPS_TARGET is `production` (tag) or `staging` (default branch);
#     any other value is refused.
#   - `production` re-checks the release-tag pattern and proves that HEAD is
#     the pushed tag's commit before contacting a host.
#   - BOUCLE_OPS_SERIAL=1 (default): one ansible-playbook process per host, in
#     the inventory reader's order, so the loop can stop at the first failure
#     and prove the untouched hosts were never contacted. BOUCLE_OPS_SERIAL=0:
#     one process for the whole group and the playbook's own `serial` applies.
#   - The first failing host stops the rollout. The failure issue names the
#     failing task and host, the hosts applied, the hosts left untouched and
#     the job URL. For an authentication failure it also carries the exact
#     apply-identity commands; for a host-key mismatch it names the presented
#     fingerprint and the re-pin instruction. The failure note is posted
#     BEFORE boucle:human: a note that cannot be posted leaves the issue
#     unlabelled (a retry, never a muted escalation).
#   - A staging group that is empty is a deliberate no-op: exit 0, no host
#     contacted, no key loaded.

# ops_apply_ref — the forge-agnostic name of the ref that triggered the job.
# A tag on both forges, else the branch (GitLab sets one of CI_COMMIT_TAG /
# CI_COMMIT_BRANCH; GitHub exposes GITHUB_REF and GITHUB_REF_NAME).
ops_apply_ref() {
  if [ -n "${CI_COMMIT_TAG:-}" ]; then
    printf '%s\n' "${CI_COMMIT_TAG}"
    return 0
  fi
  if [ -n "${CI_COMMIT_BRANCH:-}" ]; then
    printf '%s\n' "${CI_COMMIT_BRANCH}"
    return 0
  fi
  case "${GITHUB_REF:-}" in
    refs/tags/*)
      printf '%s\n' "${GITHUB_REF#refs/tags/}"
      return 0
      ;;
    refs/heads/*)
      printf '%s\n' "${GITHUB_REF#refs/heads/}"
      return 0
      ;;
  esac
  if [ -n "${GITHUB_REF_NAME:-}" ]; then
    printf '%s\n' "${GITHUB_REF_NAME}"
    return 0
  fi
  printf '%s\n' "${BOUCLE_DEFAULT_BRANCH:-}"
}

# ops_apply_is_tag — true when the job was triggered by a tag push.
ops_apply_is_tag() {
  [ -n "${CI_COMMIT_TAG:-}" ] && return 0
  [ "${GITHUB_REF_TYPE:-}" = "tag" ] && return 0
  case "${GITHUB_REF:-}" in
    refs/tags/*) return 0 ;;
  esac
  return 1
}

# ops_apply_sha — the pushed commit, when the forge exposes it.
ops_apply_sha() {
  printf '%s\n' "${CI_COMMIT_SHA:-${GITHUB_SHA:-}}"
}

# ops_apply_sha_or_head — the commit being applied: the forge-reported pushed
# commit when there is one, else HEAD. The plan gate (#193) matches a stored
# plan against it, so it MUST resolve to the same value ops-plan recorded.
ops_apply_sha_or_head() {
  local sha
  sha="$(ops_apply_sha)"
  if [ -z "${sha}" ]; then
    sha="$(git rev-parse HEAD 2> /dev/null || true)"
  fi
  printf '%s\n' "${sha}"
}

# ops_apply_join "<host>..." — comma-separated list for the issue body.
ops_apply_join_hosts() {
  local out="" host
  for host in "$@"; do
    out="${out:+${out}, }${host}"
  done
  printf '%s\n' "${out:-none}"
}

# ops_apply_failed_task <log> <host> — the nearest preceding TASK name of the
# first fatal line for that host, or `unknown`.
ops_apply_failed_task() {
  local log="${1:?usage: ops_apply_failed_task <log> <host>}"
  local host="${2:?usage: ops_apply_failed_task <log> <host>}"
  awk -v host="${host}" '
    /^TASK \[/ {
      task = $0
      sub(/^TASK \[/, "", task)
      sub(/\][[:space:]]*\**$/, "", task)
    }
    index($0, "fatal: [" host "]") { found = 1; exit }
    END {
      if (found && task != "") print task
      else print "unknown"
    }
  ' "${log}"
}

# ops_apply_failed_host <log> — the host of the first fatal line, or `unknown`.
ops_apply_failed_host() {
  local log="${1:?usage: ops_apply_failed_host <log>}"
  awk '
    match($0, /fatal: \[[^]]+\]/) {
      print substr($0, RSTART + 8, RLENGTH - 9)
      exit
    }
  ' "${log}"
}

# ops_apply_identity_guidance <host> — exact commands to make the apply
# identity accepted on one host, used when SSH said "Permission denied".
# The account is the inventory ansible_user when one is set, else
# BOUCLE_OPS_APPLY_USER. The public key is BOUCLE_OPS_APPLY_PUBKEY (written by
# bin/setup --profile ops); when it is absent, say how to obtain it rather
# than inventing one.
ops_apply_identity_guidance() {
  local host="${1:?usage: ops_apply_identity_guidance <host>}"
  local user pubkey key_command key_note
  user="$(ops_ssh_user "${host}" "${BOUCLE_OPS_APPLY_USER:-boucle-ops}")"
  pubkey="${BOUCLE_OPS_APPLY_PUBKEY:-}"
  if [ -n "${pubkey}" ]; then
    key_command="echo '${pubkey}' | sudo tee -a /home/${user}/.ssh/authorized_keys"
    key_note=""
  else
    key_command="echo '<BOUCLE_OPS_APPLY_PUBKEY value>' | sudo tee -a /home/${user}/.ssh/authorized_keys"
    key_note="\`BOUCLE_OPS_APPLY_PUBKEY\` is not set in this job. Run \`bin/setup --profile ops\` once; it prints the complete \`authorized_keys\` line to install for \`${user}\`."
  fi
  cat << EOF
## Fix: the apply identity is not accepted on \`${host}\`

The rollout stopped because the apply identity could not authenticate on **${host}** (SSH said "Permission denied"). Run these commands on that host:

\`\`\`bash
sudo useradd --create-home --shell /bin/bash ${user}   # only if the account does not exist yet
sudo install -d -m 700 -o ${user} -g ${user} /home/${user}/.ssh
${key_command}
sudo chown ${user}:${user} /home/${user}/.ssh/authorized_keys && sudo chmod 600 /home/${user}/.ssh/authorized_keys
echo '${user} ALL=(ALL:ALL) NOPASSWD:ALL' | sudo tee /etc/sudoers.d/${user} && sudo chmod 440 /etc/sudoers.d/${user}
\`\`\`

${key_note}

The rollout re-runs from the same release tag (production) or on the next default-branch push (staging). NEVER disable \`StrictHostKeyChecking\` or switch to a root key to get a rollout through.
EOF
}

# ops_apply_host_key_guidance <host> — name the presented fingerprint and the
# re-pin instruction. NEVER suggest a weaker check.
ops_apply_host_key_guidance() {
  local host="${1:?usage: ops_apply_host_key_guidance <host>}"
  local fingerprint
  fingerprint="$(ops_host_fingerprint "${host}" 2> /dev/null || true)"
  cat << EOF
## Fix: the pinned host key no longer matches \`${host}\`

The key the host presents does not match \`$(ops_known_hosts_path)\`.

Current fingerprint: \`${fingerprint:-unknown}\`

Confirm on the host's console that it was reinstalled or its keys were rotated. If neither happened, treat it as a compromise and do NOT accept the new key.

Re-pin only after reviewing the fingerprints:

\`\`\`bash
bin/setup --profile ops --ops-accept-fingerprints
\`\`\`

NEVER disable \`StrictHostKeyChecking\`, use \`/dev/null\` as the known-hosts file, or fall back to a root key.
EOF
}

# ops_apply_failure_body <host> <task> <target> <ref> <applied> <untouched> <log>
ops_apply_failure_body() {
  local host="${1:?usage: ops_apply_failure_body <host> <task> <target> <ref> <applied> <untouched> <log>}"
  local task="${2:?}"
  local target="${3:?}"
  local ref="${4:?}"
  local applied="${5:?}"
  local untouched="${6:?}"
  local log="${7:?}"
  local log_text guidance=""
  log_text="$(cat "${log}" 2> /dev/null || true)"
  if ops_ssh_is_host_key_failure "${log_text}"; then
    guidance="$(ops_apply_host_key_guidance "${host}")"
  elif printf '%s' "${log_text}" | grep -qi 'Permission denied'; then
    guidance="$(ops_apply_identity_guidance "${host}")"
  fi
  cat << EOF
## Rollout stopped

The \`${target}\` rollout of \`${ref}\` stopped on **${host}**.

| | |
|---|---|
| Failing task | \`${task}\` |
| Failing host | \`${host}\` |
| Hosts applied | ${applied} |
| Hosts left untouched | ${untouched} |

Job log: ${BOUCLE_JOB_URL:-unknown}
EOF
  if [ -n "${guidance}" ]; then
    printf '\n%s\n' "${guidance}"
  else
    printf '\nFix the playbook or the host, then re-run `ops-apply` (production: push a new release tag). This issue is labelled `boucle:human`; the loop never dispatches it.\n'
  fi
}

# ops_apply_escalate <host> <task> <target> <ref> <applied> <untouched> <log>
# Create the failure issue, post the note, THEN label boucle:human. The label
# is the terminal state: a create or note failure leaves the issue unlabelled
# so the next run retries instead of muting the signal.
ops_apply_escalate() {
  local host="${1:?usage: ops_apply_escalate <host> <task> <target> <ref> <applied> <untouched> <log>}"
  local task="${2:?}"
  local target="${3:?}"
  local ref="${4:?}"
  local applied="${5:?}"
  local untouched="${6:?}"
  local log="${7:?}"
  local title body iid
  title="ops: rollout stopped on ${host} (${target}, ${ref})"
  body="$(ops_apply_failure_body "${host}" "${task}" "${target}" "${ref}" "${applied}" "${untouched}" "${log}")"
  iid="$(forge_issue_create "${title}" "${body}" "" 2> /dev/null || true)"
  iid="$(printf '%s' "${iid}" | tr -d '[:space:]')"
  if [ -z "${iid}" ] || [ "${iid}" = "null" ]; then
    echo "[boucle] ops-apply: could not create the failure issue — NOT labelling boucle:human (fail closed; retry instead of muting)." >&2
    return 1
  fi
  if ! forge_issue_note "${iid}" "⚠️ Rollout stopped on \`${host}\` (${target}, \`${ref}\`). The failing task, the hosts applied and the hosts left untouched are in this issue's description. Hosts after \`${host}\` were not contacted."; then
    echo "[boucle] ops-apply: failure note could not be posted on #${iid} — NOT labelling boucle:human (fail closed; retry instead of muting)." >&2
    return 1
  fi
  if ! set_boucle_label "${iid}" "boucle:human" "boucle::status::human"; then
    echo "[boucle] ops-apply: could not label #${iid} boucle:human — the rollout is still stopped; retry." >&2
    return 1
  fi
  echo "[boucle] ops-apply: escalated as #${iid} (boucle:human)"
}

# ops_apply_host_wave <host> — the host's `ops_wave` inventory var, or 1.
# A non-numeric or absent value is wave 1: a typo must not quietly move a host
# to the end of the rollout, and one wave is the documented default.
ops_apply_host_wave() {
  local host="${1:?usage: ops_apply_host_wave <host>}"
  local wave
  wave="$(ops_inventory_hostvar "${host}" ops_wave "" 2> /dev/null || true)"
  case "${wave}" in
    '' | *[!0-9]*) printf '1\n' ;;
    *) printf '%s\n' "${wave}" ;;
  esac
}

# ops_apply_wave_order <host>... — the hosts re-ordered by wave, ascending,
# inventory order preserved inside a wave. Canary waves are a rollout ORDER,
# never a filter: every host of the group is still applied.
ops_apply_wave_order() {
  local host
  for host in "$@"; do
    printf '%s\t%s\n' "$(ops_apply_host_wave "${host}")" "${host}"
  done | sort -s -n -k1,1 | cut -f2
}

# ops_apply_smoke_body <host> <wave> <target> <ref> <applied> <untouched>
# The escalation body of a smoke failure: the host was CHANGED, so the note
# must say so — unlike a task failure, retrying is not the whole answer.
ops_apply_smoke_body() {
  local host="${1:?}" wave="${2:?}" target="${3:?}" ref="${4:?}"
  local applied="${5:?}" untouched="${6:?}"
  cat << EOF
## Rollout stopped — smoke checks failed after applying

The \`${target}\` rollout of \`${ref}\` applied **${host}** (wave ${wave}), then its \`ops_smoke\` checks failed. The rollout stopped there.

| | |
|---|---|
| Failing host | \`${host}\` (wave ${wave}) |
| Hosts changed | ${applied} |
| Hosts left untouched | ${untouched} |

**This host was changed.** The playbook ran to completion on it and only the post-apply checks failed, so rolling back is a decision for a human, not a retry: inspect \`${host}\` first.

The hosts listed as untouched were never contacted — no later wave started.

Job log: ${BOUCLE_JOB_URL:-unknown}
EOF
}

# ops_apply_escalate_smoke <host> <wave> <target> <ref> <applied> <untouched>
# [scratch_dir]
# Same note-before-label contract as ops_apply_escalate: a create or note
# failure leaves the issue unlabelled so the next run retries instead of
# muting the signal.
#
# When a scratch dir carries the host's pre-change digest record (#194), the
# escalation also posts the gated rollback offer: a note a human reacts 👍 on.
# The offer is posted AFTER the escalation note and BEFORE the label, and its
# failure is never fatal — an issue without an offer is still an escalation,
# while a rollback nobody asked for would be the opposite of this level.
ops_apply_escalate_smoke() {
  local host="${1:?usage: ops_apply_escalate_smoke <host> <wave> <target> <ref> <applied> <untouched> [scratch_dir]}"
  local wave="${2:?}"
  local target="${3:?}"
  local ref="${4:?}"
  local applied="${5:?}"
  local untouched="${6:?}"
  local scratch="${7:-}"
  local title body iid
  title="ops: smoke checks failed after applying ${host} (${target}, ${ref})"
  body="$(ops_apply_smoke_body "${host}" "${wave}" "${target}" "${ref}" "${applied}" "${untouched}")"
  iid="$(forge_issue_create "${title}" "${body}" "" 2> /dev/null || true)"
  iid="$(printf '%s' "${iid}" | tr -d '[:space:]')"
  if [ -z "${iid}" ] || [ "${iid}" = "null" ]; then
    echo "[boucle] ops-apply: could not create the smoke-failure issue — NOT labelling boucle:human (fail closed; retry instead of muting)." >&2
    return 1
  fi
  if ! forge_issue_note "${iid}" "⚠️ \`${host}\` (wave ${wave}) was CHANGED, then its \`ops_smoke\` checks failed. The rollout stopped: no host of a later wave was contacted."; then
    echo "[boucle] ops-apply: smoke-failure note could not be posted on #${iid} — NOT labelling boucle:human (fail closed; retry instead of muting)." >&2
    return 1
  fi
  if [ -n "${scratch}" ] && declare -F ops_rollback_offer_body > /dev/null 2>&1; then
    if ! forge_issue_note "${iid}" \
      "$(ops_rollback_offer_body "${host}" "${ref}" \
        "$(ops_digests_table "${scratch}/digests-${host}.tsv")" \
        "$(cat "${scratch}/digests-${host}.tsv" 2> /dev/null || true)")"; then
      echo "[boucle] ops-apply: WARN — the rollback offer could not be posted on #${iid}; the escalation stands and nothing is rolled back." >&2
    fi
  fi
  if ! set_boucle_label "${iid}" "boucle:human" "boucle::status::human"; then
    echo "[boucle] ops-apply: could not label #${iid} boucle:human — the rollout is still stopped; retry." >&2
    return 1
  fi
  echo "[boucle] ops-apply: escalated as #${iid} (boucle:human)"
}

# ops_apply_snapshot_body <host> <rc> <target> <ref> <applied> <untouched>
# The escalation body of a refused `critical` host: the host was NOT changed.
# <rc> is ops_snapshot_run's: 1 the command failed, 2 none was declared.
ops_apply_snapshot_body() {
  local host="${1:?}" rc="${2:?}" target="${3:?}" ref="${4:?}"
  local applied="${5:?}" untouched="${6:?}"
  local cause
  case "${rc}" in
    2) cause="declares no \`ops_snapshot_cmd\`" ;;
    *) cause="has an \`ops_snapshot_cmd\` that exited non-zero" ;;
  esac
  cat << EOF
## Rollout stopped — no snapshot on a critical host

The \`${target}\` rollout of \`${ref}\` stopped before touching **${host}**: the host is \`ops_tier: critical\` and ${cause}.

| | |
|---|---|
| Refused host | \`${host}\` (tier critical) |
| Hosts changed | ${applied} |
| Hosts left untouched | ${untouched} |

**${host} was NOT changed.** A critical host is exactly the one that must never be changed without a prepared way back, so the rollout refuses rather than proceeding blind.

Fix the snapshot path on that host — declare \`ops_snapshot_cmd\` in the inventory, or repair the command it already runs — then create a new release. Lowering the host's tier to get a rollout through is NOT the fix.

Job log: ${BOUCLE_JOB_URL:-unknown}
EOF
}

# ops_apply_escalate_snapshot <host> <rc> <target> <ref> <applied> <untouched>
# <scratch_dir> — same note-before-label contract as every ops escalation.
ops_apply_escalate_snapshot() {
  local host="${1:?usage: ops_apply_escalate_snapshot <host> <rc> <target> <ref> <applied> <untouched> <scratch_dir>}"
  local rc="${2:?}"
  local target="${3:?}"
  local ref="${4:?}"
  local applied="${5:?}"
  local untouched="${6:?}"
  local scratch="${7:-}"
  local title body iid err=""
  title="ops: no snapshot on critical host ${host} (${target}, ${ref})"
  body="$(ops_apply_snapshot_body "${host}" "${rc}" "${target}" "${ref}" "${applied}" "${untouched}")"
  if [ -n "${scratch}" ] && [ -s "${scratch}/snapshot.err" ]; then
    err="$(head -c 2000 "${scratch}/snapshot.err" 2> /dev/null || true)"
    body="$(printf '%s\n\n<details>\n<summary>ops_snapshot_cmd output</summary>\n\n```\n%s\n```\n\n</details>\n' "${body}" "${err}")"
  fi
  iid="$(forge_issue_create "${title}" "${body}" "" 2> /dev/null || true)"
  iid="$(printf '%s' "${iid}" | tr -d '[:space:]')"
  if [ -z "${iid}" ] || [ "${iid}" = "null" ]; then
    echo "[boucle] ops-apply: could not create the snapshot-failure issue — NOT labelling boucle:human (fail closed; retry instead of muting)." >&2
    return 1
  fi
  if ! forge_issue_note "${iid}" "⚠️ \`${host}\` is \`ops_tier: critical\` and has no usable snapshot. It was NOT changed, and the rollout stopped there."; then
    echo "[boucle] ops-apply: snapshot-failure note could not be posted on #${iid} — NOT labelling boucle:human (fail closed; retry instead of muting)." >&2
    return 1
  fi
  if ! set_boucle_label "${iid}" "boucle:human" "boucle::status::human"; then
    echo "[boucle] ops-apply: could not label #${iid} boucle:human — the rollout is still stopped; retry." >&2
    return 1
  fi
  echo "[boucle] ops-apply: escalated as #${iid} (boucle:human)"
}

# ops_apply_publish_report <ref> <target> <rows> <scratch_dir> — write the
# job artifact and, on production, post the rollout report on every issue the
# release ships. NEVER fails a rollout that already happened: a forge hiccup
# is a warning, the artifact stays the authoritative record.
ops_apply_publish_report() {
  local ref="${1:?usage: ops_apply_publish_report <ref> <target> <rows> <scratch_dir>}"
  local target="${2:?}" rows="${3:?}" dir="${4:?}"
  local body issues_file="${dir}/rollout-issues.txt"
  body="$(ops_rollout_report_body "${ref}" "${target}" "${rows}" "${dir}")" \
    || body="$(printf '%s\n' "<!-- boucle:ops-rollout v=1 -->" "## Rollout — \`${ref}\` on \`${target}\`" "" "_The report could not be rendered — see the job log._")"
  printf '%s\n' "${body}" > "${BOUCLE_OPS_REPORT_PATH:-ops-rollout.md}" 2> /dev/null \
    || echo "[boucle] ops-apply: WARN — could not write the rollout report artifact." >&2
  [ "${target}" = "production" ] || return 0
  # The issues a release ships are the ones its plan named.
  if [ ! -s "${dir}/stored-plan.json" ]; then
    echo "[boucle] ops-apply: no stored plan names this release's issues — the rollout report is the job artifact only." >&2
    return 0
  fi
  : > "${issues_file}"
  jq -r '.issues[]?' "${dir}/stored-plan.json" > "${issues_file}" 2> /dev/null || : > "${issues_file}"
  if [ ! -s "${issues_file}" ]; then
    echo "[boucle] ops-apply: this release names no issue — the rollout report is the job artifact only." >&2
    return 0
  fi
  ops_rollout_report_post "${issues_file}" "${body}"
  return 0
}

# ops_apply_run <inventory> <playbook> <serial> <target> — the rollout itself.
ops_apply_run() {
  local inventory="${1:?usage: ops_apply_run <inventory> <playbook> <serial> <target>}"
  local playbook="${2:?}"
  local serial="${3:?}"
  local target="${4:?}"
  local ref
  ref="$(ops_apply_ref)"
  local key_dir="${OPS_KEY_DIR:-}"
  local key_file="${OPS_KEY_FILE:-}"
  if [ -z "${key_dir}" ] || [ -z "${key_file}" ]; then
    echo "[boucle] ops-apply: the private key was not materialised (ops_key_load did not run) — refusing." >&2
    return 1
  fi
  local log="${key_dir}/ansible-playbook.log"
  local failed_host failed_task host_list
  local applied=() untouched=() host
  local -a hosts=()

  if ! host_list="$(ops_inventory_hosts "${target}")"; then
    echo "[boucle] ops-apply: could not read the '${target}' group from ${inventory} — refusing." >&2
    return 1
  fi
  while IFS= read -r host; do
    [ -n "${host}" ] && hosts+=("${host}")
  done <<< "${host_list}"
  if [ "${#hosts[@]}" -eq 0 ]; then
    echo "[boucle] ops-apply: ${target} group is empty in ${inventory} — refusing a rollout with no hosts." >&2
    return 1
  fi

  if [ "${serial}" = "0" ]; then
    # The safety net (#194) — tier approval, snapshot, digest record, canary
    # smoke — is made of per-host steps and lives in the serial loop below.
    # One process for the group has none of them, so a critical host cannot
    # be protected here: refuse, rather than apply it ungated.
    local _critical_host
    for _critical_host in ${hosts[@]+"${hosts[@]}"}; do
      if [ "$(ops_host_tier "${_critical_host}")" = "critical" ]; then
        echo "[boucle] ops-apply: REFUSED — '${_critical_host}' is ops_tier: critical and BOUCLE_OPS_SERIAL=0 applies the group in one process, where the per-host gates (approval, snapshot, digests) cannot run. Set BOUCLE_OPS_SERIAL=1 for a group that holds a critical host." >&2
        return 1
      fi
    done
    # One process for the group: the playbook's own serial decides the batch.
    # ANSIBLE_REMOTE_USER is the lowest-precedence fallback for hosts without
    # an inventory ansible_user; an inventory user still wins.
    export ANSIBLE_REMOTE_USER="${BOUCLE_OPS_APPLY_USER:-boucle-ops}"
    if ! ansible-playbook --limit "${target}" \
      --private-key "${key_file}" \
      --ssh-extra-args "$(ops_ssh_opts)" \
      -i "${inventory}" "${playbook}" > "${log}" 2>&1; then
      failed_host="$(ops_apply_failed_host "${log}")"
      failed_host="${failed_host:-unknown}"
      failed_task="$(ops_apply_failed_task "${log}" "${failed_host}")"
      cat "${log}" >&2
      ops_apply_escalate "${failed_host}" "${failed_task}" "${target}" "${ref}" \
        "unknown (single group run)" "unknown (single group run)" "${log}" || true
      return 1
    fi
    echo "applied=${#hosts[@]} hosts (${target})"
    return 0
  fi

  # Canary waves (#193): the rollout ORDER is the inventory's `ops_wave`,
  # ascending, inventory order preserved inside a wave. After each host its
  # `ops_smoke` checks run with the apply identity; the first failure stops
  # the rollout, so a later wave is never contacted.
  local -a ordered=()
  while IFS= read -r host; do
    [ -n "${host}" ] && ordered+=("${host}")
  done < <(ops_apply_wave_order "${hosts[@]}")
  hosts=("${ordered[@]}")

  local inventory_user wave tier snapshot_ref snapshot_rc
  # The rollout report (#194): one row per host, written at every outcome.
  local report="${key_dir}/rollout-rows.md"
  : > "${report}"
  local -a args skipped=()
  local i
  for ((i = 0; i < ${#hosts[@]}; i++)); do
    host="${hosts[i]}"
    wave="$(ops_apply_host_wave "${host}")"
    tier="$(ops_host_tier "${host}")"

    # Host tiers (#194): a `critical` host needs its own `ops-approve: <host>`
    # line in the release description, ON TOP of the release. Without it the
    # host is SKIPPED — the rollout continues on the others, and the skip is
    # named. Never applied silently, never a hidden stop.
    if [ "${target}" = "production" ] && ! ops_tier_is_approved "${host}" "${ref}"; then
      skipped+=("${host}")
      echo "skipped: ${host} (tier=critical, no 'ops-approve: ${host}' in the release description)"
      ops_rollout_row "${report}" "${host}" "${wave}" "critical" "—" \
        "SKIPPED: no 'ops-approve: ${host}' line in the release description"
      continue
    fi

    # Pre-apply snapshot (#194). On a `critical` host a failed OR MISSING
    # snapshot aborts that host: a critical host is exactly the one that must
    # never be changed without a prepared way back.
    snapshot_rc=0
    snapshot_ref="$(ops_snapshot_run "${host}" "${key_dir}")" || snapshot_rc=$?
    case "${snapshot_rc}:${tier}" in
      0:*)
        echo "snapshot: ${host} taken (${snapshot_ref})"
        ;;
      2:standard)
        snapshot_ref="no snapshot"
        echo "snapshot: ${host} — no ops_snapshot_cmd declared, proceeding (tier=standard)"
        ;;
      *:critical)
        untouched=("${hosts[@]:$((i + 1))}")
        ops_rollout_row "${report}" "${host}" "${wave}" "${tier}" "${snapshot_ref}" "REFUSED: critical host with no usable snapshot — not changed"
        ops_apply_publish_report "${ref}" "${target}" "${report}" "${key_dir}"
        ops_apply_escalate_snapshot "${host}" "${snapshot_rc}" "${target}" "${ref}" \
          "$(ops_apply_join_hosts "${applied[@]+"${applied[@]}"}")" \
          "$(ops_apply_join_hosts "${untouched[@]+"${untouched[@]}"}")" \
          "${key_dir}" || true
        return 1
        ;;
      *)
        snapshot_ref="snapshot FAILED"
        echo "snapshot: ${host} — ops_snapshot_cmd failed, proceeding (tier=standard)" >&2
        ;;
    esac

    # Image digests (#194), recorded BEFORE the change so a rollback is a
    # re-pin and not a guess. Best-effort by contract.
    ops_digests_record "${host}" "${key_dir}" > "${key_dir}/digests-${host}.tsv" 2> /dev/null || true

    inventory_user="$(ops_inventory_hostvar "${host}" ansible_user "")"
    args=(--limit "${host}" --forks 1)
    if [ -z "${inventory_user}" ]; then
      args+=(-u "${BOUCLE_OPS_APPLY_USER:-boucle-ops}")
    fi
    args+=(--private-key "${key_file}"
      --ssh-extra-args "$(ops_ssh_opts)"
      -i "${inventory}" "${playbook}")
    if ! ansible-playbook "${args[@]}" > "${log}" 2>&1; then
      failed_host="${host}"
      failed_task="$(ops_apply_failed_task "${log}" "${failed_host}")"
      # Hosts after this one are never contacted: build the untouched list
      # from the remaining wave order before returning.
      untouched=("${hosts[@]:$((i + 1))}")
      cat "${log}" >&2
      ops_apply_escalate "${failed_host}" "${failed_task}" "${target}" "${ref}" \
        "$(ops_apply_join_hosts "${applied[@]+"${applied[@]}"}")" \
        "$(ops_apply_join_hosts "${untouched[@]+"${untouched[@]}"}")" "${log}" || true
      ops_rollout_row "${report}" "${failed_host}" "${wave}" "${tier}" "${snapshot_ref}" "FAILED at task '${failed_task}' — the host may be partially changed"
      ops_apply_publish_report "${ref}" "${target}" "${report}" "${key_dir}"
      return 1
    fi
    applied+=("${host}")
    echo "applied: ${host} (wave ${wave})"

    # The host is changed. Its smoke checks decide whether the NEXT host is
    # contacted at all — that is the whole point of a canary wave.
    if ! ops_smoke_host "${host}" "${BOUCLE_OPS_APPLY_USER:-boucle-ops}" "${key_dir}"; then
      untouched=("${hosts[@]:$((i + 1))}")
      # The scratch dir carries this host's pre-change digest record, so the
      # escalation can offer the gated rollback (#194).
      ops_apply_escalate_smoke "${host}" "${wave}" "${target}" "${ref}" \
        "$(ops_apply_join_hosts "${applied[@]+"${applied[@]}"}")" \
        "$(ops_apply_join_hosts "${untouched[@]+"${untouched[@]}"}")" \
        "${key_dir}" || true
      ops_rollout_row "${report}" "${host}" "${wave}" "${tier}" "${snapshot_ref}" "applied, then smoke checks FAILED — rollback offered"
      ops_apply_publish_report "${ref}" "${target}" "${report}" "${key_dir}"
      return 1
    fi
    ops_rollout_row "${report}" "${host}" "${wave}" "${tier}" "${snapshot_ref}" "applied; smoke checks PASS"
  done
  # The rollout report is published whatever follows: a partial rollout must
  # still say which host it left unapplied, and why.
  ops_apply_publish_report "${ref}" "${target}" "${report}" "${key_dir}"
  # A rollout is a success only when every host of the group was applied. A
  # critical host the release did not approve leaves the release PARTIALLY
  # applied: exit 3, so the job is never green over a half-applied fleet.
  if [ "${#skipped[@]}" -gt 0 ]; then
    echo "[boucle] ops-apply: PARTIAL — applied=${#applied[@]} host(s), ${#skipped[@]} critical host(s) not approved in the release description: $(ops_apply_join_hosts "${skipped[@]+"${skipped[@]}"}"). Create a new release carrying one 'ops-approve: <host>' line per host to apply them." >&2
    return 3
  fi
  echo "applied=${#applied[@]} hosts (${target})"
}

# boucle_ci_ops_apply — the stage entry point.
boucle_ci_ops_apply() {
  local target="${BOUCLE_OPS_TARGET:-}"
  case "${target}" in
    production | staging) ;;
    *)
      echo "[boucle] ops-apply: BOUCLE_OPS_TARGET='${target}' is not production or staging — refusing." >&2
      return 1
      ;;
  esac
  if [ -z "${BOUCLE_OPS_RUNS_ON:-}" ]; then
    echo "[boucle] ops-apply: BOUCLE_OPS_RUNS_ON is empty — the job has no credential-holding runner; refusing." >&2
    return 1
  fi

  local inventory playbook serial ref pattern
  inventory="$(ops_inventory_path)"
  playbook="${BOUCLE_OPS_PLAYBOOK:-ops/site.yml}"
  serial="${BOUCLE_OPS_SERIAL:-1}"
  ref="$(ops_apply_ref)"
  pattern="$(ops_release_tag_pattern)"

  if ! ops_release_pattern_is_safe "${pattern}"; then
    echo "[boucle] ops-apply: BOUCLE_RELEASE_TAG_PATTERN='${pattern}' is unsafe (it matches a worker tag or is empty) — refusing." >&2
    return 1
  fi
  if [ "${target}" = "production" ]; then
    if ! ops_apply_is_tag; then
      echo "[boucle] ops-apply: production target requires a tag push — refusing." >&2
      return 1
    fi
    if ! ops_is_release_tag "${ref}"; then
      echo "[boucle] ops-apply: tag '${ref}' does not match the release pattern '${pattern}' or is a worker tag — refusing." >&2
      return 1
    fi
  else
    if ops_apply_is_tag; then
      echo "[boucle] ops-apply: staging target requires a default-branch push, not a tag — refusing." >&2
      return 1
    fi
    if [ -n "${BOUCLE_DEFAULT_BRANCH:-}" ] && [ "${ref}" != "${BOUCLE_DEFAULT_BRANCH}" ]; then
      echo "[boucle] ops-apply: staging target requires the default branch '${BOUCLE_DEFAULT_BRANCH}', not '${ref}' — refusing." >&2
      return 1
    fi
  fi
  case "${serial}" in
    0 | 1) ;;
    *)
      echo "[boucle] ops-apply: BOUCLE_OPS_SERIAL='${serial}' is unsupported (only 0 or 1) — refusing." >&2
      return 1
      ;;
  esac
  if [ ! -f "${inventory}" ]; then
    echo "[boucle] ops-apply: inventory not found: ${inventory} — refusing." >&2
    return 1
  fi
  if [ ! -f "${playbook}" ]; then
    echo "[boucle] ops-apply: playbook not found: ${playbook} — refusing." >&2
    return 1
  fi
  if ! command -v ansible-playbook > /dev/null 2>&1; then
    echo "[boucle] ops-apply: ansible-playbook is not installed on this runner — refusing." >&2
    return 1
  fi

  local hosts
  if ! hosts="$(ops_inventory_hosts "${target}")"; then
    echo "[boucle] ops-apply: could not read the '${target}' group from ${inventory} — refusing." >&2
    return 1
  fi
  if [ "${target}" = "staging" ] && [ -z "${hosts}" ]; then
    echo "[boucle] ops-apply: staging group is empty in ${inventory} — deliberate no-op, no host contacted."
    return 0
  fi

  if [ "${target}" = "production" ]; then
    local pushed_sha head_sha tag_at_head
    pushed_sha="$(ops_apply_sha)"
    if [ -n "${pushed_sha}" ]; then
      head_sha="$(git rev-parse HEAD 2> /dev/null || true)"
      if [ "${head_sha}" != "${pushed_sha}" ]; then
        echo "[boucle] ops-apply: HEAD (${head_sha:-unknown}) is not the pushed commit (${pushed_sha}) — refusing." >&2
        return 1
      fi
    fi
    tag_at_head="$(git describe --tags --exact-match HEAD 2> /dev/null || true)"
    if [ "${tag_at_head}" != "${ref}" ]; then
      echo "[boucle] ops-apply: HEAD is not the commit of tag '${ref}' (git describe: ${tag_at_head:-none}) — refusing." >&2
      return 1
    fi
  fi

  if [ ! -f "$(ops_known_hosts_path)" ]; then
    echo "[boucle] ops-apply: pinned known_hosts not found: $(ops_known_hosts_path) — refusing (never trust an unpinned host)." >&2
    return 1
  fi
  if ! ops_key_load; then
    return 1
  fi

  # The release gate (#193): production applies ONLY what a plan already
  # described, for EXACTLY this commit. No plan — or an incomplete one the
  # release description does not accept — stops the rollout before any host
  # is contacted. Staging is itself the dry-run and is not gated.
  if [ "${target}" = "production" ] && [ "${BOUCLE_OPS_PLAN_GATE:-1}" = "1" ]; then
    if ! ops_plan_gate "$(ops_apply_sha_or_head)" "${ref}" "${target}"; then
      return 1
    fi
  fi

  echo "[boucle] ops-apply: target=${target} ref=${ref} serial=${serial} inventory=${inventory}"
  ops_apply_run "${inventory}" "${playbook}" "${serial}" "${target}"
}
