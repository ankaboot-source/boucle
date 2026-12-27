# shellcheck shell=bash
# shellcheck disable=SC2154,SC2250
# NOTE: no shebang — this file is sourced, not executed.
# lib/boucle-ci/gates.sh — shared gate functions, sourced by:
#   - lib/boucle-ci/dispatch.sh (defines check_sibling_gate inside boucle_ci_dispatch)
#   - lib/boucle-ci/catchup.sh  (defines maybe_unblock_dependents inside boucle_ci_catchup)
#   - lib/boucle-ci/e2e.sh      (defines maybe_unblock_dependents inside boucle_ci_e2e)
#   - .gitlab-ci.yml inline jobs (sourced directly, top-level scope)
# This file is the SINGLE source of truth for these functions. The nested
# copies in dispatch.sh/catchup.sh/e2e.sh and the inline copies in
# .gitlab-ci.yml are replaced by `source` of this file.

# ── Sibling serialization gate (a priori, no file manifest) ───────
# Two sub-issues of the SAME parent are executed SERIALLY: while one
# sibling is active (working/review/approval/merging — any state that
# has not reached done/closed), the others stay boucle:blocked. This
# prevents the most frequent class of merge conflicts — two issues of
# the same domain touching the same components with diverging amendment
# choices (consumer 2026-08: siblings #69/#71 diverged on
# RightToResistBlock.astro and the merger escalated). Costs only
# sibling parallelism; unrelated issues stay fully parallel. The unblock
# happens when a sibling reaches done/closed (maybe_unblock_dependents).
check_sibling_gate() {
  local iid="$1"
  local data parent_iid
  data=$(forge_issue_get "$iid" \
    | jq -r '.description // empty' 2> /dev/null || echo "")
  [ -z "$data" ] && return 0 # can't read → don't block (fail open)
  parent_iid=$(echo "$data" \
    | awk '/^## Parent issue[[:space:]]*$/{f=1;next}/^## /{f=0}f' \
    | grep -oE '#[0-9]+' | head -1 | tr -d '#')
  [ -z "$parent_iid" ] && return 0 # not a sub-issue → no siblings
  local children active_sib
  children=$(get_work_item_children "$parent_iid" 2> /dev/null || echo "[]")
  if [ -z "$children" ] || [ "$children" = "[]" ]; then
    return 0 # no children resolvable → fail open
  fi
  # A sibling is "active" if it is open, is not this issue, and does NOT
  # carry boucle:done / boucle:human (done = merged/closed work; human =
  # parked on the human, not competing for the same files).
  active_sib=$(echo "$children" | jq -r --arg self "$iid" '
    [.[] | select((.iid | tostring) != $self)
           | select(.state == "opened")] | .[0].iid // empty' 2> /dev/null)
  if [ -n "$active_sib" ]; then
    # Check the sibling's labels: only block on ACTIVE work states.
    local sib_labels
    sib_labels=$(forge_issue_labels_get "$active_sib" 2> /dev/null || echo "")
    case ",$sib_labels," in
      *",boucle:working,"* | *",boucle:review,"* | *",boucle:approval,"* | *",boucle:merging,"* | *",boucle:blocked,"*)
        echo "[boucle] #$iid blocked — sibling #$active_sib is active (labels: $sib_labels)"
        set_boucle_label "$iid" "boucle:blocked" "boucle::status::bot"
        local sib_body
        sib_body=$(printf '⏳ Serialized sibling sub-issue #%s is still active (working/review/approval). This issue will start automatically once the sibling reaches done/closed — sibling issues share the same domain, so they run one at a time to avoid merge conflicts.\n\n<!-- boucle:sibling-blocked v=1 sib=%s -->' "$active_sib" "$active_sib")
        forge_issue_note "$iid" "$sib_body"
        return 1
        ;;
    esac
  fi
  return 0
}

