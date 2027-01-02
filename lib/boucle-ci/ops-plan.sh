#!/usr/bin/env bash
# shellcheck shell=bash
# lib/boucle-ci/ops-plan.sh — ops-plan stage: agent-free real-host dry-run
# (#193).
#
# Runs `ansible-playbook --check --diff` on the default-branch HEAD against
# the `production` inventory group, one process per host, and publishes the
# result as a SHA-anchored plan. The plan is the cumulative effect of the next
# release: everything merged since the last release tag is included.
#
# Contract:
#   - The plan runs ONLY on code a human already approved — the default
#     branch after merge, or the exact commit a release tag points at. It
#     needs the apply identity (`--check` still needs `become`), so the job
#     holds the SAME credential as ops-apply and is equally agent-free: it
#     never invokes bin/jc and never joins the loop's merge serialization.
#   - CHANGES NOTHING. `--check` is the whole point: a plan that applied
#     anything would be an unreviewed rollout.
#   - One process per host, so an unreachable host is recorded as data and
#     the remaining hosts are still planned. A host-key mismatch is NOT data:
#     it fails the host closed, like everywhere else in the ops lane.
#   - The plan is stored on an orphan branch (BOUCLE_OPS_PLAN_BRANCH, default
#     `boucle/ops-plans`) as `plans/<sha>.json`, so `ops-apply` can prove a
#     plan exists for EXACTLY the tag's commit with a pure git read.
#   - A host whose plan did not complete (unreachable, or failed in check
#     mode) marks the plan `incomplete`. `ops-apply` then refuses the release
#     unless the release description carries `ops-skip: <host>` for every such
#     host — a human decision, recorded in the apply note.
#   - The plan note is posted on every issue merged since the last release,
#     ONE note per issue, updated in place (marker `<!-- boucle:plan v=1 … -->`).
#     Posting is best-effort: the artifact and the plan branch are the
#     authoritative records, and a forge hiccup must not lose the plan.

# ── Configuration ────────────────────────────────────────────────────────────

ops_plan_branch() {
  printf '%s\n' "${BOUCLE_OPS_PLAN_BRANCH:-boucle/ops-plans}"
}

# ops_plan_sha — the commit the plan describes: the forge-reported pushed
# commit when there is one, else HEAD.
ops_plan_sha() {
  local sha="${CI_COMMIT_SHA:-${GITHUB_SHA:-}}"
  if [ -z "${sha}" ]; then
    sha="$(git rev-parse HEAD 2> /dev/null || true)"
  fi
  printf '%s\n' "${sha}"
}

# ops_plan_diff_lines — how many `--diff` lines ride the note. The full diff
# is always the job artifact; the note is bounded because both forges cap a
# comment body and a truncated note is better than a rejected one.
ops_plan_diff_lines() {
  printf '%s\n' "${BOUCLE_OPS_PLAN_DIFF_LINES:-400}"
}

# ── Release window ───────────────────────────────────────────────────────────

# ops_plan_last_release_tag — the most recent release tag reachable from HEAD,
# or nothing when the fleet has never been released.
ops_plan_last_release_tag() {
  local tag
  while IFS= read -r tag; do
    [ -n "${tag}" ] || continue
    if ops_is_release_tag "${tag}"; then
      printf '%s\n' "${tag}"
      return 0
    fi
  done < <(git tag --merged HEAD --sort=-creatordate 2> /dev/null || true)
  return 0
}

# ops_plan_issues_since <tag|""> — issue iids referenced by the commits the
# next release would ship, newest first, deduplicated. Bounded to 200 commits
# so a fleet that was never released does not walk its whole history.
ops_plan_issues_since() {
  local tag="${1:-}"
  local range=()
  if [ -n "${tag}" ]; then
    range=("${tag}..HEAD")
  else
    range=(-n 200 HEAD)
  fi
  git log "${range[@]}" --format='%s%n%b' 2> /dev/null \
    | grep -oE '#[0-9]+' \
    | tr -d '#' \
    | awk '!seen[$0]++' \
    || true
}

# ── Plan store (orphan branch, one JSON per commit) ──────────────────────────

