#!/usr/bin/env bash
# shellcheck shell=bash
# lib/boucle-ci/ops-posture.sh — the patch-status gate and the baseline
# posture advisories (#475).
#
# Three concerns live here, and every one of them CONSUMES the Fleet snapshot
# the credential-holding `ops-observe` job already produces. Nothing is
# re-collected, and no credential ever reaches an agent job (#191).
#
#   1. The patch-status gate (opt-in). `BOUCLE_OPS_MAX_SECURITY_UPDATES` is
#      the switch: 0 (default) or unset keeps the gate OFF and the observe job
#      byte-identical to #191's behaviour; any positive integer turns it on.
#      When on, every sweep evaluates the snapshot for findings — a host at or
#      above the security-update threshold, a reboot pending longer than
#      `BOUCLE_OPS_MAX_REBOOT_PENDING_DAYS`, failed units — and publishes them
#      as ONE report issue (marker `<!-- boucle:ops-posture v=1 -->`), updated
#      in place, never a new issue per run. The issue carries NO `boucle:*`
#      label: it is a report for a human, exactly like the status board, and
#      the loop never dispatches it. A fix is a rollout — it ships with the
#      next release tag a human cuts, never behind an auto-created issue that
#      would pile up behind the apply gate.
#
#   2. The container-version watch. The engine ships no registry client and
#      holds no registry token: the comparison against upstream is a
#      consumer-declared hook, `BOUCLE_OPS_VERSION_CMD`, run runner-side in
#      the repository checkout with the RUNNING image reference as $1,
#      answering a single integer (releases behind) — anything else reads
#      `unknown`. With no hook every container row reads `unwatched`; the gate
#      never claims a version is current. Renovate watches the repo's pinned
#      references (the recipe lives in LOOP.md); this watch is the part
#      nothing else can do: the drift between the repository and the FLEET.
#
#   3. The baseline posture advisories (consumed by ops-readiness.sh). The
#      probe reads four hardening facts with no privilege at all — unattended
#      security updates, an active firewall, `PermitRootLogin`,
#      `PasswordAuthentication`. Each explicit bad value is an ADVISORY in the
#      readiness note with the exact remediation — never a blocker: boucle
#      never refuses to manage an imperfect host, and `ops-apply` is not gated
#      on any of it. `unknown` (unreadable) stays silent.

# ── Gate configuration ────────────────────────────────────────────────────────

# ops_posture_gate_enabled — the one switch. The gate is on only when
# BOUCLE_OPS_MAX_SECURITY_UPDATES is a positive integer. 0, unset or garbage
# keeps it off: the observe job stays byte-identical to #191's behaviour (AC1).
ops_posture_gate_enabled() {
  local n="${BOUCLE_OPS_MAX_SECURITY_UPDATES:-0}"
  case "${n}" in
    '' | *[!0-9]*) return 1 ;;
  esac
  [ "${n}" -gt 0 ]
}

# ops_posture_security_threshold — the sanitized threshold (an integer; the
# caller gates on ops_posture_gate_enabled first, so 0 never reaches a test).
ops_posture_security_threshold() {
  local n="${BOUCLE_OPS_MAX_SECURITY_UPDATES:-0}"
  case "${n}" in
    '' | *[!0-9]*) n=0 ;;
  esac
  printf '%s\n' "${n}"
}

# ops_posture_reboot_max_days — a reboot pending longer than this is a finding
# (strictly older). Default 7 days. Garbage falls back to the default, never
# to "off" silently: the finding names the value it used.
ops_posture_reboot_max_days() {
  local n="${BOUCLE_OPS_MAX_REBOOT_PENDING_DAYS:-7}"
  case "${n}" in
    '' | *[!0-9]*) n=7 ;;
  esac
  printf '%s\n' "${n}"
}

# ops_posture_versions_max_behind — a container more than this many releases
# behind upstream is a finding (strictly more). Default 0: with the version
# hook present, ANY known lag is a finding. Only consulted when
# BOUCLE_OPS_VERSION_CMD is set.
ops_posture_versions_max_behind() {
  local n="${BOUCLE_OPS_MAX_VERSIONS_BEHIND:-0}"
  case "${n}" in
    '' | *[!0-9]*) n=0 ;;
  esac
  printf '%s\n' "${n}"
}

# ── Fact extraction ───────────────────────────────────────────────────────────