# ── File-impact gate (MR 1 — declared marker) ────────────────────────
# Before a worker starts, compare the files its issue claims (via the
# `<!-- boucle:files v=1 paths=... -->` marker note) against the files
# claimed by in-flight issues (working/review/approval/merging). If
# overlapping, DEFER the worker (boucle:blocked) until the claim is
# released. Prevents parallel workers editing the same files from
# conflicting at rebase/merge (consumer 2026-08: siblings #69/#71
# diverged on RightToResistBlock.astro and the merger escalated).
#
# Fail-open everywhere: disabled (BOUCLE_FILE_GATE=false), missing own
# marker, missing other marker, forge API error → return 0 (pass). A
# flaky forge/git must never block the loop (CONTEXT.md §7).
check_file_gate() {
  local iid="$1"
  # Disabled → fail-open (legacy behavior).
  if [ "${BOUCLE_FILE_GATE:-true}" = "false" ]; then
    return 0
  fi
  # Read own latest files-marker. Absent → no claim → pass (fail-open).
  local own_notes own_paths
  own_notes=$(forge_issue_notes "$iid" 2> /dev/null || echo "[]")
  own_paths=$(parse_files_marker "$own_notes")
  [ -z "$own_paths" ] && return 0
  # List active issues (open, labeled working/review/approval/merging).
  # Exclude self. Build the in-flight claim map.
  local active_iids active_iid active_notes active_paths overlap
  active_iids=$(forge_issue_list_by_label "boucle:working,boucle:review,boucle:approval,boucle:merging" opened 2> /dev/null \
    | jq -r --arg self "$iid" '[.[] | select((.iid // .number | tostring) != $self) | .iid // .number] | join(" ")' 2> /dev/null || echo "")
  [ -z "$active_iids" ] && return 0
  for active_iid in $active_iids; do
    active_notes=$(forge_issue_notes "$active_iid" 2> /dev/null || echo "[]")
    active_paths=$(parse_files_marker "$active_notes")
    [ -z "$active_paths" ] && continue
    # Intersect own_paths with active_paths (exact match, normalized).
    # NOTE: `sort` (NOT `sort -u`) — we need duplicates to survive so
    # `uniq -d` can find the overlap. `sort -u` dedupes first and the gate
    # never blocks (the bug fix-8 surfaced: the gate was inert).
    overlap=$(printf '%s\n%s\n' "$own_paths" "$active_paths" \
      | tr ',' '\n' | sed 's|^\./||' | sort \
      | uniq -d | paste -sd, -)
    if [ -n "$overlap" ]; then
      echo "[boucle] #$iid blocked — file overlap with #$active_iid ($overlap)"
      set_boucle_label "$iid" "boucle:blocked" "boucle::status::bot"
      local block_body
      block_body=$(printf '⏳ Blocked on file overlap with #%s (%s). The worker will start once #%s reaches done/closed.\n\n<!-- boucle:file-blocked v=1 on=%s paths=%s -->' "$active_iid" "$overlap" "$active_iid" "$active_iid" "$overlap")
      forge_issue_note "$iid" "$block_body"
      return 1
    fi
  done
  return 0
}

# ── Diagram gate (deterministic — LESSONS.yml #104) ──────────────────────
# Before a spec pauses for human approval, verify that a spec declaring
# structural impacts (architecture, data-model, process, state-machine,
# data-flow, deployment) in its `## Metadata` section actually includes the
# required `## Diagram` section with a Mermaid fence AND a
# `<!-- boucle:diagram v=1 types=... -->` marker. A mismatch re-triggers
# triage (sets boucle:triage so the doctor picks it up and the triage agent
# adds the missing diagram).
#
# Complexity gate: the diagram is required ONLY when the issue is Size M
# or L. A Size S issue with a structural kind is probably trivial (a
# one-liner, a single-field rename) — forcing a diagram is noise. The
# size is passed as the 3rd argument by the caller (triage.sh already
# parses it from ## Metadata).
#
# Fail-open everywhere: missing impacts marker, missing/unknown size,
# forge API error → return 0 (pass). A flaky forge must never block the
# loop (CONTEXT.md §7). The comment body is passed as an argument —
# NEVER re-fetched from the forge.
check_diagram_gate() {
  local iid="$1" comment_body="$2" size="${3:-}"
  # Extract kinds from the impacts marker in the comment body.
  local kinds
  kinds=$(printf '%s' "$comment_body" \
    | grep -oE 'kinds=[^ >]+' | head -1 | cut -d= -f2)
  [ -z "$kinds" ] && return 0 # no impacts declared → nothing to check (fail-open)
  local structural=" architecture data-model process state-machine data-flow deployment "
  # kinds=none → a diagram marker would be padding noise. Warn, do NOT block.
  if echo ",$kinds," | grep -q ",none,"; then
    if printf '%s' "$comment_body" | grep -q '<!-- boucle:diagram v=1'; then
      echo "[boucle] WARN: #$iid declares kinds=none but includes a diagram marker — padding noise, not blocking"
    fi
    return 0
  fi
  # Visual-only impacts → diagram not required.
  local has_structural=false k
  for k in $structural; do
    if echo ",$kinds," | grep -q ",$k,"; then
      has_structural=true
      break
    fi
  done
  [ "$has_structural" = "false" ] && return 0
  # Complexity gate: Size S → diagram not required (trivial issue).
  # Unknown/empty size → fail-open (do not block on a parse gap).
  case "$size" in
    S) return 0 ;;
    M | L) ;;      # proceed to the diagram check
    *) return 0 ;; # unknown/empty → fail-open
  esac
  # Structural impact declared + Size M/L → diagram marker MUST be present.
  if ! printf '%s' "$comment_body" | grep -q '<!-- boucle:diagram v=1'; then
    echo "[boucle] #$iid blocked — spec declares structural impacts ($kinds, Size $size) but is missing the required ## Diagram section"
    set_boucle_label "$iid" "boucle:triage" "boucle::status::bot"
    local block_body
    block_body=$(printf '⚠️ This spec declares structural impacts (%s, Size %s) but is missing the required `## Diagram` section. Triage has been re-triggered to add the diagram — re-read your previous spec in the Prior discussion and add ONLY the missing `## Diagram` section, do NOT re-analyze from scratch. The spec will be re-posted for approval once the diagram is present.\n\n<!-- boucle:diagram-missing v=1 kinds=%s -->' "$kinds" "$size" "$kinds")
    forge_issue_note "$iid" "$block_body"
    return 1
  fi
  return 0
}