# ops_plan_store_put <sha> <json_file> — publish the plan for one commit.
# Retries on a racing push; the branch is orphan on first write, so the plan
# log shares no history with the consumer's code and can never enter it.
ops_plan_store_put() {
  local sha="${1:?usage: ops_plan_store_put <sha> <json_file>}"
  local src="${2:?usage: ops_plan_store_put <sha> <json_file>}"
  local branch relpath tmp attempt base blob tree commit idx rc=1
  branch="$(ops_plan_branch)"
  relpath="plans/${sha}.json"
  [ -s "${src}" ] || {
    echo "[boucle] ops-plan: refusing to store an empty plan for ${sha}." >&2
    return 1
  }
  git rev-parse --git-dir > /dev/null 2>&1 || return 1
  git remote get-url origin > /dev/null 2>&1 || return 1
  tmp="$(mktemp -d 2> /dev/null)" || return 1

  for attempt in 1 2 3; do
    base=""
    if git fetch -q --depth 1 origin "${branch}" 2> /dev/null; then
      base="$(git rev-parse FETCH_HEAD 2> /dev/null || echo "")"
    fi
    idx="${tmp}/index"
    rm -f "${idx}"
    if [ -n "${base}" ]; then
      GIT_INDEX_FILE="${idx}" git read-tree "${base}" 2> /dev/null || rm -f "${idx}"
    fi
    blob="$(git hash-object -w "${src}" 2> /dev/null)" || break
    GIT_INDEX_FILE="${idx}" git update-index --add \
      --cacheinfo "100644,${blob},${relpath}" 2> /dev/null || break
    if [ -z "${base}" ]; then
      printf '%s\n' \
        "# boucle ops plans" "" \
        "One JSON per planned commit (\`plans/<sha>.json\`): the real-host" \
        "dry-run of the playbook at that commit. \`ops-apply\` reads this" \
        "branch to prove a plan exists for exactly a release tag's commit." "" \
        "Append-only, orphan: it shares no history with the code." > "${tmp}/readme" 2> /dev/null || true
      blob="$(git hash-object -w "${tmp}/readme" 2> /dev/null)" || true
      [ -n "${blob}" ] && GIT_INDEX_FILE="${idx}" git update-index --add \
        --cacheinfo "100644,${blob},README.md" 2> /dev/null || true
    fi
    tree="$(GIT_INDEX_FILE="${idx}" git write-tree 2> /dev/null)" || break
    [ -n "${tree}" ] || break
    if [ -n "${base}" ]; then
      commit="$(git -c "user.email=${BOUCLE_BOT_EMAIL:-boucle@localhost}" \
        -c "user.name=${BOUCLE_BOT_NAME:-boucle}" \
        commit-tree "${tree}" -p "${base}" -m "ops plan ${sha}" 2> /dev/null)" || break
    else
      commit="$(git -c "user.email=${BOUCLE_BOT_EMAIL:-boucle@localhost}" \
        -c "user.name=${BOUCLE_BOT_NAME:-boucle}" \
        commit-tree "${tree}" -m "ops plan ${sha}" 2> /dev/null)" || break
    fi
    [ -n "${commit}" ] || break
    if git push -q origin "${commit}:refs/heads/${branch}" 2> /dev/null; then
      rc=0
      break
    fi
  done
  rm -rf "${tmp}"
  return "${rc}"
}

# ops_plan_store_get <sha> — print the stored plan JSON for one commit, or
# return 1 when no plan exists for it.
ops_plan_store_get() {
  local sha="${1:?usage: ops_plan_store_get <sha>}"
  local branch base
  branch="$(ops_plan_branch)"
  git rev-parse --git-dir > /dev/null 2>&1 || return 1
  git fetch -q --depth 1 origin "${branch}" 2> /dev/null || return 1
  base="$(git rev-parse FETCH_HEAD 2> /dev/null || true)"
  [ -n "${base}" ] || return 1
  git cat-file -p "${base}:plans/${sha}.json" 2> /dev/null || return 1
}

# ── Running the dry-run ──────────────────────────────────────────────────────

