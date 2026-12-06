# bin/lib/root-doc-propagation.sh — drift-safe projection of engine-owned docs
#
# Sourcable bash library (no shebang). Source this file to define the
# consumer-root document projection used by bin/update, bin/setup and
# bin/doctor:
#   propagation_report_file / propagation_sha256
#   propagation_marker / propagation_marker_read / propagation_write
#   propagation_delta / propagation_backup
#   root_doc_drift_state / propagation_commit_suffix
#
# THE BUG THIS EXISTS TO PREVENT
#
# bin/update copied CONSUMER_ROOT_DOCS from ENGINE_DIR to the consumer root
# with a bare `cp`. Once SKILL.md joined SYNC_PATHS, that copy armed and
# silently reverted 105 lines of reviewed consumer documentation 37 minutes
# later (issue #283). A propagated file could not even be recognised as
# propagated: after the overwrite it equals the engine copy, so no later check
# can tell that anything was lost. ARCHITECTURE.md was next: at a consumer
# root that name is a project document, not the engine's.
#
# The record travels INSIDE the propagated file as line 1. A ledger under
# ENGINE_DIR does not work in submodule mode (the parent cannot commit files
# inside the gitlink) and .boucle-state/ does not survive a CI checkout. The
# sha256 of the engine body is the record; the same line states the ownership
# where the file is read, so a human or agent opening the copy knows to edit
# upstream instead.

# propagation_report_file
# Prints the path of the per-run drift report: one line per re-propagated
# doc, "<file> <state> <lines-replaced> <backup-path>". It lives under the
# gitignored state dir because it is a handoff between the propagation
# (which runs in a subshell) and the commit message, not durable state.
propagation_report_file() {
  printf '%s\n' "${BOUCLE_STATE_DIR:-.boucle-state}/propagation-report.txt"
}

# propagation_sha256 <file>
# Prints the lowercase hex sha256 of the file's bytes ("-" reads stdin). Uses
# sha256sum when available, else shasum -a 256; returns 1 with a loud error
# when neither exists — a silent empty hash would make every copy look
# converged and turn the drift guard into a no-op.
propagation_sha256() {
  local file="${1:-}"
  # A missing file MUST fail here. sha256sum reports the error on stderr but
  # still exits 0 through `| awk`, so without this guard callers that do not
  # set pipefail (bin/doctor, the bats helpers) would read an EMPTY hash and
  # classify a healthy copy as diverged — a needless backup and rewrite.
  if [ -z "$file" ]; then
    echo "[boucle] ERROR: propagation_sha256 requires a file argument (or - for stdin)" >&2
    return 1
  fi
  if [ "$file" != "-" ] && [ ! -f "$file" ]; then
    echo "[boucle] ERROR: propagation_sha256: no such file: $file" >&2
    return 1
  fi
  if command -v sha256sum > /dev/null 2>&1; then
    sha256sum "$file" | awk '{print $1}'
  elif command -v shasum > /dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print $1}'
  else
    echo "[boucle] ERROR: root-doc propagation needs sha256sum or shasum -a 256; neither is on PATH" >&2
    return 1
  fi
}

# _propagation_body <file>
# Prints the propagated file's BODY: everything after line 1 when that line
# is a propagation marker, the whole file otherwise (a legacy copy).
_propagation_body() {
  local file="$1"
  if [ -n "$(propagation_marker_read "$file")" ]; then
    tail -n +2 "$file"
  else
    cat "$file"
  fi
}

# propagation_marker <version> <body_sha> <file> [engine_dir]
# Prints the ONE-LINE header written as the first line of a propagated doc.
# The engine dir names the install model (".boucle" for a consumer install);
# it defaults to ENGINE_DIR for bin/update but callers that must NOT depend on
# an ambient ENGINE_DIR (bin/setup) pass it explicitly. The line records the
# sha256 of the engine body AND states the ownership where the file is read.
propagation_marker() {
  local version="$1" body_sha="$2" file="$3" engine_dir="${4:-${ENGINE_DIR:-.boucle}}"
  printf '<!-- boucle:propagated v=1 engine=%s sha256=%s — ENGINE-OWNED: projected from %s/%s; edit upstream in ankaboot-source/boucle, bin/update overwrites local edits (a diverged copy is backed up first) -->\n' \
    "$version" "$body_sha" "$engine_dir" "$file"
}

# propagation_marker_read <file>
# Prints the sha256 recorded on line 1 when the line matches the marker
# shape, and nothing otherwise. An absent or malformed marker is NOT an
# error: the caller treats the file as a legacy copy.
propagation_marker_read() {
  local file="$1" first
  [ -f "$file" ] || return 0
  first=$(head -n 1 "$file" 2> /dev/null) || return 0
  printf '%s\n' "$first" \
    | sed -nE 's/^<!-- boucle:propagated v=1 engine=[^[:space:]]+ sha256=([0-9a-f]{64})([[:space:]].*)?-->$/\1/p'
  return 0
}