# ── Diagram syntax gate (deterministic — LESSONS.yml #109) ───────────────
# The diagram gate above proves a diagram is PRESENT. It says nothing about
# whether the forge can render it: a real spec shipped a `## Diagram`
# section with a valid marker and an erDiagram the Mermaid parser rejects
# (`string file src/content/open-source/open-source.md` — a bare path where
# the grammar allows only `type name [PK|FK|UK] ["comment"]`), so the human
# was asked to approve a spec whose diagram rendered as an error box.
#
# "Looks right to the agent that wrote it" is not a check. This gate runs
# a Mermaid parser that gives the forge's own verdict (bin/check-mermaid)
# over every ```mermaid fence in the comment and blocks on a parse error,
# exactly the way the file and diagram gates block on a marker mismatch.
#
# Fail-open on infrastructure, fail-closed on content:
#   - no fence in the comment, gate disabled, checker missing, parser
#     unavailable (exit 3: no merman-cli, no network) → return 0
#   - a fence the parser REJECTS (exit 1) → block + re-trigger triage
#
# Retry bound: unlike the missing-diagram gate, a syntax error can be one
# the agent is unable to fix, and an unbounded re-triage would spin the
# loop. After BOUCLE_DIAGRAM_SYNTAX_MAX_RETRIES failed rounds the gate
# hands the spec to the human with the errors attached instead of looping.
# The comment body is passed as an argument — NEVER re-fetched from the forge.
check_diagram_syntax_gate() {
  local iid="$1" comment_body="$2"
  [ "${BOUCLE_DIAGRAM_SYNTAX_GATE:-true}" = "true" ] || return 0
  # No Mermaid fence → nothing to parse (a spec with no diagram is the
  # missing-diagram gate's business, not this one).
  printf '%s' "$comment_body" | grep -q '```mermaid' || return 0
  local checker="${BOUCLE_HOME:-.}/bin/check-mermaid"
  if [ ! -x "$checker" ]; then
    echo "[boucle] WARN: #$iid — $checker not executable, skipping the diagram syntax check"
    return 0
  fi
  local tmp status output
  tmp=$(mktemp "${TMPDIR:-/tmp}/boucle-diagram-$iid.XXXXXX") || return 0
  printf '%s\n' "$comment_body" > "$tmp"
  status=0
  output=$("$checker" "$tmp" 2>&1) || status=$?
  rm -f "$tmp"
  case "$status" in
    0)
      echo "[boucle] #$iid — diagram syntax OK"
      return 0
      ;;
    1) ;; # invalid → handled below
    *)
      echo "[boucle] WARN: #$iid — diagram syntax check unavailable (exit $status), not blocking"
      return 0
      ;;
  esac
  # Report the FAIL lines only, with the temp path rewritten to something
  # the human can act on. The line number is the line of the fence body
  # inside the spec comment.
  local errors
  errors=$(printf '%s\n' "$output" | grep '^FAIL ' \
    | sed "s|$tmp|spec comment|g" | head -10)
  [ -z "$errors" ] && return 0 # exit 1 with no FAIL line → nothing to report
  # How many rounds has this already cost?
  local attempts max
  max="${BOUCLE_DIAGRAM_SYNTAX_MAX_RETRIES:-2}"
  attempts=$(forge_issue_notes "$iid" 2> /dev/null \
    | jq -r '[.[] | select(.body | contains("<!-- boucle:diagram-invalid v=1"))] | length' \
      2> /dev/null || echo 0)
  case "$attempts" in
    '' | *[!0-9]*) attempts=0 ;;
  esac
  if [ "$attempts" -ge "$max" ] 2> /dev/null; then
    echo "[boucle] WARN: #$iid — diagram still invalid after $attempts round(s), handing the spec to the human"
    local exhausted_body
    exhausted_body=$(printf '⚠️ The Mermaid diagram in this spec is still invalid after %s triage round(s), so the spec is going to you as-is rather than looping. The forge will render the `## Diagram` section as an error box until it is fixed:\n\n```\n%s\n```\n\n<!-- boucle:diagram-invalid v=1 state=exhausted rounds=%s -->' "$attempts" "$errors" "$attempts")
    forge_issue_note "$iid" "$exhausted_body"
    return 0
  fi
  echo "[boucle] #$iid blocked — the spec's Mermaid diagram does not parse"
  set_boucle_label "$iid" "boucle:triage" "boucle::status::bot"
  local block_body
  block_body=$(printf '⚠️ The Mermaid diagram in this spec does not parse, so the forge renders it as an error box instead of a diagram. Triage has been re-triggered to fix it — re-read your previous spec in the Prior discussion and fix ONLY the `## Diagram` section, do NOT re-analyze from scratch.\n\n```\n%s\n```\n\nLine numbers are counted from the first line of the Mermaid fence. See `templates/diagram-theme.md` § Syntax rules for the grammar traps that produce these errors.\n\n<!-- boucle:diagram-invalid v=1 rounds=%s -->' "$errors" "$attempts")
  forge_issue_note "$iid" "$block_body"
  return 1
}

