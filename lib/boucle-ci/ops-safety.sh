#!/usr/bin/env bash
# shellcheck shell=bash
# lib/boucle-ci/ops-safety.sh — the rollout's safety net (#194).
#
# Ansible has no rollback: once a host is changed, the only way back is a
# restore. #193 stops a rollout at the first failed smoke check, but leaves
# the failed host broken and the human with no prepared way back. And not
# every host carries the same risk: a stateful database host deserves
# stricter rules than a stateless web front.
#
# Four seams, all inventory-driven, all consumed by ops-apply:
#
#   ops_tier          standard (default) | critical — a `critical` host needs
#                     its own `ops-approve: <host>` line in the release
#                     description, ON TOP of the release itself. Without it
#                     the host is SKIPPED and the rollout ends non-zero: a
#                     partially applied release is never reported as a
#                     success.
#   ops_snapshot_cmd  run on the host BEFORE it is changed. Its stdout is the
#                     snapshot reference recorded in the rollout report. On
#                     a `critical` host a failed OR MISSING snapshot stops
#                     the rollout there; on a `standard` host the report
#                     records "no snapshot" and the apply proceeds.
#   (digests)         the running image digests of every host, recorded
#                     before the change and posted in the rollout report,
#                     so a rollback re-pins what actually ran and does not
#                     guess.
#   ops_rollback_cmd   the ONLY command boucle ever runs to roll a host back.
#                     It runs after a human reacts 👍 on the rollback offer,
#                     with the pre-change digests in BOUCLE_PREV_DIGESTS_B64.
#                     boucle NEVER invents one: a host that declares none is
#                     restored from its snapshot by a human.
#
# The credential-holding job re-verifies the approval itself: it never
# trusts the doctor's poll. A reaction is a human signal, and the job that
# touches a host is the one that MUST check it. The trust boundary is the
# forge account: anyone who can react with an account that is not
# boucle's approves the rollback — an operator who lets an agent drive
# their personal account shares that gate with it.

# ── Tiers ────────────────────────────────────────────────────────────────────

# ops_host_tier <host> — `critical` when the inventory says so, else
# `standard`. Any other value — absent, misspelt — is `standard`, the
# documented default.
ops_host_tier() {
  local host="${1:?usage: ops_host_tier <host>}"
  local tier
  tier="$(ops_inventory_hostvar "${host}" ops_tier "" 2> /dev/null || true)"
  case "${tier}" in
    critical) printf 'critical\n' ;;
    *) printf 'standard\n' ;;
  esac
}

# ops_tier_approvals <tag> — the hosts the release description approves
# individually (`ops-approve: <host>`, one per line). Same shape and the same
# fail-open-to-empty contract as ops_plan_release_skips: an unreadable
# release means "no approval was granted", the stricter answer.
ops_tier_approvals() {
  local tag="${1:?usage: ops_tier_approvals <tag>}"
  declare -F forge_release_body > /dev/null 2>&1 || return 0
  forge_release_body "${tag}" 2> /dev/null \
    | sed -n 's/^[[:space:]]*ops-approve:[[:space:]]*\([^[:space:]]\+\).*$/\1/p' \
    || true
}

# ops_tier_is_approved <host> <tag> — exit 0 when this host may be applied.
# A `standard` host needs nothing beyond the release. A `critical` host needs
# its own line. The release description is the only source: the rollout
# reads the artifact a human created.
ops_tier_is_approved() {
  local host="${1:?usage: ops_tier_is_approved <host> <tag>}"
  local tag="${2:?usage: ops_tier_is_approved <host> <tag>}"
  local approved
  [ "$(ops_host_tier "${host}")" = "critical" ] || return 0
  while IFS= read -r approved; do
    [ -n "${approved}" ] || continue
    [ "${approved}" = "${host}" ] && return 0
  done < <(ops_tier_approvals "${tag}")
  return 1
}

# ── Pre-apply snapshot ───────────────────────────────────────────────────────

