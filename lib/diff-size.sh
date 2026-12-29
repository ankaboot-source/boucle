# shellcheck shell=bash
# shellcheck disable=SC2154,SC2250
# NOTE: no shebang — this file is sourced, not executed.
# lib/diff-size.sh — mechanical diff-size limit (#345).
#
# The reviewer agent cannot judge the size of a diff reliably ("Scope
# discipline" is an opinion). This file is the deterministic side: count
# changed lines on a worker branch with `git diff --numstat` (three-dot,
# merge-base semantics), exclude generated files by glob, compare to
# BOUCLE_MAX_DIFF_LINES, and on overflow post a machine note and route the
# issue back to triage so the spec is split — the reviewer never runs.
#
# PURE helpers take their base/head/exclude arguments so bin/diff-size and
# the test suite can call them without the CI environment. The gate itself
# (`boucle_diff_size_gate`) talks to the forge through the shared helpers
# (forge_issue_notes, forge_issue_note, set_boucle_label, chain_to_role).
#
# Defaults:
#   BOUCLE_MAX_DIFF_LINES     0 (disabled — behaviour strictly unchanged)
#   BOUCLE_MAX_DIFF_EXCLUDE   lockfiles + generated output; override to
#                             replace the list, "none"/"off" to exclude
#                             nothing. Matched against the relative path
#                             AND the basename.
# Binary files count 0 lines (git --numstat reports "-" for them).

BOUCLE_DIFF_SIZE_DEFAULT_EXCLUDE="package-lock.json,yarn.lock,pnpm-lock.yaml,*.min.js,*.lock"

# boucle_diff_size_exclude_list
#   Echo the active comma-separated exclude list. Unset/empty falls back
#   to the default; "none"/"off" (any case) produces an empty list.
boucle_diff_size_exclude_list() {
  local list="${BOUCLE_MAX_DIFF_EXCLUDE-}"
  if [ -z "$list" ]; then
    printf '%s\n' "$BOUCLE_DIFF_SIZE_DEFAULT_EXCLUDE"
    return 0
  fi
  case "$(printf '%s' "$list" | tr '[:upper:]' '[:lower:]')" in
    none | off)
      printf '\n'
      ;;
    *)
      printf '%s\n' "$list"
      ;;
  esac
}

# boucle_diff_size_excluded <path> [exclude_list]
#   Exit 0 when <path> matches an exclude glob, 1 otherwise. A pattern
#   matches the full relative path or the basename, so `*.lock` excludes
#   `sub/dir/yarn.lock` and `dist/*` excludes `dist/app.js`. Whitespace
#   around comma-separated patterns is trimmed.
boucle_diff_size_excluded() {
  local path="$1" list pat base
  if [ "$#" -ge 2 ]; then
    list="$2"
  else
    list=$(boucle_diff_size_exclude_list)
  fi
  path="${path#./}"
  base="${path##*/}"
  [ -z "$list" ] && return 1
  local IFS=','
  # shellcheck disable=SC2206 # word-splitting is intentional: comma-separated pattern list.
  local -a patterns=($list)
  unset IFS
  for pat in "${patterns[@]}"; do
    pat="${pat#"${pat%%[![:space:]]*}"}"
    pat="${pat%"${pat##*[![:space:]]}"}"
    pat="${pat#./}"
    [ -z "$pat" ] && continue
    # shellcheck disable=SC2053 # unquoted RHS is intentional: it is a glob pattern.
    if [[ "$path" == $pat ]] || [[ "$base" == $pat ]]; then
      return 0
    fi
  done
  return 1
}

# boucle_diff_size_breakdown <base> <head> [exclude_list]
#   Count changed lines between the merge-base of <base> and <head> and
#   <head> (git's three-dot diff — the MR view). Rename detection is off
#   (--no-renames): a moved file counts as its old lines deleted + new
#   lines added, each path matched against the exclude globs. Prints one
#   record per non-excluded path:
#       <total>\t<added>\t<deleted>\t<path>
#   sorted by total descending, then path ascending (deterministic order).
#   Binary files report total 0. Returns non-zero when git cannot produce
#   the diff.
boucle_diff_size_breakdown() {
  local base="$1" head="$2" exclude numstat out=""
  if [ "$#" -ge 3 ]; then
    exclude="$3"
  else
    exclude=$(boucle_diff_size_exclude_list)
  fi
  numstat=$(git diff --no-renames --numstat "$base...$head" 2> /dev/null) || return 1
  [ -z "$numstat" ] && return 0

  local added deleted path total
  while IFS=$'\t' read -r added deleted path; do
    [ -n "${path:-}" ] && [ -n "${added:-}" ] || continue
    [ -z "$deleted" ] && deleted=0
    # Binary files: numstat prints "-" for both counters → 0 changed lines.
    [ "$added" = "-" ] && added=0
    [ "$deleted" = "-" ] && deleted=0
    case "$added" in
      '' | *[!0-9]*) added=0 ;;
      *) : ;;
    esac
    case "$deleted" in
      '' | *[!0-9]*) deleted=0 ;;
      *) : ;;
    esac
    if boucle_diff_size_excluded "$path" "$exclude"; then
      continue
    fi
    total=$((added + deleted))
    out="${out}${total}"$'\t'"${added}"$'\t'"${deleted}"$'\t'"${path}"$'\n'
  done <<< "$numstat"

  if [ -n "$out" ]; then
    printf '%s' "$out" | sort -t $'\t' -k1,1nr -k4,4
  fi
}