# ops_plan_recap <log> <host> <field> — one PLAY RECAP counter for one host,
# or 0 when the recap does not name it.
ops_plan_recap() {
  local log="${1:?usage: ops_plan_recap <log> <host> <field>}"
  local host="${2:?}"
  local field="${3:?}"
  awk -v host="${host}" -v field="${field}" '
    index($0, host) && index($0, field "=") {
      n = index($0, field "=")
      rest = substr($0, n + length(field) + 1)
      gsub(/[^0-9].*$/, "", rest)
      if (rest != "") { print rest; found = 1; exit }
    }
    END { if (!found) print 0 }
  ' "${log}"
}

# ops_plan_host <host> <inventory> <playbook> <outdir> — one host's dry-run.
# Prints one JSON object on stdout; appends the host's diff to the artifact.
# NEVER returns non-zero for an unreachable host: that is data the plan
# records, not a job failure.
ops_plan_host() {
  local host="${1:?usage: ops_plan_host <host> <inventory> <playbook> <outdir>}"
  local inventory="${2:?}"
  local playbook="${3:?}"
  local outdir="${4:?}"
  local log="${outdir}/host.log"
  local inventory_user status changed ok failed unreachable rc=0
  local -a args

  inventory_user="$(ops_inventory_hostvar "${host}" ansible_user "")"
  args=(--check --diff --limit "${host}" --forks 1)
  if [ -z "${inventory_user}" ]; then
    args+=(-u "${BOUCLE_OPS_APPLY_USER:-boucle-ops}")
  fi
  args+=(--private-key "${OPS_KEY_FILE:-}"
    --ssh-extra-args "$(ops_ssh_opts)"
    -i "${inventory}" "${playbook}")

  ansible-playbook "${args[@]}" > "${log}" 2>&1 || rc=$?

  {
    printf '===== %s =====\n' "${host}"
    cat "${log}"
    printf '\n'
  } >> "${outdir}/ops-plan.diff"

  changed="$(ops_plan_recap "${log}" "${host}" changed)"
  ok="$(ops_plan_recap "${log}" "${host}" ok)"
  failed="$(ops_plan_recap "${log}" "${host}" failed)"
  unreachable="$(ops_plan_recap "${log}" "${host}" unreachable)"

  if ops_ssh_is_host_key_failure "$(cat "${log}" 2> /dev/null || true)"; then
    status="host_key_mismatch"
  elif [ "${unreachable}" != "0" ]; then
    status="unreachable"
  elif [ "${failed}" != "0" ] || [ "${rc}" -ne 0 ]; then
    status="failed"
  else
    status="ok"
  fi

  jq -n -c \
    --arg host "${host}" \
    --arg status "${status}" \
    --argjson changed "${changed:-0}" \
    --argjson ok "${ok:-0}" \
    --argjson failed "${failed:-0}" \
    '{host: $host, status: $status, changed: $changed, ok: $ok, failed: $failed}'
}

# ops_plan_generate <target> <sha> <outdir> — plan every host of a group and
# write ops-plan.json / ops-plan.diff into outdir. Returns 1 only when the
# plan could not be produced at all (no hosts, unreadable inventory).
ops_plan_generate() {
  local target="${1:?usage: ops_plan_generate <target> <sha> <outdir>}"
  local sha="${2:?}"
  local outdir="${3:?}"
  local inventory playbook host host_list tag
  local -a hosts=()

  inventory="$(ops_inventory_path)"
  playbook="${BOUCLE_OPS_PLAYBOOK:-ops/site.yml}"
  : > "${outdir}/ops-plan.diff"
  : > "${outdir}/hosts.jsonl"

  if ! host_list="$(ops_inventory_hosts "${target}")"; then
    echo "[boucle] ops-plan: could not read the '${target}' group from ${inventory} — refusing." >&2
    return 1
  fi
  while IFS= read -r host; do
    [ -n "${host}" ] && hosts+=("${host}")
  done <<< "${host_list}"
  if [ "${#hosts[@]}" -eq 0 ]; then
    echo "[boucle] ops-plan: the '${target}' group is empty in ${inventory} — nothing to plan." >&2
    return 1
  fi

  for host in "${hosts[@]}"; do
    ops_plan_host "${host}" "${inventory}" "${playbook}" "${outdir}" >> "${outdir}/hosts.jsonl"
  done

  tag="$(ops_plan_last_release_tag)"
  ops_plan_issues_since "${tag}" > "${outdir}/issues.txt" || true

  jq -s \
    --arg sha "${sha}" \
    --arg env "${target}" \
    --arg since "${tag}" \
    --arg created "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --rawfile issues "${outdir}/issues.txt" \
    '{
       version: 1,
       sha: $sha,
       env: $env,
       created_at: $created,
       since_tag: $since,
       issues: ($issues | split("\n") | map(select(length > 0) | tonumber)),
       hosts: .,
       changed_hosts: (map(select(.changed > 0)) | length),
       incomplete_hosts: (map(select(.status != "ok") | .host)),
       status: (if (map(select(.status != "ok")) | length) > 0 then "incomplete" else "complete" end)
     }' "${outdir}/hosts.jsonl" > "${outdir}/ops-plan.json"
}