# ── Preview gate (deterministic — LESSONS.yml #104) ──────────────────────
# Before a spec pauses for human approval, verify that a spec declaring
# visual impacts (ui, ux, design) in its `## Metadata` section actually has
# a `preview.html` AND a non-empty `RENDER_REQUEST` in
# `.boucle-state/<iid>/`. A mismatch re-triggers triage (sets boucle:triage
# so the doctor picks it up and the triage agent adds the missing preview).
#
# Complexity gate: the preview is required ONLY when the issue is Size M
# or L. A Size S UI tweak (a button label, a color swap) does not need a
# full mockup. The size is passed as the 3rd argument by the caller.
#
# Fail-open everywhere: missing impacts marker, missing/unknown size,
# forge API error → return 0 (pass). A flaky forge must never block the
# loop (CONTEXT.md §7). The comment body is passed as an argument —
# NEVER re-fetched from the forge.
check_preview_gate() {
  local iid="$1" comment_body="$2" size="${3:-}"
  # Extract kinds from the impacts marker in the comment body.
  local kinds
  kinds=$(printf '%s' "$comment_body" \
    | grep -oE 'kinds=[^ >]+' | head -1 | cut -d= -f2)
  [ -z "$kinds" ] && return 0 # no impacts declared → nothing to check (fail-open)
  local visual=" ui ux design "
  # kinds=none → preview files would be padding noise. Warn, do NOT block.
  if echo ",$kinds," | grep -q ",none,"; then
    if [ -f ".boucle-state/$iid/preview.html" ] || [ -s ".boucle-state/$iid/RENDER_REQUEST" ]; then
      echo "[boucle] WARN: #$iid declares kinds=none but has preview artifacts — padding noise, not blocking"
    fi
    return 0
  fi
  # Structural-only impacts → preview not required.
  local has_visual=false k
  for k in $visual; do
    if echo ",$kinds," | grep -q ",$k,"; then
      has_visual=true
      break
    fi
  done
  [ "$has_visual" = "false" ] && return 0
  # Complexity gate: Size S → preview not required (trivial UI tweak).
  # Unknown/empty size → fail-open (do not block on a parse gap).
  case "$size" in
    S) return 0 ;;
    M | L) ;;      # proceed to the preview check
    *) return 0 ;; # unknown/empty → fail-open
  esac
  # Visual impact declared + Size M/L → preview.html AND non-empty RENDER_REQUEST MUST exist.
  if [ ! -f ".boucle-state/$iid/preview.html" ] || [ ! -s ".boucle-state/$iid/RENDER_REQUEST" ]; then
    echo "[boucle] #$iid blocked — spec declares visual impacts ($kinds, Size $size) but is missing the required preview.html / RENDER_REQUEST"
    set_boucle_label "$iid" "boucle:triage" "boucle::status::bot"
    local block_body
    block_body=$(printf '⚠️ This spec declares visual impacts (%s, Size %s) but is missing the required `preview.html` / `RENDER_REQUEST`. Triage has been re-triggered to add the preview — re-read your previous spec in the Prior discussion and add ONLY the missing preview files, do NOT re-analyze from scratch. The spec will be re-posted for approval once the preview is present.\n\n<!-- boucle:preview-missing v=1 kinds=%s -->' "$kinds" "$size" "$kinds")
    forge_issue_note "$iid" "$block_body"
    return 1
  fi
  return 0
}