# ops_snapshot_run <host> <scratch_dir> — run the host's `ops_snapshot_cmd`
# with the apply identity and print the snapshot reference on stdout.
# Exit codes: 0 taken, 2 no command declared, 1 the command failed.
# The caller decides what each means for the host's tier.
ops_snapshot_run() {
  local host="${1:?usage: ops_snapshot_run <host> <scratch_dir>}"
  local scratch="${2:?usage: ops_snapshot_run <host> <scratch_dir>}"
  local cmd user ssh_opts rc=0 ref
  cmd="$(ops_inventory_hostvar "${host}" ops_snapshot_cmd "" 2> /dev/null || true)"
  [ -n "${cmd}" ] || return 2
  user="$(ops_ssh_user "${host}" "${BOUCLE_OPS_APPLY_USER:-boucle-ops}")"
  ssh_opts="$(ops_ssh_opts -i "${OPS_KEY_FILE:-}")"
  # shellcheck disable=SC2086 # ops_ssh_opts is a string of ssh options meant to word-split
  # shellcheck disable=SC2029 # inventory command: it MUST reach the host unexpanded by the runner
  ref="$(ssh ${ssh_opts} "${user}@${host}" "${cmd}" 2> "${scratch}/snapshot.err")" || rc=$?
  [ "${rc}" -eq 0 ] || return 1
  # One trimmed line: a multi-line blob in a table cell is unreadable, and
  # this line is what a human restores from.
  printf '%s\n' "$(printf '%s' "${ref}" | tr '\n' ' ' | sed 's/[[:space:]]\+$//')"
}

# ── Image digests ────────────────────────────────────────────────────────────

# ops_digest_cmd — the command recorded BEFORE a host is changed: one TSV row
# per running container (name, image reference, image digest). Overridable
# for a fleet that does not run Docker (BOUCLE_OPS_DIGEST_CMD).
ops_digest_cmd() {
  if [ -n "${BOUCLE_OPS_DIGEST_CMD:-}" ]; then
    printf '%s\n' "${BOUCLE_OPS_DIGEST_CMD}"
    return 0
  fi
  printf '%s\n' 'docker ps --format "{{.Names}} {{.Image}}" | while read -r n i; do d=$(docker image inspect --format "{{if .RepoDigests}}{{index .RepoDigests 0}}{{end}}" "$i" 2>/dev/null || true); printf "%s\t%s\t%s\n" "$n" "$i" "$d"; done'
}

# ops_digests_record <host> <scratch_dir> — the running image digests of one
# host, as TSV on stdout. Best-effort by contract: a host that runs no
# containers, or a runner whose digest command is unavailable, must not stop
# a rollout. An empty record is recorded as empty, never as a failure.
ops_digests_record() {
  local host="${1:?usage: ops_digests_record <host> <scratch_dir>}"
  local scratch="${2:?usage: ops_digests_record <host> <scratch_dir>}"
  local user ssh_opts
  user="$(ops_ssh_user "${host}" "${BOUCLE_OPS_APPLY_USER:-boucle-ops}")"
  ssh_opts="$(ops_ssh_opts -i "${OPS_KEY_FILE:-}")"
  # shellcheck disable=SC2086 # ops_ssh_opts is a string of ssh options meant to word-split
  # shellcheck disable=SC2029 # the digest command MUST reach the host unexpanded by the runner
  ssh ${ssh_opts} "${user}@${host}" "$(ops_digest_cmd)" 2> "${scratch}/digests.err" || true
}

# ops_digests_table <tsv_file> — the digest record as a markdown table, or a
# single line when nothing was recorded. This table is what makes a rollback
# a re-pin: without it the human guesses which tag was running.
ops_digests_table() {
  local file="${1:?usage: ops_digests_table <tsv_file>}"
  if [ ! -s "${file}" ]; then
    printf '_No container digest was recorded on this host._\n'
    return 0
  fi
  printf '| Container | Image | Digest before the change |\n'
  printf '|---|---|---|\n'
  awk -F '\t' '{
    name = ($1 == "" ? "—" : $1)
    image = ($2 == "" ? "—" : $2)
    digest = ($3 == "" ? "— (not pinned by digest)" : $3)
    printf "| `%s` | `%s` | `%s` |\n", name, image, digest
  }' "${file}"
}

# ── Rollout report ──────────────────────────────────────────────────────────

# ops_rollout_cell <text> — one markdown table cell: single line, pipes
# escaped. A snapshot reference or a result must never break the table.
ops_rollout_cell() {
  printf '%s' "${1:-—}" | sed 's/|/\\|/g' | tr '\n' ' ' | sed 's/[[:space:]]\+$//'
}