# boucle_diff_size_count <base> <head> [exclude_list]
#   Total changed lines (additions + deletions) after exclusions, as an
#   integer. Propagates a git failure from the breakdown helper.
boucle_diff_size_count() {
  local breakdown total=0 lines added deleted path
  if [ "$#" -ge 3 ]; then
    breakdown=$(boucle_diff_size_breakdown "$1" "$2" "$3") || return 1
  else
    breakdown=$(boucle_diff_size_breakdown "$1" "$2") || return 1
  fi
  while IFS=$'\t' read -r lines added deleted path; do
    [ -n "${path:-}" ] || continue
    case "$lines" in '' | *[!0-9]*) continue ;; esac
    total=$((total + lines))
  done <<< "$breakdown"
  printf '%s\n' "$total"
}

# boucle_diff_size_limit
#   Parse BOUCLE_MAX_DIFF_LINES into a non-negative integer. Unset/empty
#   is 0 (disabled); a malformed value warns and disables the limit — a
#   typo must never block every MR.
boucle_diff_size_limit() {
  local raw
  raw=$(printf '%s' "${BOUCLE_MAX_DIFF_LINES:-0}" | tr -d '[:space:]')
  case "$raw" in
    '')
      printf '0\n'
      return 0
      ;;
    *[!0-9]*)
      echo "[boucle] WARN: BOUCLE_MAX_DIFF_LINES='$raw' is not a number — treating as 0 (disabled)" >&2
      printf '0\n'
      return 0
      ;;
  esac
  # Normalise leading zeros (and avoid bash radix ambiguity).
  raw=$(printf '%s' "$raw" | sed 's/^0*//')
  [ -z "$raw" ] && raw=0
  printf '%s\n' "$raw"
}

# Shared jq fragment, applied to a note object: emits the override value
# ("off" or a number) when the note's FIRST line is `limit: off` or
# `limit: <n>` (case-insensitive, trimmed), empty otherwise. One
# definition for the two readers below — a second copy would drift.
BOUCLE_DIFF_SIZE_FIRST_LINE_JQ='(.body // "") | split("\n")[0] | gsub("\r$"; "") | gsub("^\\s+|\\s+$"; "") | (capture("^limit:[[:space:]]*(?<v>off|[0-9]+)([[:space:]]|$)"; "i") // empty) | .v | ascii_downcase'