# When a sub-issue closes, check whether any sibling sub-issues were
# blocked waiting on it. For each blocked sibling whose deps are NOW all
# closed, flip boucle:blocked → boucle:todo and trigger the worker.
# Symmetric to maybe_close_parent (lesson #49 — unblock via a symmetric
# maybe_unblock_dependents(), NOT via the doctor's capacity scan).
maybe_unblock_dependents() {
  local closed_iid="$1"
  local closed_data parent_iid
  closed_data=$(forge_issue_get "$closed_iid") || {
    echo "maybe_unblock_dependents: can't fetch #$closed_iid — skipping."
    return 0
  }
  parent_iid=$(echo "$closed_data" | jq -r '.description // empty' | awk '/^## Parent issue[[:space:]]*$/{f=1;next}/^## /{f=0}f' | grep -oE '#[0-9]+' | head -1 | tr -d '#')
  if [ -z "$parent_iid" ]; then
    return 0 # not a sub-issue → no dependents
  fi
  # Find siblings via the same 3-tier fallback as maybe_close_parent.
  local children_data sibling_iids
  children_data=$(get_work_item_children "$parent_iid")
  sibling_iids=$(echo "$children_data" | jq -r '[.[].iid] | join(",")' 2> /dev/null)
  if [ -z "$sibling_iids" ]; then
    local parent_notes
    parent_notes=$(forge_issue_notes "$parent_iid") || return 0
    sibling_iids=$(echo "$parent_notes" | jq -r '[.[] | select(.body | contains("<!-- boucle:split-parent"))] | first | .body // empty' | grep -oE 'iids=[0-9,]+' | cut -d= -f2)
    if [ -z "$sibling_iids" ]; then
      local links_data
      links_data=$(forge_issue_links "$parent_iid")
      sibling_iids=$(echo "$links_data" | jq -r '[.[] | select(.iid != null) | .iid] | join(",")')
      [ -z "$sibling_iids" ] && return 0
    fi
  fi
  # For each sibling, check if it's boucle:blocked AND its deps include
  # the just-closed IID AND all its deps are now closed.
  local sib_iid sib_data sib_labels sib_desc sib_deps all_closed dep_iid dep_state
  for sib_iid in $(echo "$sibling_iids" | tr ',' ' '); do
    [ "$sib_iid" = "$closed_iid" ] && continue
    sib_data=$(forge_issue_get "$sib_iid") || continue
    sib_labels=$(echo "$sib_data" | jq -r '.labels | map(if type == "string" then . else .name end) | join(",")' 2> /dev/null)
    echo "$sib_labels" | grep -q "boucle:blocked" || continue
    sib_desc=$(echo "$sib_data" | jq -r '.description // empty' 2> /dev/null)
    sib_deps=$(parse_depends_on "$sib_desc")
    # ── Sibling-serialization unblock (a priori gate) ──────────────
    # A sibling blocked by the serialization gate carries a note with
    # `<!-- boucle:sibling-blocked v=1 sib=<active_iid> -->`. When that
    # active sibling reaches done/closed, unblock the waiting sibling —
    # BUT only if no OTHER sibling is still active (serialization: one
    # sibling at a time, per domain).
    local sib_notes sib_blocker active_other
    sib_blocker=""
    sib_notes=$(forge_issue_notes "$sib_iid" 2> /dev/null || echo "[]")
    sib_blocker=$(echo "$sib_notes" \
      | jq -r '[.[] | select(.body | contains("<!-- boucle:sibling-blocked"))] | last | .body // empty' 2> /dev/null \
      | grep -oE 'sib=[0-9]+' | head -1 | cut -d= -f2)
    if [ -n "$sib_blocker" ] && [ "$sib_blocker" = "$closed_iid" ]; then
      # Only unblock if no other sibling is in an active work state.
      active_other=$(echo "$children_data" | jq -r --arg self "$sib_iid" --arg closed "$closed_iid" '
        [.[] | select((.iid | tostring) != $self and (.iid | tostring) != $closed)
               | select(.state == "opened")] | .[0].iid // empty' 2> /dev/null)
      if [ -z "$active_other" ]; then
        echo "maybe_unblock_dependents: #$sib_iid unblocked (serialized sibling #$closed_iid done, no other sibling active)"
        set_boucle_label "$sib_iid" "boucle:todo" "boucle::status::bot"
        local unblock_body
        unblock_body=$(printf '✅ Sibling #%s done — worker starting.\n\n<!-- boucle:unblocked v=1 by=%s -->' "$closed_iid" "$closed_iid")
        forge_issue_note "$sib_iid" "$unblock_body"
        if ! issue_has_active_pipeline "$sib_iid"; then
          chain_to_role "$sib_iid" "worker"
        fi
        continue
      fi
    fi
    # ── File-conflict unblock (F4 — direct unblock, no full-gate re-run) ─
    # A sibling blocked by the file gate carries a note with
    # `<!-- boucle:file-blocked v=1 on=N paths=... -->`. When the blocking
    # issue #N reaches done/closed, unblock the waiting issue directly —
    # the next dispatch attempt re-runs check_file_gate to catch a second
    # blocker (F4 simplification: no O(blocked × active) re-evaluation here).
    local file_blocker
    file_blocker=$(echo "$sib_notes" 2> /dev/null \
      | jq -r '[.[] | select(.body | contains("<!-- boucle:file-blocked"))] | last | .body // empty' 2> /dev/null \
      | grep -oE 'on=[0-9]+' | head -1 | cut -d= -f2)
    if [ -n "$file_blocker" ] && [ "$file_blocker" = "$closed_iid" ]; then
      echo "maybe_unblock_dependents: #$sib_iid unblocked (file overlap with #$closed_iid cleared)"
      set_boucle_label "$sib_iid" "boucle:todo" "boucle::status::bot"
      local unblock_body
      unblock_body=$(printf '✅ File overlap with #%s cleared — worker starting.\n\n<!-- boucle:unblocked v=1 by=%s -->' "$closed_iid" "$closed_iid")
      forge_issue_note "$sib_iid" "$unblock_body"
      if ! issue_has_active_pipeline "$sib_iid"; then
        chain_to_role "$sib_iid" "worker"
      fi
      continue
    fi
    [ -z "$sib_deps" ] && continue
    # Does this sibling depend on the just-closed IID?
    echo ",$sib_deps," | grep -q ",$closed_iid," || continue
    # Are ALL deps now closed?
    all_closed=true
    for dep_iid in $(echo "$sib_deps" | tr ',' ' '); do
      dep_state=$(forge_issue_get "$dep_iid" | jq -r '.state // "unknown"' 2> /dev/null || echo "unknown")
      if [ "$dep_state" != "closed" ]; then
        all_closed=false
        break
      fi
    done
    if [ "$all_closed" = "true" ]; then
      echo "maybe_unblock_dependents: #$sib_iid deps all closed — unblocking"
      set_boucle_label "$sib_iid" "boucle:todo" "boucle::status::bot"
      local unblock_body
      unblock_body=$(printf '✅ Dependencies satisfied — worker starting.\n\n<!-- boucle:unblocked v=1 by=%s -->' "$closed_iid")
      forge_issue_note "$sib_iid" "$unblock_body"
      if ! issue_has_active_pipeline "$sib_iid"; then
        chain_to_role "$sib_iid" "worker"
      fi
    fi
  done
}