# ── Publication ──────────────────────────────────────────────────────────────

# ops_plan_note_body <json> <diff> — the markdown of the plan note.
ops_plan_note_body() {
  local json="${1:?usage: ops_plan_note_body <json> <diff>}"
  local diff="${2:?}"
  local sha env status changed total since lines
  sha="$(jq -r '.sha' "${json}")"
  env="$(jq -r '.env' "${json}")"
  status="$(jq -r '.status' "${json}")"
  changed="$(jq -r '.changed_hosts' "${json}")"
  total="$(jq -r '.hosts | length' "${json}")"
  since="$(jq -r '.since_tag // ""' "${json}")"
  lines="$(ops_plan_diff_lines)"

  printf '%s\n' "<!-- boucle:plan v=1 sha=${sha} env=${env} -->"
  printf '## Next release plan\n\n'
  printf 'Dry-run (`ansible-playbook --check --diff`) of the playbook at commit `%s` against the real `%s` hosts. **Nothing was changed.**\n\n' \
    "${sha:0:12}" "${env}"
  if [ -n "${since}" ]; then
    printf 'This is the cumulative effect of everything merged since `%s`.\n\n' "${since}"
  else
    printf 'This fleet has no release tag yet: the plan covers the whole history reachable from this commit.\n\n'
  fi
  printf '**The next release would change %s of %s host(s).**\n\n' "${changed}" "${total}"

  printf '| Host | Status | Changed | Ok | Failed |\n'
  printf '|---|---|---|---|---|\n'
  jq -r '.hosts[] | "| \(.host) | \(.status) | \(.changed) | \(.ok) | \(.failed) |"' "${json}"
  printf '\n'

  if [ "${status}" = "incomplete" ]; then
    printf '> ⚠️ **Incomplete plan.** These hosts could not be planned: %s\n' \
      "$(jq -r '.incomplete_hosts | join(", ")' "${json}")"
    printf '>\n'
    printf '> `ops-apply` REFUSES a release on an incomplete plan. Fix the hosts and merge again, or accept the risk explicitly by adding one line per host to the release description:\n'
    printf '>\n'
    jq -r '.incomplete_hosts[] | "> ```\n> ops-skip: \(.)\n> ```"' "${json}"
    printf '\n'
  fi

  local issues
  issues="$(jq -r '.issues | map("#\(.)") | join(", ")' "${json}")"
  if [ -n "${issues}" ] && [ "${issues}" != "null" ]; then
    printf 'Issues in this release: %s\n\n' "${issues}"
  fi

  printf '<details>\n'
  printf '<summary>ansible --diff (first %s lines — the full diff is the job artifact)</summary>\n\n' "${lines}"
  printf '```diff\n'
  head -n "${lines}" "${diff}" 2> /dev/null || true
  printf '```\n\n'
  printf '</details>\n\n'
  printf 'Job log: %s\n' "${BOUCLE_JOB_URL:-unknown}"
}