# ops_rollout_row <rows_file> <host> <wave> <tier> <snapshot> <result>
# Append one host's line of the rollout report. Called at every outcome of
# the per-host loop, so a host never appears twice.
ops_rollout_row() {
  local file="${1:?usage: ops_rollout_row <rows_file> <host> <wave> <tier> <snapshot> <result>}"
  local host="${2:?}" wave="${3:-—}" tier="${4:-—}" snapshot="${5:-—}" result="${6:?}"
  printf '| `%s` | %s | %s | %s | %s |\n' \
    "${host}" "$(ops_rollout_cell "${wave}")" "$(ops_rollout_cell "${tier}")" \
    "$(ops_rollout_cell "${snapshot}")" "$(ops_rollout_cell "${result}")" >> "${file}"
}

# ops_rollout_report_body <ref> <target> <rows_file> [digests_dir]
# The per-release report: what was changed, what was skipped and why, which
# snapshot was taken, and the digests that ran before each change.
ops_rollout_report_body() {
  local ref="${1:?usage: ops_rollout_report_body <ref> <target> <rows_file> [digests_dir]}"
  local target="${2:?}" rows="${3:?}" dir="${4:-}"
  local f host
  printf '%s\n' "<!-- boucle:ops-rollout v=1 -->"
  printf '## Rollout — `%s` on `%s`\n\n' "${ref}" "${target}"
  printf 'Ran at %s (UTC).\n\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf '| Host | Wave | Tier | Snapshot | Result |\n'
  printf '|---|---|---|---|---|\n'
  if [ -s "${rows}" ]; then
    cat "${rows}"
  else
    printf '| _no host was contacted_ | — | — | — | — |\n'
  fi
  if [ -n "${dir}" ]; then
    for f in "${dir}"/digests-*.tsv; do
      [ -f "${f}" ] || continue
      host="${f##*/digests-}"
      host="${host%.tsv}"
      printf '\n<details>\n<summary>Image digests recorded before the change — `%s`</summary>\n\n' "${host}"
      ops_digests_table "${f}"
      printf '</details>\n'
    done
  fi
  printf '\nJob log: %s\n' "${BOUCLE_JOB_URL:-unknown}"
}

# ops_rollout_report_post <issues_file> <body> — ONE rollout report note per
# issue, updated in place (marker `<!-- boucle:ops-rollout v=1 -->`): an
# issue's note always shows the latest release that shipped it. Best-effort:
# the job artifact `ops-rollout.md` is the authoritative record, and a forge
# hiccup must not fail a rollout that already happened.
ops_rollout_report_post() {
  local issues_file="${1:?usage: ops_rollout_report_post <issues_file> <body>}"
  local body="${2:?usage: ops_rollout_report_post <issues_file> <body>}"
  local iid note_id posted=0
  if ! declare -F forge_issue_notes > /dev/null 2>&1; then
    echo "[boucle] ops-apply: forge layer unavailable — the rollout report is the job artifact only." >&2
    return 0
  fi
  while IFS= read -r iid; do
    [ -n "${iid}" ] || continue
    note_id="$(forge_issue_notes "${iid}" 2> /dev/null \
      | jq -r '[.[] | select((.body // "") | contains("<!-- boucle:ops-rollout"))] | first | .id // empty' 2> /dev/null || true)"
    if [ -n "${note_id}" ] && [ "${note_id}" != "null" ]; then
      forge_issue_note_update "${iid}" "${note_id}" "${body}" \
        || echo "[boucle] ops-apply: WARN — could not update the rollout report on issue #${iid}." >&2
    else
      forge_issue_note "${iid}" "${body}" \
        || echo "[boucle] ops-apply: WARN — could not post the rollout report on issue #${iid}." >&2
    fi
    posted=$((posted + 1))
  done < "${issues_file}"
  echo "[boucle] ops-apply: rollout report posted on ${posted} issue(s)"
  return 0
}

# ── Gated rollback ───────────────────────────────────────────────────────────