# boucle_diff_size_override <notes_json>
#   Read a human per-issue override from the issue notes (newest-first, the
#   forge_issue_notes contract). Only a NON-agent note (no
#   `<!-- boucle:agent -->` marker) whose FIRST line matches
#   `limit: off` or `limit: <n>` counts. Prints "off" or the number;
#   prints nothing when no override exists.
boucle_diff_size_override() {
  local notes="${1:-[]}"
  printf '%s' "$notes" | jq -r '
    [ .[]
      | select(.system == false or .system == null)
      | select((.body // "") | contains("<!-- boucle:agent") | not)
      | '"$BOUCLE_DIFF_SIZE_FIRST_LINE_JQ"'
    ] | first // empty' 2> /dev/null || true
}

# boucle_diff_size_lifted <notes_json>
#   Exit 0 when a HUMAN `limit:` override note is NEWER than the newest
#   overflow note: the author answered the overflow by raising or lifting
#   the limit, so the spec must NOT be split — the worker re-runs and its
#   gate lets the branch through. Exit 1 otherwise: no overflow yet, or an
#   override that predates the overflow (the gate already applied it, and
#   the branch overflowed anyway). Fail-open: an unreadable thread is "not
#   lifted", i.e. the normal triage path.
boucle_diff_size_lifted() {
  local notes="${1:-[]}"
  printf '%s' "$notes" | jq -e '
    ([.[] | select((.body // "") | contains("<!-- boucle:diff-size v=1 status=overflow")) | (.id // 0)] | max // 0) as $overflow
    | ([.[] | select(.system == false or .system == null)
         | select((.body // "") | contains("<!-- boucle:agent") | not)
         | select('"$BOUCLE_DIFF_SIZE_FIRST_LINE_JQ"' != "")
         | (.id // 0)] | max // 0) as $override
    | ($overflow > 0 and $override > $overflow)' > /dev/null 2>&1
}

# boucle_diff_size_effective_limit <notes_json>
#   The limit actually enforced for this issue. When the configured limit
#   is 0 (disabled) the feature stays completely inert — a per-issue
#   `limit: <n>` can only raise or lift an ENABLED limit, never enable the
#   feature globally. Otherwise the newest human override wins:
#   `limit: off` or `limit: 0` disables for this issue, `limit: <n>` sets
#   the cap to n.
boucle_diff_size_effective_limit() {
  local notes="${1:-[]}" base override
  base=$(boucle_diff_size_limit)
  if [ "$base" -le 0 ]; then
    printf '0\n'
    return 0
  fi
  override=$(boucle_diff_size_override "$notes")
  case "$override" in
    '')
      printf '%s\n' "$base"
      ;;
    off)
      printf '0\n'
      ;;
    *[!0-9]*)
      printf '%s\n' "$base"
      ;;
    *)
      override=$(printf '%s' "$override" | sed 's/^0*//')
      [ -z "$override" ] && override=0
      printf '%s\n' "$override"
      ;;
  esac
}

# boucle_diff_size_note <lines> <limit> <breakdown>
#   Build the overflow note body: count, limit, top files, the full
#   per-file breakdown (collapsed when there are more than
#   BOUCLE_DIFF_SIZE_TOP_FILES entries, default 10), and the machine
#   marker on the last line.
boucle_diff_size_note() {
  local lines="$1" limit="$2" breakdown="$3"
  local top_n="${BOUCLE_DIFF_SIZE_TOP_FILES:-10}"
  case "$top_n" in '' | *[!0-9]* | 0) top_n=10 ;; esac

  local file_count=0 idx=0 total added deleted path entry
  local top_lines="" formatted=""
  while IFS=$'\t' read -r total added deleted path; do
    [ -n "${path:-}" ] || continue
    file_count=$((file_count + 1))
    idx=$((idx + 1))
    entry=$(printf -- '- `%s` — %s line(s) (+%s/-%s)' "$path" "$total" "$added" "$deleted")
    formatted="${formatted}${entry}"$'\n'
    if [ "$idx" -le "$top_n" ]; then
      top_lines="${top_lines}${entry}"$'\n'
    fi
  done <<< "$breakdown"

  printf '⚠️ Diff size limit exceeded — **%s changed lines** against a limit of **%s**.\n\n' "$lines" "$limit"
  printf 'The reviewer was **not** invoked. The issue is routed back to triage so the spec can be split into smaller sub-issues; the branch and its commits are preserved.\n\n'
  if [ "$file_count" -le "$top_n" ]; then
    printf 'Per-file breakdown (%s file(s)):\n%s\n' "$file_count" "$top_lines"
  else
    printf 'Top files (showing %s of %s):\n%s\n' "$top_n" "$file_count" "$top_lines"
    printf '<details>\n<summary>Full per-file breakdown (%s files)</summary>\n\n%s\n</details>\n\n' "$file_count" "$formatted"
  fi
  printf '<!-- boucle:diff-size v=1 status=overflow lines=%s limit=%s -->\n' "$lines" "$limit"
}

# boucle_diff_size_gate <base> <head> [iteration]
#   Worker-stage gate. Returns:
#     0 — proceed to deploy/MR/review (disabled, within limit, or lifted)
#     1 — overflow handled: note posted, issue re-routed to triage (the
#         caller MUST NOT chain the reviewer)
#     2 — the overflow note could not be posted (caller fails the job; no
#         silent reroute)
#   When BOUCLE_MAX_DIFF_LINES is 0 it makes no git/forge call at all, so
#   the disabled behaviour is strictly unchanged. A git diff failure is
#   fail-open (warn + proceed): infrastructure must not block the loop.
boucle_diff_size_gate() {
  local base="$1" head="$2" iteration="${3:-1}"
  local configured notes limit breakdown count
  local lines added deleted path

  configured=$(boucle_diff_size_limit)
  if [ "$configured" -le 0 ]; then
    return 0
  fi

  notes=$(forge_issue_notes "$BOUCLE_ISSUE" 2> /dev/null || echo "[]")
  limit=$(boucle_diff_size_effective_limit "$notes")
  if [ "$limit" -le 0 ]; then
    echo "[boucle] diff-size: limit lifted for issue #$BOUCLE_ISSUE by a human override — reviewer proceeds"
    return 0
  fi

  if ! breakdown=$(boucle_diff_size_breakdown "$base" "$head"); then
    echo "[boucle] WARN: diff-size: git diff $base...$head failed — skipping the limit (fail-open)" >&2
    return 0
  fi

  count=0
  while IFS=$'\t' read -r lines added deleted path; do
    [ -n "${path:-}" ] || continue
    case "$lines" in '' | *[!0-9]*) continue ;; esac
    count=$((count + lines))
  done <<< "$breakdown"

  if [ "$count" -le "$limit" ]; then
    echo "[boucle] diff-size: $count/$limit changed line(s) — within limit"
    return 0
  fi

  echo "[boucle] diff-size: $count changed line(s) exceeds limit $limit — blocking review and routing to triage" >&2
  local note_body
  note_body=$(boucle_diff_size_note "$count" "$limit" "$breakdown")
  if ! forge_issue_note "$BOUCLE_ISSUE" "$note_body"; then
    echo "FAIL: diff-size overflow note could not be posted on issue #$BOUCLE_ISSUE — NOT re-routing (retry instead of mute)." >&2
    return 2
  fi

  if type boucle_health_outcome > /dev/null 2>&1; then
    boucle_health_outcome "$BOUCLE_ISSUE" "worker" "diff-size-overflow" \
      "iteration $iteration ($count > $limit)" || true
  fi
  set_boucle_label "$BOUCLE_ISSUE" "boucle:triage" "boucle::status::bot"
  chain_to_role "$BOUCLE_ISSUE" ""
  return 1
}