# ops_posture_facts <snapshot_json> — one TSV row per OK host:
#   host <TAB> unattended_updates <TAB> firewall <TAB> permit_root_login <TAB>
#   password_auth
# Values are yes/no/unknown; an unreadable fact is `unknown`, never a
# fabricated answer. Hosts that are not OK carry no facts at all and are
# skipped — the readiness note already carries their diagnosis.
ops_posture_facts() {
  local snapshot="${1:?usage: ops_posture_facts <snapshot_json>}"
  [ -r "${snapshot}" ] || return 0
  jq -r '
    .[]
    | select(.status == "OK")
    | [
        .host,
        (.posture.unattended_updates // "unknown"),
        (.posture.firewall // "unknown"),
        (.posture.permit_root_login // "unknown"),
        (.posture.password_auth // "unknown")
      ]
    | @tsv
  ' "${snapshot}" 2> /dev/null
  return 0
}

# ── Baseline posture advisories (readiness note + operator audit) ─────────────

# ops_posture_remediation <item> — the exact remediation for one posture item.
# These are the commands an operator runs ON THE HOST; boucle never runs them
# (the observe identity is read-only by contract, #191).
ops_posture_remediation() {
  case "${1}" in
    unattended)
      cat << 'EOF'
Install and enable unattended security updates (Debian/Ubuntu):
`sudo apt-get install -y unattended-upgrades && sudo dpkg-reconfigure -plow unattended-upgrades`
EOF
      ;;
    firewall)
      cat << 'EOF'
No known firewall unit (ufw, firewalld, nftables, iptables) is active.
On Debian/Ubuntu: `sudo apt-get install -y ufw && sudo ufw allow OpenSSH && sudo ufw enable`
(or `sudo systemctl enable --now firewalld` on Fedora/RHEL family).
EOF
      ;;
    permit_root_login)
      cat << 'EOF'
Set `PermitRootLogin no` in `/etc/ssh/sshd_config` — and in any
`/etc/ssh/sshd_config.d/*.conf` that overrides it — then reload:
`sudo systemctl reload ssh`
EOF
      ;;
    password_auth)
      cat << 'EOF'
Set `PasswordAuthentication no` in `/etc/ssh/sshd_config` — and in any
`/etc/ssh/sshd_config.d/*.conf` that overrides it — then reload:
`sudo systemctl reload ssh`
EOF
      ;;
  esac
  return 0
}

# ops_posture_items <host> <unattended> <firewall> <permit_root_login>
# <password_auth> — the explicit bad evidence for one host, one `item` per
# line (unattended / firewall / permit_root_login / password_auth). `unknown`
# never yields an item: the advisories stay silent on a fact the probe could
# not read, rather than nagging on noise.
ops_posture_items() {
  local host="${1}" unattended="${2}" firewall="${3}" permit_root="${4}" password_auth="${5}"
  [ "${unattended}" = "no" ] && printf 'unattended\n'
  [ "${firewall}" = "no" ] && printf 'firewall\n'
  [ "${permit_root}" = "yes" ] && printf 'permit_root_login\n'
  [ "${password_auth}" = "yes" ] && printf 'password_auth\n'
  return 0
}

# ops_posture_readiness_section <snapshot_json> — the baseline-posture
# ADVISORY section of the readiness note on stdout; EMPTY when the snapshot
# carries no explicit bad evidence (nothing is appended, the note keeps its
# shape). These are advisories, never blockers: ops-apply is not gated on any
# of them, and boucle never refuses to manage an imperfect host.
ops_posture_readiness_section() {
  local snapshot="${1:-}"
  [ -n "${snapshot}" ] && [ -r "${snapshot}" ] || return 0

  local host unattended firewall permit_root password_auth item out="" items
  while IFS=$'\t' read -r host unattended firewall permit_root password_auth; do
    [ -n "${host}" ] || continue
    items=""
    while IFS= read -r item; do
      [ -n "${item}" ] || continue
      items="${items}- **${item}** — remediation on \`${host}\`:\n\n$(ops_posture_remediation "${item}")\n\n"
    done < <(ops_posture_items "${host}" "${unattended}" "${firewall}" "${permit_root}" "${password_auth}")
    if [ -n "${items}" ]; then
      out="${out}### ${host}\n\n${items}\n"
    fi
  done < <(ops_posture_facts "${snapshot}")

  [ -n "${out}" ] || return 0
  printf '## Baseline posture advisories\n\n'
  printf '**Advisory only — never a blocker.** Boucle never refuses to manage an imperfect host, and `ops-apply` is not gated on any of these facts. They are the posture facts the observe identity can read with no privilege at all; an unreadable fact (`unknown`) stays silent here, it is not an all-clear.\n\n'
  printf '%b' "${out}"
  return 0
}
# ── Patch-status findings (the gate) ──────────────────────────────────────────