# ops_rollback_offer_body <host> <ref> <digest_table> [digests_tsv]
# The note a human reacts to. It states plainly that NOTHING is rolled back
# without the reaction. Only a host that declares `ops_rollback_cmd` gets the
# trigger marker: an offer boucle could not honour would be worse than none.
ops_rollback_offer_body() {
  local host="${1:?usage: ops_rollback_offer_body <host> <ref> <digest_table> [digests_tsv]}"
  local ref="${2:?}"
  local table="${3:?}"
  local tsv="${4:-}"
  local cmd
  cmd="$(ops_inventory_hostvar "${host}" ops_rollback_cmd "" 2> /dev/null || true)"
  if [ -n "${cmd}" ]; then
    printf '%s\n' "<!-- boucle:ops-rollback v=1 host=${host} ref=${ref} -->"
  else
    printf '%s\n' "<!-- boucle:ops-rollback-ref v=1 host=${host} ref=${ref} -->"
  fi
  printf '## Rollback offer — `%s`\n\n' "${host}"
  printf '**Nothing is rolled back without you**: no rollback is ever automatic.\n\n'
  if [ -n "${cmd}" ]; then
    printf 'React 👍 **on this note** to run this host'"'"'s declared rollback command. The job re-checks your reaction before it touches the host.\n\n```bash\n%s\n```\n\n' "${cmd}"
    printf 'The command runs with the digests recorded below in `BOUCLE_PREV_DIGESTS_B64` (base64 TSV: container, image, digest), so it re-pins exactly what ran before `%s` was applied.\n\n' "${ref}"
  else
    printf '**Do not react.** This host declares no `ops_rollback_cmd`, and boucle refuses to invent a rollback command for a host it does not know how to restore. Restore the snapshot named in the rollout report instead. To make a reaction-gated rollback possible, add `ops_rollback_cmd` to this host in a reviewed MR.\n\n'
  fi
  printf '%s\n' "${table}"
  if [ -n "${tsv}" ]; then
    printf '\n```boucle-digests\n%s\n```\n' "${tsv}"
  fi
}

# ops_rollback_prev_digests <issue> — the pre-change digest TSV carried by
# the rollback offer, or nothing. The rollback runs on another runner: the
# offer note is where the record survives.
ops_rollback_prev_digests() {
  local issue="${1:?usage: ops_rollback_prev_digests <issue>}"
  local notes body
  notes="$(forge_issue_notes "${issue}" 2> /dev/null || echo '[]')"
  body="$(printf '%s' "${notes}" \
    | jq -r '[.[] | select((.body // "") | contains("<!-- boucle:ops-rollback v=1"))] | last | .body // ""' 2> /dev/null || true)"
  printf '%s\n' "${body}" | sed -n '/^```boucle-digests$/,/^```$/p' | sed '1d;$d'
}

# ops_rollback_offer_host <issue> — the host the issue's trigger offer names,
# or nothing.
ops_rollback_offer_host() {
  local issue="${1:?usage: ops_rollback_offer_host <issue>}"
  forge_issue_notes "${issue}" 2> /dev/null \
    | jq -r '[.[] | select((.body // "") | contains("<!-- boucle:ops-rollback v=1"))] | last | .body // ""' 2> /dev/null \
    | sed -n 's/.*<!-- boucle:ops-rollback v=1 host=\([^ ]*\) .*/\1/p' | head -n 1
}

# ops_rollback_approved <issue> — exit 0 when a non-bot human reacted 👍 on
# THIS issue's trigger offer. The credential-holding job calls this itself
# before touching a host: the doctor's poll is a trigger, never the
# authorization.
ops_rollback_approved() {
  local issue="${1:?usage: ops_rollback_approved <issue>}"
  local notes note_id awards agent_users
  declare -F forge_issue_notes > /dev/null 2>&1 || return 1
  declare -F forge_note_reactions > /dev/null 2>&1 || return 1
  notes="$(forge_issue_notes "${issue}" 2> /dev/null || echo '[]')"
  note_id="$(printf '%s' "${notes}" \
    | jq -r '[.[] | select((.body // "") | contains("<!-- boucle:ops-rollback v=1"))] | last | .id // empty' 2> /dev/null || true)"
  [ -n "${note_id}" ] && [ "${note_id}" != "null" ] || return 1
  awards="$(forge_note_reactions issue "${issue}" "${note_id}" 2> /dev/null || echo '[]')"
  # Same classification as the doctor's MR approval (issue #100): by agent
  # marker, not account identity — in mono-user mode BOUCLE_BOT_USERNAME
  # falls back to a name nobody holds, and an identity filter alone would let
  # boucle's own reaction count as human.
  agent_users="$(printf '%s' "${notes}" \
    | jq -c '[.[] | select((.body // "") | contains("<!-- boucle:agent -->")) | (.author.username // .author.name // "")] | unique' 2> /dev/null || echo '[]')"
  printf '%s' "${awards}" | jq -e \
    --arg bname "${BOUCLE_BOT_USERNAME:-up-bot}" \
    --argjson au "${agent_users}" '
      [ .[]
        | select(.user.username != $bname)
        | select(.user.username as $u | ($au | index($u)) | not)
        | .name
      ] | map(select(. == "thumbsup")) | length > 0
    ' > /dev/null 2>&1
}