# ops_plan_post_note <issue> <body> — ONE plan note per issue, updated in
# place. Best-effort: the artifact and the plan branch are authoritative.
ops_plan_post_note() {
  local issue="${1:?usage: ops_plan_post_note <issue> <body>}"
  local body="${2:?}"
  local note_id
  if ! declare -F forge_issue_notes > /dev/null 2>&1; then
    echo "[boucle] ops-plan: forge layer unavailable — plan artifact only." >&2
    return 0
  fi
  note_id="$(forge_issue_notes "${issue}" 2> /dev/null \
    | jq -r '[.[] | select((.body // "") | contains("<!-- boucle:plan"))] | first | .id // empty' 2> /dev/null || true)"
  if [ -n "${note_id}" ] && [ "${note_id}" != "null" ]; then
    forge_issue_note_update "${issue}" "${note_id}" "${body}" \
      || echo "[boucle] ops-plan: WARN — could not update the plan note on issue #${issue}." >&2
  else
    forge_issue_note "${issue}" "${body}" \
      || echo "[boucle] ops-plan: WARN — could not post the plan note on issue #${issue}." >&2
  fi
  return 0
}

# ops_plan_escalate <reason> — create the ONE dedicated plan-refusal issue,
# following ops_apply_escalate's shape exactly (create, note, THEN label).
# The body names the issues the refused plan would have covered, so the
# human sees what would have been notified if the plan had run.
ops_plan_escalate() {
  local reason="${1:?usage: ops_plan_escalate <reason>}"
  local title body iid
  local issues covered
  issues="$(ops_plan_issues_since "$(ops_plan_last_release_tag)" 2> /dev/null | tr '\n' ' ')"
  covered="$(printf '%s' "${issues}" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
  title="ops: plan refused — ${reason}"
  # A heredoc, NEVER a "\n" inside a double-quoted string: forge_issue_create
  # passes the body through `jq --arg`, which keeps a literal backslash-n —
  # the issue would render "line1.\n\nline2." as one line of prose.
  body="$(
    cat << EOF
<!-- boucle:ops-plan-refused v=1 -->
## ops-plan refused

The ops-plan refused: **${reason}**.

Issues the refused plan would have covered: ${covered:-none resolved yet}.

The next release tag will be refused until a plan exists for the commit it
points at (\`ops_plan_gate\`). Fix the cause above, then let the next push to
the default branch re-plan.
EOF
  )"
  # ONE dedicated issue, not one per sweep: ops-plan runs on EVERY push to the
  # default branch, so a deterministic refusal (an unpinned known_hosts, a
  # missing playbook) would otherwise open an issue per push. Find the open
  # refusal issue by its marker first; when one exists, add a note to it and
  # stop — the issue is already at boucle:human.
  iid=""
  if declare -F forge_issue_list_by_label > /dev/null 2>&1; then
    iid="$(forge_issue_list_by_label "boucle:human" opened 2> /dev/null \
      | jq -r '[.[] | select(((.description // .body // "")) | contains("<!-- boucle:ops-plan-refused v=1 -->"))]
               | sort_by(.iid // .number) | .[0] | .iid // .number // empty' 2> /dev/null || echo "")"
    iid="$(printf '%s' "${iid}" | tr -d '[:space:]')"
  fi
  if [ -n "${iid}" ] && [ "${iid}" != "null" ]; then
    forge_issue_note "${iid}" "⚠️ ops-plan refused again: ${reason}. The next release tag is still refused until a plan exists for the commit it points at." \
      || echo "[boucle] ops-plan: WARN — could not add the refusal note on the existing #${iid}." >&2
    echo "[boucle] ops-plan: refusal recorded on the existing plan-refusal issue #${iid} (boucle:human)"
    return 0
  fi
  iid="$(forge_issue_create "${title}" "${body}" "" 2> /dev/null || true)"
  iid="$(printf '%s' "${iid}" | tr -d '[:space:]')"
  if [ -z "${iid}" ] || [ "${iid}" = "null" ]; then
    echo "[boucle] ops-plan: could not create the plan-refusal issue — NOT labelling boucle:human (fail closed; retry instead of muting)." >&2
    return 1
  fi
  if ! forge_issue_note "${iid}" "⚠️ ops-plan refused: ${reason}. The next release tag will be refused until a plan exists for the commit it points at."; then
    echo "[boucle] ops-plan: plan-refusal note could not be posted on #${iid} — NOT labelling boucle:human (fail closed; retry instead of muting)." >&2
    return 1
  fi
  if ! set_boucle_label "${iid}" "boucle:human" "boucle::status::human"; then
    echo "[boucle] ops-plan: could not label #${iid} boucle:human — the plan is still refused; retry." >&2
    return 1
  fi
  echo "[boucle] ops-plan: escalated as #${iid} (boucle:human)"
}
# ops_plan_publish_board <json> — store the one-line board summary. The board
# NEVER computes it: it prints the stored value, like the cost line.
ops_plan_publish_board() {
  local json="${1:?usage: ops_plan_publish_board <json>}"
  local summary
  declare -F forge_ci_var_set > /dev/null 2>&1 || return 0
  summary="$(jq -r '"\(.sha[0:12])|\(.changed_hosts)|\(.hosts | length)|\(.status)|\(.issues | length)"' "${json}" 2> /dev/null || true)"
  [ -n "${summary}" ] || return 0
  forge_ci_var_set BOUCLE_OPS_PLAN_SUMMARY "${summary}" false false || true
}

# ── The release gate (called by ops-apply) ───────────────────────────────────

# ops_plan_release_skips <tag> — the hosts the release description accepts to
# roll out without a complete plan (`ops-skip: <host>`, one per line).
ops_plan_release_skips() {
  local tag="${1:?usage: ops_plan_release_skips <tag>}"
  declare -F forge_release_body > /dev/null 2>&1 || return 0
  forge_release_body "${tag}" 2> /dev/null \
    | sed -n 's/^[[:space:]]*ops-skip:[[:space:]]*\([^[:space:]]\+\).*$/\1/p' \
    || true
}

# ops_plan_gate <sha> <tag> <target> — exit 0 when the release may proceed.
# No plan for the commit: generate one, publish it, and REFUSE (the human
# re-creates the release after reading it). Incomplete plan: refuse unless
# the release description names every unplanned host with `ops-skip:`.
ops_plan_gate() {
  local sha="${1:?usage: ops_plan_gate <sha> <tag> <target>}"
  local tag="${2:?}"
  local target="${3:?}"
  local plan_json outdir status host missing=0
  local -a skips=()

  outdir="${OPS_KEY_DIR:-$(mktemp -d)}"
  plan_json="${outdir}/stored-plan.json"

  if ! ops_plan_store_get "${sha}" > "${plan_json}" 2> /dev/null || [ ! -s "${plan_json}" ]; then
    echo "[boucle] ops-plan gate: no plan for ${sha} — planning now, applying nothing." >&2
    if ops_plan_generate "${target}" "${sha}" "${outdir}"; then
      ops_plan_publish_plan "${outdir}"
    fi
    echo "[boucle] ops-apply: REFUSED — the release at ${sha} had no plan. The plan was just produced and posted; read it, then re-create the release (or push a new tag) on the same commit." >&2
    return 1
  fi

  status="$(jq -r '.status // "incomplete"' "${plan_json}" 2> /dev/null || echo incomplete)"
  if [ "${status}" = "complete" ]; then
    echo "[boucle] ops-plan gate: plan ${sha} is complete — proceeding."
    return 0
  fi

  while IFS= read -r host; do
    [ -n "${host}" ] && skips+=("${host}")
  done < <(ops_plan_release_skips "${tag}")

  while IFS= read -r host; do
    [ -n "${host}" ] || continue
    if printf '%s\n' "${skips[@]+"${skips[@]}"}" | grep -qxF "${host}"; then
      echo "[boucle] ops-plan gate: ${host} was not planned; the release description accepts it (ops-skip)."
    else
      echo "[boucle] ops-apply: REFUSED — ${host} has no plan at ${sha} and the release description carries no 'ops-skip: ${host}'." >&2
      missing=1
    fi
  done < <(jq -r '.incomplete_hosts[]?' "${plan_json}" 2> /dev/null || true)

  [ "${missing}" -eq 0 ] || return 1
  echo "[boucle] ops-plan gate: incomplete plan accepted by the release description — proceeding."
}

# ── Stage entry point ────────────────────────────────────────────────────────

# ops_plan_publish_plan <outdir> — store, notify, summarise. Separated so the
# release gate can publish a plan it had to produce itself.
ops_plan_publish_plan() {
  local outdir="${1:?usage: ops_plan_publish_plan <outdir>}"
  local json="${outdir}/ops-plan.json"
  local diff="${outdir}/ops-plan.diff"
  local body sha issue rc=0

  [ -s "${json}" ] || return 1
  sha="$(jq -r '.sha' "${json}")"
  body="$(ops_plan_note_body "${json}" "${diff}")"
  printf '%s' "${body}" > "${outdir}/ops-plan.md"

  while IFS= read -r issue; do
    [ -n "${issue}" ] || continue
    ops_plan_post_note "${issue}" "${body}"
  done < <(jq -r '.issues[]?' "${json}" 2> /dev/null || true)

  ops_plan_publish_board "${json}"

  if ! ops_plan_store_put "${sha}" "${json}"; then
    echo "[boucle] ops-plan: WARN — the plan for ${sha} could not be pushed to $(ops_plan_branch); the release gate will have to re-plan." >&2
    rc=1
  fi
  return "${rc}"
}

# boucle_ci_ops_plan — the stage entry point.
boucle_ci_ops_plan() {
  local target="${BOUCLE_OPS_PLAN_TARGET:-production}"
  local inventory playbook sha outdir

  if [ -z "${BOUCLE_OPS_RUNS_ON:-}" ]; then
    echo "[boucle] ops-plan: BOUCLE_OPS_RUNS_ON is empty — the job has no credential-holding runner; refusing." >&2
    ops_plan_escalate "BOUCLE_OPS_RUNS_ON not set" >&2 || true
    return 1
  fi
  # A plan may only dry-run code a human approved. On a tag the planning is
  # the release gate's job (ops-apply calls ops_plan_gate), never this stage.
  if ops_apply_is_tag; then
    echo "[boucle] ops-plan: a tag pipeline never plans on its own — ops-apply's release gate does. Refusing." >&2
    ops_plan_escalate "ops-plan refused: tag pipeline not allowed" >&2 || true
    return 1
  fi

  inventory="$(ops_inventory_path)"
  playbook="${BOUCLE_OPS_PLAYBOOK:-ops/site.yml}"
  sha="$(ops_plan_sha)"

  if [ -z "${sha}" ]; then
    echo "[boucle] ops-plan: could not resolve the planned commit — refusing." >&2
    ops_plan_escalate "could not resolve planned commit" >&2 || true
    return 1
  fi
  if [ ! -f "${inventory}" ]; then
    echo "[boucle] ops-plan: inventory not found: ${inventory} — refusing." >&2
    ops_plan_escalate "inventory not found" >&2 || true
    return 1
  fi
  if [ ! -f "${playbook}" ]; then
    echo "[boucle] ops-plan: playbook not found: ${playbook} — refusing." >&2
    ops_plan_escalate "playbook not found" >&2 || true
    return 1
  fi
  if ! command -v ansible-playbook > /dev/null 2>&1; then
    echo "[boucle] ops-plan: ansible-playbook is not installed on this runner — refusing." >&2
    ops_plan_escalate "ansible-playbook not installed" >&2 || true
    return 1
  fi
  if [ ! -f "$(ops_known_hosts_path)" ]; then
    echo "[boucle] ops-plan: pinned known_hosts not found: $(ops_known_hosts_path) — refusing (never trust an unpinned host)." >&2
    ops_plan_escalate "pinned known_hosts not found" >&2 || true
    return 1
  fi
  if ! ops_key_load; then
    ops_plan_escalate "key load failure" >&2 || true
    return 1
  fi
  outdir="${OPS_KEY_DIR}"

  echo "[boucle] ops-plan: target=${target} sha=${sha} inventory=${inventory} (check mode — nothing is changed)"
  if ! ops_plan_generate "${target}" "${sha}" "${outdir}"; then
    ops_plan_escalate "ops-plan generation failed" >&2 || true
    return 1
  fi
  # The artifacts are collected from the workspace, not from the key dir.
  cp "${outdir}/ops-plan.json" ops-plan.json 2> /dev/null || true
  cp "${outdir}/ops-plan.diff" ops-plan.diff 2> /dev/null || true
  ops_plan_publish_plan "${outdir}" || true
  cp "${outdir}/ops-plan.md" ops-plan.md 2> /dev/null || true

  jq -r '"plan: sha=\(.sha) status=\(.status) changed_hosts=\(.changed_hosts)/\(.hosts | length)"' "${outdir}/ops-plan.json"
}