# ops_posture_patch_findings <snapshot_json> — one finding per line, TSV
# host <TAB> kind <TAB> detail. Only OK hosts are judged: an UNREACHABLE host
# has no facts to judge, and the readiness note already carries it. The
# security threshold test is the opt-out-safe form from the brief: the gate is
# on only when the threshold is positive, and then `x >= threshold` fires —
# a bare `-ge` against the 0 default would turn the opt-out into the strictest
# setting (0 >= 0 is true).
ops_posture_patch_findings() {
  local snapshot="${1:?usage: ops_posture_patch_findings <snapshot_json>}"
  [ -r "${snapshot}" ] || return 0
  local threshold max_days
  threshold="$(ops_posture_security_threshold)"
  max_days="$(ops_posture_reboot_max_days)"

  local host sec reboot reboot_since failed now age
  now="$(date -u +%s 2> /dev/null || printf '0')"
  while IFS=$'\t' read -r host sec reboot reboot_since failed; do
    [ -n "${host}" ] || continue

    # 1. Pending security updates. "-" is a finding that READS unknown (AC4),
    #    never a fabricated number; an unreadable count is a fact about the
    #    host's package tooling the operator should see.
    if [ "${sec}" = "-" ] || [ -z "${sec}" ]; then
      printf '%s\tsecurity_updates\tunknown — the probe could not read a pending security-update count\n' "${host}"
    elif [ "${sec}" -ge "${threshold}" ] 2> /dev/null; then
      printf '%s\tsecurity_updates\t%s pending security updates (threshold %s)\n' "${host}" "${sec}" "${threshold}"
    fi

    # 2. Reboot pending. The age comes from the probe's timestamp of
    #    /var/run/reboot-required; with no timestamp the age is unknown and
    #    the finding says so — it never invents an age.
    if [ "${reboot}" = "yes" ]; then
      case "${reboot_since}" in
        '' | *[!0-9]*)
          printf '%s\treboot_pending\treboot required, pending age unknown (the probe recorded no timestamp)\n' "${host}"
          ;;
        *)
          if [ "${now}" -gt 0 ] 2> /dev/null; then
            age=$(((now - reboot_since) / 86400))
            if [ "${age}" -gt "${max_days}" ]; then
              printf '%s\treboot_pending\treboot required for %s days (max %s)\n' "${host}" "${age}" "${max_days}"
            fi
          fi
          ;;
      esac
    fi

    # 3. Failed units — the probe already caps the list at 20.
    if [ -n "${failed}" ]; then
      local count
      count="$(printf '%s' "${failed}" | awk -F',' '{print NF}')"
      printf '%s\tfailed_units\t%s failed unit(s): %s\n' "${host}" "${count}" "${failed}"
    fi
  done < <(jq -r '
    .[]
    | select(.status == "OK")
    | [
        .host,
        (.security_updates | tostring),
        (.reboot_required // "no"),
        ((.reboot_since // "-") | tostring),
        ((.failed_units // []) | join(","))
      ]
    | @tsv
  ' "${snapshot}" 2> /dev/null)
  # NOTE on the "-" placeholder above: a TAB is an IFS *whitespace* character,
  # so `IFS=$'\t' read` collapses consecutive tabs and an EMPTY middle field
  # silently shifts every later field left — a host with no reboot timestamp
  # would have its failed units read as the reboot date, and its failed units
  # lost. Never emit an empty middle field into a TSV read this way.
  return 0
}

# ── Container-version watch ───────────────────────────────────────────────────

# ops_posture_version_state <image_ref> — the state for one reference:
# `unwatched` when no hook is declared, else the hook's answer reduced to a
# bare non-negative integer or `unknown`. The hook is consumer-declared
# (BOUCLE_OPS_VERSION_CMD), runs runner-side in the repository checkout and
# receives the RUNNING reference as $1. Its output is never coerced into a
# claim: anything that is not a bare integer reads `unknown`, and the gate
# never claims a version is current (AC5).
ops_posture_version_state() {
  local ref="${1:?usage: ops_posture_version_state <image_ref>}"
  local cmd="${BOUCLE_OPS_VERSION_CMD:-}"
  if [ -z "${cmd}" ]; then
    printf 'unwatched\n'
    return 0
  fi
  local out first
  out="$(sh -c "${cmd}" sh "${ref}" 2> /dev/null || true)"
  first="$(printf '%s\n' "${out}" | head -n 1 | tr -d '[:space:]')"
  case "${first}" in
    '' | *[!0-9]*) printf 'unknown\n' ;;
    *) printf '%s\n' "${first}" ;;
  esac
  return 0
}

# ops_posture_version_rows <snapshot_json> — one TSV row per running
# container of an OK host: host <TAB> container <TAB> image <TAB> state. Each
# UNIQUE reference is asked of the hook once per sweep (a fleet of 40 hosts
# running one image is one hook call, not 40).
ops_posture_version_rows() {
  local snapshot="${1:?usage: ops_posture_version_rows <snapshot_json>}"
  [ -r "${snapshot}" ] || return 0

  local -a refs=()
  local ref r seen state
  while IFS= read -r ref; do
    [ -n "${ref}" ] || continue
    seen=0
    for r in ${refs[@]+"${refs[@]}"}; do
      if [ "${r}" = "${ref}" ]; then
        seen=1
        break
      fi
    done
    if [ "${seen}" -eq 0 ]; then
      refs+=("${ref}")
    fi
  done < <(jq -r '.[] | select(.status == "OK") | .containers[]?.image // empty' "${snapshot}" 2> /dev/null)

  local -A behind=()
  for ref in ${refs[@]+"${refs[@]}"}; do
    behind["${ref}"]="$(ops_posture_version_state "${ref}")"
  done

  local host cname image
  while IFS=$'\t' read -r host cname image; do
    [ -n "${host}" ] || continue
    state="${behind["${image}"]:-unknown}"
    printf '%s\t%s\t%s\t%s\n' "${host}" "${cname}" "${image}" "${state}"
  done < <(jq -r '
    .[]
    | select(.status == "OK")
    | .host as $h
    | .containers[]?
    | [$h, (.name // ""), (.image // "")]
    | @tsv
  ' "${snapshot}" 2> /dev/null)
  return 0
}

# ops_posture_version_findings <version_rows> — the version findings from
# already-computed rows (host <TAB> kind <TAB> detail), a container more than
# BOUCLE_OPS_MAX_VERSIONS_BEHIND releases behind. `unwatched` and `unknown`
# are never findings: the gate claims nothing it cannot prove.
ops_posture_version_findings() {
  local rows="${1:-}"
  [ -n "${rows}" ] || return 0
  local max_behind
  max_behind="$(ops_posture_versions_max_behind)"
  local host cname image state
  while IFS=$'\t' read -r host cname image state; do
    [ -n "${host}" ] || continue
    case "${state}" in
      '' | unwatched | unknown) continue ;;
    esac
    if [ "${state}" -gt "${max_behind}" ] 2> /dev/null; then
      printf '%s\tversion_behind\tcontainer %s (%s) is %s releases behind upstream (max %s)\n' \
        "${host}" "${cname}" "${image}" "${state}" "${max_behind}"
    fi
  done <<< "${rows}"
  return 0
}

# ── The report issue (marker, find-then-create, updated in place) ─────────────

# ops_posture_report_body <findings> <version_rows> — the issue body. Built on
# a heredoc into a file, never passed through jq --arg (multi-line payload
# pitfall of the engine).
ops_posture_report_body() {
  local findings="${1:-}" rows="${2:-}"
  cat << EOF
<!-- boucle:ops-posture v=1 -->
## Fleet patch status

<!-- Generated by bin/boucle-ci ops-observe on $(date -u '+%Y-%m-%dT%H:%M:%SZ' 2> /dev/null || printf 'unknown'). -->
<!-- The posture gate (BOUCLE_OPS_MAX_SECURITY_UPDATES) is ON. This issue is a REPORT for a human — it carries no boucle:* label and the loop never dispatches it. Corrective maintenance ships with the next release tag a human cuts. -->

### Findings

$(if [ -n "${findings}" ]; then
    printf '%s\n' "${findings}" | while IFS=$'\t' read -r host kind detail; do
      [ -n "${host}" ] || continue
      printf -- '- **%s** (%s): %s\n' "${host}" "${kind}" "${detail}"
    done
  else
    printf '_No patch-status findings in this sweep._\n'
  fi)

### Container versions

$(if [ -n "${rows}" ]; then
    printf '| Host | Container | Image | Releases behind |\n|---|---|---|---|\n'
    printf '%s\n' "${rows}" | while IFS=$'\t' read -r host cname image state; do
      [ -n "${host}" ] || continue
      printf '| %s | %s | \`%s\` | %s |\n' "${host}" "${cname}" "${image}" "${state}"
    done
  else
    printf '_No running containers observed._\n'
  fi)

<!-- Hook contract: BOUCLE_OPS_VERSION_CMD answers one integer per running reference (releases behind upstream); $(unwatched) = no hook declared, $(unknown) = the hook did not answer a bare integer. Renovate watches the repo pins — see LOOP.md §Ops consumer. -->
EOF
  return 0
}

# ops_posture_report_issue — find-then-create idempotence, exactly the shape of
# the status board (bin/forge/common.sh forge_issue_list_all): ONE issue,
# marker in the body, updated in place when the body changes, created when
# absent. NO boucle:* label is ever applied (the loop never dispatches a
# report). A forge outage degrades to WARN — the gate is advisory and must
# never fail the observe job.
ops_posture_report_issue() {
  local findings="${1:-}" rows="${2:-}"
  local body_file existing body iid desc
  body_file="$(mktemp "${TMPDIR:-/tmp}/boucle-ops-posture-body.XXXXXX")" || {
    echo "[boucle] ops-posture: WARN cannot stage the report body (mktemp) — reporting inline only." >&2
    return 0
  }
  trap 'rm -f "${body_file}"' RETURN
  ops_posture_report_body "${findings}" "${rows}" > "${body_file}"

  if ! type forge_issue_list_all > /dev/null 2>&1 || ! type forge_issue_create > /dev/null 2>&1; then
    echo "[boucle] ops-posture: WARN the forge helpers are not loaded — posture report skipped (advisory)." >&2
    return 0
  fi

  existing="$(forge_issue_list_all opened 2> /dev/null || printf '[]')"
  iid=""
  case "${existing}" in
    '['*']')
      iid="$(printf '%s' "${existing}" | jq -r '
        [ .[] | select(((.body // .description // "") | contains("<!-- boucle:ops-posture v=1 -->"))) | (.iid // .number) ][0] // empty
      ' 2> /dev/null || true)"
      ;;
  esac

  if [ -n "${iid}" ]; then
    desc="$(forge_issue_get "${iid}" 2> /dev/null | jq -r '.description // .body // ""' 2> /dev/null || true)"
    if [ "${desc}" = "$(cat "${body_file}")" ]; then
      echo "[boucle] ops-posture: report issue #${iid} is already current — nothing to update."
      return 0
    fi
    if type forge_issue_update > /dev/null 2>&1; then
      forge_issue_update "${iid}" "description" "$(cat "${body_file}")" || true
      echo "[boucle] ops-posture: report issue #${iid} updated in place."
    else
      echo "[boucle] ops-posture: WARN forge_issue_update is unavailable — issue #${iid} left stale." >&2
    fi
    return 0
  fi

  local title
  title="$(printf '%s' 'Fleet patch status — posture report' | sed 's/[[:space:]]*$//')"
  if type forge_issue_create > /dev/null 2>&1; then
    local new_iid
    new_iid="$(forge_issue_create "${title}" "$(cat "${body_file}")" 2> /dev/null || true)"
    if [ -n "${new_iid}" ]; then
      echo "[boucle] ops-posture: posture report issue created (#${new_iid})."
    else
      echo "[boucle] ops-posture: WARN the report issue could not be created — the findings stay in the job log (advisory)." >&2
    fi
  fi
  return 0
}

# ── The gate entry (called from ops-observe, advisory only) ───────────────────

# ops_posture_gate <snapshot_json> — evaluate the snapshot and publish the
# report. NEVER fails the caller: every problem is a WARN line. The gate only
# runs when the opt-in switch is on (AC1).
ops_posture_gate() {
  local snapshot="${1:-}"
  ops_posture_gate_enabled || return 0
  [ -n "${snapshot}" ] && [ -r "${snapshot}" ] || return 0

  local findings rows
  findings="$(ops_posture_patch_findings "${snapshot}")"
  rows="$(ops_posture_version_rows "${snapshot}")"
  local version_findings
  version_findings="$(ops_posture_version_findings "${rows}")"

  local n_findings=0
  if [ -n "${findings}${version_findings}" ]; then
    n_findings="$(printf '%s\n%s' "${findings}" "${version_findings}" | grep -c '[^[:space:]]' || true)"
    case "${n_findings}" in
      '' | *[!0-9]*) n_findings=0 ;;
    esac
  fi

  # No findings AND no earlier report: nothing happens (the gate is silent
  # until it has something to say).
  local existing_iid=""
  if [ "${n_findings}" -eq 0 ]; then
    if type forge_issue_list_all > /dev/null 2>&1; then
      local existing
      existing="$(forge_issue_list_all opened 2> /dev/null || printf '[]')"
      case "${existing}" in
        '['*']')
          existing_iid="$(printf '%s' "${existing}" | jq -r '
            [ .[] | select(((.body // .description // "") | contains("<!-- boucle:ops-posture v=1 -->"))) | (.iid // .number) ][0] // empty
          ' 2> /dev/null || true)"
          ;;
      esac
    fi
    if [ -z "${existing_iid}" ]; then
      echo "[boucle] ops-posture: no patch-status findings — no report issue."
      return 0
    fi
    # Findings cleared: rewrite the report so it stops telling stale findings.
    ops_posture_report_issue "" ""
    return 0
  fi

  echo "[boucle] ops-posture: ${n_findings} patch-status finding(s) in this sweep."
  if [ -n "${version_findings}" ]; then
    findings="$(printf '%s\n%s' "${findings}" "${version_findings}")"
  fi
  ops_posture_report_issue "${findings}" "${rows}"
  return 0
}

# ── Operator-facing audit (bin/doctor --audit, bin/setup) ─────────────────────

# ops_posture_audit_findings — TSV severity <TAB> title <TAB> remedy lines.
# ADVISORY only, never a blocker: the posture facts are not a management
# precondition. Reads the last Fleet snapshot when the workspace carries one;
# otherwise points at the sweep that will produce one.
ops_posture_audit_findings() {
  local snapshot="${BOUCLE_WORKSPACE:-.}/ops-snapshot.json"
  if [ ! -r "${snapshot}" ]; then
    printf '%s\t%s\t%s\n' \
      "ADVISORY" \
      "No fleet snapshot yet — posture advisories appear after the first ops-observe sweep" \
      "The ops lane publishes its Fleet snapshot from the ops-observe job; run it (or wait for the scheduled sweep) and re-run bin/doctor --audit."
    return 0
  fi

  local host unattended firewall permit_root password_auth item count
  count=0
  while IFS=$'\t' read -r host unattended firewall permit_root password_auth; do
    [ -n "${host}" ] || continue
    for item in $(ops_posture_items "${host}" "${unattended}" "${firewall}" "${permit_root}" "${password_auth}"); do
      printf '%s\t%s\t%s\n' \
        "ADVISORY" \
        "Host ${host}: posture item '${item}' (advisory only)" \
        "$(ops_posture_remediation "${item}" | tr '\n' ' ')"
      count=$((count + 1))
    done
  done < <(ops_posture_facts "${snapshot}")

  if [ "${count}" -eq 0 ]; then
    printf '%s\t%s\t%s\n' \
      "ADVISORY" \
      "Baseline posture: no explicit bad evidence in the last snapshot" \
      "Advisories fire on explicit bad facts only; an unreadable fact stays silent, so re-run ops-observe after fixing hosts."
  fi
  return 0
}

# ops_posture_print_checklist — human-facing per-host checklist for bin/setup.
# Never fails: setup prints and moves on.
ops_posture_print_checklist() {
  echo ""
  echo "Baseline posture checklist (advisory — never a setup blocker):"
  local findings
  findings="$(ops_posture_audit_findings 2> /dev/null || true)"
  if [ -z "${findings}" ]; then
    echo "  (nothing to report)"
    return 0
  fi
  local severity title remedy
  while IFS=$'\t' read -r severity title remedy; do
    [ -n "${title}" ] || continue
    echo "  [${severity}] ${title}"
    echo "           → ${remedy}"
  done <<< "${findings}"
  return 0
}