# propagation_write <engine_src> <dest> <version> [engine_dir]
# Atomically writes the marker line + the engine content, verbatim, to dest
# (temp file in the same directory, then mv). Returns 1 when the sha cannot
# be computed or the write fails. [engine_dir] is forwarded to
# propagation_marker so a caller can avoid the ambient ENGINE_DIR.
propagation_write() {
  local engine_src="$1" dest="$2" version="$3" engine_dir="${4:-}"
  local body_sha tmp
  body_sha=$(propagation_sha256 "$engine_src") || return 1
  tmp="${dest}.boucle-tmp.$$"
  {
    if [ -n "$engine_dir" ]; then
      propagation_marker "$version" "$body_sha" "$(basename "$dest")" "$engine_dir"
    else
      propagation_marker "$version" "$body_sha" "$(basename "$dest")"
    fi
    cat "$engine_src"
  } > "$tmp" || {
    rm -f "$tmp"
    return 1
  }
  mv "$tmp" "$dest"
}

# propagation_delta <engine_src> <dest>
# Prints "<line-delta> <byte-delta>": the dest BODY's line and byte counts
# minus the engine source's. Positive means the consumer copy is larger.
# Computed with wc -l / wc -c on the body (the file minus its marker line, or
# the whole file for a legacy copy).
propagation_delta() {
  local engine_src="$1" dest="$2" engine_lines engine_bytes dest_lines dest_bytes
  engine_lines=$(wc -l < "$engine_src" | tr -d '[:space:]')
  engine_bytes=$(wc -c < "$engine_src" | tr -d '[:space:]')
  dest_lines=$(_propagation_body "$dest" | wc -l | tr -d '[:space:]')
  dest_bytes=$(_propagation_body "$dest" | wc -c | tr -d '[:space:]')
  printf '%d %d\n' "$((dest_lines - engine_lines))" "$((dest_bytes - engine_bytes))"
}

# propagation_changed_lines <engine_src> <dest>
# Prints the number of differing lines between the engine source and the dest
# BODY. A changed line counts twice (one deleted `<`, one inserted `>`), so a
# 56-insert/49-delete divergence is 105 — the issue's own figure. 0 when
# identical. `diff` exits 1 when the files differ: that is the normal path,
# never a failure.
propagation_changed_lines() {
  local engine_src="$1" dest="$2"
  if [ ! -f "$engine_src" ]; then
    echo "[boucle] ERROR: propagation_changed_lines: no such file: $engine_src" >&2
    return 1
  fi
  { diff "$engine_src" <(_propagation_body "$dest") || true; } \
    | grep -cE '^[<>] ' || true
}

# propagation_backup <dest>
# Copies dest to <dest>.boucle-local-<first 8 hex of the dest body sha> and
# prints that path. The body sha is stable for the same local content, so a
# retry overwrites the same backup instead of accumulating files.
propagation_backup() {
  local dest="$1" body_sha backup
  body_sha=$(_propagation_body "$dest" | propagation_sha256 -) || return 1
  backup="${dest}.boucle-local-${body_sha:0:8}"
  cp "$dest" "$backup" || return 1
  printf '%s\n' "$backup"
}

# root_doc_drift_state <engine_src> <dest>
# Classifies dest against the engine source, printing exactly one word:
#   absent          no dest
#   converged       marker sha == engine sha
#   engine-update   marker present, body sha == marker sha, engine sha differs
#   local-edits     marker present, body sha != marker sha
#   legacy-diverged no marker, dest != engine
#   legacy-clean    no marker, dest == engine
# All policy lives here: bin/update and bin/doctor both consume this function.
root_doc_drift_state() {
  local engine_src="$1" dest="$2" engine_sha recorded body_sha
  [ -f "$dest" ] || {
    printf 'absent\n'
    return 0
  }
  engine_sha=$(propagation_sha256 "$engine_src") || return 1
  recorded=$(propagation_marker_read "$dest")
  if [ -n "$recorded" ]; then
    body_sha=$(_propagation_body "$dest" | propagation_sha256 -) || return 1
    if [ "$body_sha" != "$recorded" ]; then
      printf 'local-edits\n'
    elif [ "$recorded" = "$engine_sha" ]; then
      printf 'converged\n'
    else
      printf 'engine-update\n'
    fi
    return 0
  fi
  body_sha=$(propagation_sha256 "$dest") || return 1
  if [ "$body_sha" = "$engine_sha" ]; then
    printf 'legacy-clean\n'
  else
    printf 'legacy-diverged\n'
  fi
  return 0
}

# propagation_commit_suffix <report-file>
# Prints the single-line parenthetical appended to the auto-update commit
# message, e.g.
#   " (root SKILL.md re-propagated, 105 local lines replaced, backup SKILL.md.boucle-local-1a2b3c4d)"
# and nothing when the report is empty or absent. One report line is
# "<file> <state> <lines-replaced> <backup-path>".
propagation_commit_suffix() {
  local report="$1" file _state lines backup suffix=""
  [ -f "$report" ] || return 0
  while read -r file _state lines backup; do
    [ -n "$file" ] || continue
    suffix="${suffix}${suffix:+; }root ${file} re-propagated, ${lines} local lines replaced, backup ${backup}"
  done < "$report"
  [ -n "$suffix" ] && printf ' (%s)\n' "$suffix"
  return 0
}