# ops_rollback_is_done <issue> — exit 0 when a rollback already ran for this
# issue's offer. The result note is the dedup key: whatever its outcome, the
# offer is spent, and a second doctor pass can never roll the host back twice.
ops_rollback_is_done() {
  local issue="${1:?usage: ops_rollback_is_done <issue>}"
  forge_issue_notes "${issue}" 2> /dev/null \
    | jq -e '[.[] | select((.body // "") | contains("<!-- boucle:ops-rollback-done v=1"))] | length > 0' > /dev/null 2>&1
}

# ops_rollback_pending <issue> — exit 0 when this issue carries a trigger
# offer that a human approved and that nothing has acted on yet.
ops_rollback_pending() {
  local issue="${1:?usage: ops_rollback_pending <issue>}"
  forge_issue_notes "${issue}" 2> /dev/null \
    | jq -e '[.[] | select((.body // "") | contains("<!-- boucle:ops-rollback v=1"))] | length > 0' > /dev/null 2>&1 || return 1
  ops_rollback_is_done "${issue}" && return 1
  ops_rollback_approved "${issue}"
}

# ops_rollback_doctor_chain — the doctor's trigger for the gated rollback.
# Neither forge delivers a reaction webhook reliably (GitHub has none at all),
# so the human's 👍 is found by polling, exactly like the MR approval emoji.
# Only escalation issues (boucle:human) carry an offer, so the scan is bounded.
#
# This is a TRIGGER, never the authorization: the credential-holding job
# re-verifies the reaction itself. A doctor that mis-polls therefore costs one
# refused job, never an unapproved rollback.
ops_rollback_doctor_chain() {
  [ "${BOUCLE_PROFILE:-}" = "ops" ] || return 0
  declare -F doctor_issue_ids > /dev/null 2>&1 || return 0
  local iid
  while IFS= read -r iid; do
    [ -n "${iid}" ] || continue
    if ops_rollback_pending "${iid}"; then
      echo "  → #${iid}: rollback approved by a human reaction — chaining ops-rollback"
      chain_to_role "${iid}" "ops-rollback" || true
    fi
  done < <(doctor_issue_ids "boucle:human" opened 2> /dev/null || true)
  return 0
}

# ops_rollback_run <host> <scratch_dir> [prev_digests] — the rollback itself:
# the host's `ops_rollback_cmd`, with the pre-change digests in
# BOUCLE_PREV_DIGESTS_B64 on the host. Returns 2 when the host declares no
# command (nothing is invented) or the command's own exit code.
ops_rollback_run() {
  local host="${1:?usage: ops_rollback_run <host> <scratch_dir> [prev_digests]}"
  local scratch="${2:?usage: ops_rollback_run <host> <scratch_dir> [prev_digests]}"
  local prev="${3:-}"
  local cmd user ssh_opts remote b64=""
  cmd="$(ops_inventory_hostvar "${host}" ops_rollback_cmd "" 2> /dev/null || true)"
  if [ -z "${cmd}" ]; then
    echo "[boucle] ops-rollback: ${host} declares no ops_rollback_cmd — refusing to invent one. Restore the snapshot named in the rollout report instead." >&2
    return 2
  fi
  remote="${cmd}"
  if [ -n "${prev}" ]; then
    b64="$(printf '%s' "${prev}" | base64 | tr -d '\n')"
    remote="BOUCLE_PREV_DIGESTS_B64=${b64}; ${cmd}"
  fi
  user="$(ops_ssh_user "${host}" "${BOUCLE_OPS_APPLY_USER:-boucle-ops}")"
  ssh_opts="$(ops_ssh_opts -i "${OPS_KEY_FILE:-}")"
  # shellcheck disable=SC2086 # ops_ssh_opts is a string of ssh options meant to word-split
  # shellcheck disable=SC2029 # inventory command: it MUST reach the host unexpanded by the runner
  ssh ${ssh_opts} "${user}@${host}" "${remote}" > "${scratch}/rollback.log" 2>&1
}

# boucle_ci_ops_rollback — the ops-rollback stage: a human reacted 👍 on a
# rollback offer. The job re-verifies the reaction, rolls the named host back,
# re-runs its smoke checks and posts the result. It NEVER changes a host the
# offer did not name, and never runs twice for the same offer.
boucle_ci_ops_rollback() {
  local issue="${BOUCLE_ISSUE:-}"
  local host prev rc=0 smoke_rc=0 result scratch

  if [ -z "${issue}" ]; then
    echo "[boucle] ops-rollback: BOUCLE_ISSUE is empty — refusing." >&2
    return 1
  fi
  if [ -z "${BOUCLE_OPS_RUNS_ON:-}" ]; then
    echo "[boucle] ops-rollback: BOUCLE_OPS_RUNS_ON is empty — the job has no credential-holding runner; refusing." >&2
    return 1
  fi
  if ! declare -F forge_issue_notes > /dev/null 2>&1; then
    echo "[boucle] ops-rollback: forge layer unavailable — refusing." >&2
    return 1
  fi

  host="$(ops_rollback_offer_host "${issue}")"
  if [ -z "${host}" ]; then
    echo "[boucle] ops-rollback: issue #${issue} carries no rollback offer — nothing to roll back." >&2
    return 1
  fi
  # Fail closed, twice: the job that touches a host verifies the human signal
  # itself, and an offer that already ran is spent whatever its outcome was.
  if ops_rollback_is_done "${issue}"; then
    echo "[boucle] ops-rollback: a rollback already ran for the offer on #${issue} — refusing to run it twice." >&2
    return 1
  fi
  if ! ops_rollback_approved "${issue}"; then
    echo "[boucle] ops-rollback: no human 👍 on the rollback offer of #${issue} — refusing to touch ${host}." >&2
    return 1
  fi
  if [ ! -f "$(ops_known_hosts_path)" ]; then
    echo "[boucle] ops-rollback: pinned known_hosts not found: $(ops_known_hosts_path) — refusing (never trust an unpinned host)." >&2
    return 1
  fi
  if ! ops_key_load; then
    return 1
  fi
  scratch="${OPS_KEY_DIR:-}"
  if [ -z "${scratch}" ]; then
    echo "[boucle] ops-rollback: the key loader left no scratch directory — refusing." >&2
    return 1
  fi
  prev="$(ops_rollback_prev_digests "${issue}")"

  echo "[boucle] ops-rollback: issue=#${issue} host=${host} (approved by a human reaction)"
  ops_rollback_run "${host}" "${scratch}" "${prev}" || rc=$?
  if [ "${rc}" -eq 0 ]; then
    ops_smoke_host "${host}" "${BOUCLE_OPS_APPLY_USER:-boucle-ops}" "${scratch}" || smoke_rc=$?
  fi

  # The done marker makes this offer spent: the doctor stops polling it and
  # a second run is refused above, whatever the outcome below.
  local marker="<!-- boucle:ops-rollback-done v=1 host=${host} -->"
  if [ "${rc}" -ne 0 ]; then
    result="$(printf '%s\n\n## Rollback FAILED on `%s`\n\nThe rollback command exited %s. **The host is in neither the old nor the new state** — inspect it before anything else touches it.\n\n```\n%s\n```\n\nJob log: %s\n' \
      "${marker}" "${host}" "${rc}" "$(tail -c 2000 "${scratch}/rollback.log" 2> /dev/null || true)" "${BOUCLE_JOB_URL:-unknown}")"
  elif [ "${smoke_rc}" -ne 0 ]; then
    result="$(printf '%s\n\n## Rolled back `%s` — smoke checks still FAIL\n\nThe rollback command succeeded, but the host'"'"'s `ops_smoke` checks still fail. The breakage is not (only) what the release changed.\n\nJob log: %s\n' \
      "${marker}" "${host}" "${BOUCLE_JOB_URL:-unknown}")"
  else
    result="$(printf '%s\n\n## Rolled back `%s` — smoke checks PASS\n\nThe host is back to its pre-release state and every `ops_smoke` check passes.\n\nJob log: %s\n' \
      "${marker}" "${host}" "${BOUCLE_JOB_URL:-unknown}")"
  fi
  forge_issue_note "${issue}" "${result}" \
    || echo "[boucle] ops-rollback: WARN — could not post the rollback result on #${issue}." >&2

  [ "${rc}" -eq 0 ] && [ "${smoke_rc}" -eq 0 ]
}
