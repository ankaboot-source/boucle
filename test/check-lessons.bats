#!/usr/bin/env bats

# test/check-lessons.bats — tests for bin/check-lessons CI gate

# shellcheck disable=SC2154 # BATS_TEST_FILENAME is set by bats at runtime
REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
LESSONS="$REPO_ROOT/LESSONS.yml"
CHECK="$REPO_ROOT/bin/check-lessons"

@test "check-lessons passes on the current LESSONS.yml" {
  run "$CHECK" "$LESSONS"
  [ "$status" -eq 0 ]
  [[ "$output" == *"doc-sync OK"* ]]
}

@test "check-lessons fails when a lesson is missing ❌" {
  tmp=$(mktemp)
  cp "$LESSONS" "$tmp"
  # Remove the ❌ key from lesson #1
  python3 -c "
import yaml, sys
with open('$tmp') as f: d = yaml.safe_load(f)
del d[1]['❌']
with open('$tmp','w') as f: yaml.dump(d, f, allow_unicode=True, sort_keys=True)
"
  run "$CHECK" "$tmp"
  [ "$status" -eq 1 ]
  [[ "$output" == *"#1: missing"* ]]
  rm -f "$tmp"
}

@test "check-lessons fails when a lesson is missing ✅" {
  tmp=$(mktemp)
  cp "$LESSONS" "$tmp"
  python3 -c "
import yaml
with open('$tmp') as f: d = yaml.safe_load(f)
del d[1]['✅']
with open('$tmp','w') as f: yaml.dump(d, f, allow_unicode=True, sort_keys=True)
"
  run "$CHECK" "$tmp"
  [ "$status" -eq 1 ]
  [[ "$output" == *"#1: missing"* ]]
  rm -f "$tmp"
}

@test "check-lessons fails when a lesson has a Context: key" {
  tmp=$(mktemp)
  cp "$LESSONS" "$tmp"
  python3 -c "
import yaml
with open('$tmp') as f: d = yaml.safe_load(f)
d[1]['Context'] = 'this is a forbidden narrative'
with open('$tmp','w') as f: yaml.dump(d, f, allow_unicode=True, sort_keys=True)
"
  run "$CHECK" "$tmp"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Context:"* ]]
  rm -f "$tmp"
}

@test "check-lessons fails when a lesson contains an issue number" {
  tmp=$(mktemp)
  cp "$LESSONS" "$tmp"
  python3 -c "
import yaml
with open('$tmp') as f: d = yaml.safe_load(f)
d[1]['❌'] = 'DO NOT do X (issue #999 on a consumer repo)'
with open('$tmp','w') as f: yaml.dump(d, f, allow_unicode=True, sort_keys=True)
"
  run "$CHECK" "$tmp"
  [ "$status" -eq 1 ]
  [[ "$output" == *"issue number"* ]]
  rm -f "$tmp"
}

@test "check-lessons fails when a lesson contains an MR number" {
  tmp=$(mktemp)
  cp "$LESSONS" "$tmp"
  python3 -c "
import yaml
with open('$tmp') as f: d = yaml.safe_load(f)
d[1]['❌'] = 'DO NOT do X (MR !999 on a consumer repo)'
with open('$tmp','w') as f: yaml.dump(d, f, allow_unicode=True, sort_keys=True)
"
  run "$CHECK" "$tmp"
  [ "$status" -eq 1 ]
  [[ "$output" == *"MR number"* ]]
  rm -f "$tmp"
}

@test "check-lessons fails when a lesson references a non-existent lesson" {
  tmp=$(mktemp)
  cp "$LESSONS" "$tmp"
  python3 -c "
import yaml
with open('$tmp') as f: d = yaml.safe_load(f)
d[1]['❌'] = 'DO NOT do X — see lesson #999 for context'
with open('$tmp','w') as f: yaml.dump(d, f, allow_unicode=True, sort_keys=True)
"
  run "$CHECK" "$tmp"
  [ "$status" -eq 1 ]
  [[ "$output" == *"references #999"* ]]
  rm -f "$tmp"
}

@test "check-lessons fails when a gap has no pruned/merged marker" {
  tmp=$(mktemp)
  cp "$LESSONS" "$tmp"
  python3 -c "
import yaml
with open('$tmp') as f: d = yaml.safe_load(f)
del d[3]  # create a gap without a pruned marker
with open('$tmp','w') as f: yaml.dump(d, f, allow_unicode=True, sort_keys=True)
"
  run "$CHECK" "$tmp"
  [ "$status" -eq 1 ]
  [[ "$output" == *"#3: missing"* ]]
  rm -f "$tmp"
}

@test "check-lessons detects potential duplicates (--strict)" {
  tmp=$(mktemp)
  cp "$LESSONS" "$tmp"
  # Make lesson #2 a near-duplicate of lesson #1
  python3 -c "
import yaml
with open('$tmp') as f: d = yaml.safe_load(f)
d[2]['❌'] = d[1].get('❌', 'DO NOT refine a comment in a loop before posting it.')
d[2]['✅'] = d[1].get('✅', 'DO: post before refining.')
with open('$tmp','w') as f: yaml.dump(d, f, allow_unicode=True, sort_keys=True)
"
  run "$CHECK" "$tmp" --strict
  [ "$status" -eq 1 ]
  [[ "$output" == *"duplicate"* ]]
  rm -f "$tmp"
}

@test "check-lessons accepts pruned lessons without ❌/✅" {
  tmp=$(mktemp)
  cp "$LESSONS" "$tmp"
  python3 -c "
import yaml
with open('$tmp') as f: d = yaml.safe_load(f)
d[74] = {'pruned': True, 'reason': 'test — obsolete lesson'}
with open('$tmp','w') as f: yaml.dump(d, f, allow_unicode=True, sort_keys=True)
"
  run "$CHECK" "$tmp"
  [ "$status" -eq 0 ]
  rm -f "$tmp"
}

@test "check-lessons accepts merged lessons without ❌/✅" {
  tmp=$(mktemp)
  cp "$LESSONS" "$tmp"
  python3 -c "
import yaml
with open('$tmp') as f: d = yaml.safe_load(f)
d[74] = {'merged_into': 1, 'reason': 'test — merged into #1'}
with open('$tmp','w') as f: yaml.dump(d, f, allow_unicode=True, sort_keys=True)
"
  run "$CHECK" "$tmp"
  [ "$status" -eq 0 ]
  rm -f "$tmp"
}

# ── duplicate mapping keys: a repeated number silently drops an entry ──
# The YAML loader keeps the last value of a repeated key, so a second block
# under an existing lesson number makes one entry invisible to every gate.
# That is a hard error, distinct from the keyword-overlap *warnings*.

@test "check-lessons fails on a duplicated top-level lesson number" {
  tmp=$(mktemp)
  cp "$LESSONS" "$tmp"
  last=$(grep -oE '^[0-9]+:' "$tmp" | tail -1 | tr -d ':')
  cat >> "$tmp" <<YAML
$last:
  title: A second block numbered $last
  ✅: 'DO: something valid.'
  ❌: DO NOT duplicate the top-level number.
YAML
  run "$CHECK" "$tmp"
  [ "$status" -eq 1 ]
  [[ "$output" == *"duplicate key \"$last\""* ]]
  # A collapsed key is an error, never the keyword-overlap warning path.
  [[ "$output" != *"potential duplicate"* ]]
  rm -f "$tmp"
}

@test "check-lessons flags a duplicated key positioned anywhere" {
  tmp=$(mktemp)
  cp "$LESSONS" "$tmp"
  cat >> "$tmp" <<'YAML'
1:
  title: A second block numbered 1
  ✅: 'DO: something valid.'
  ❌: DO NOT duplicate the first lesson number.
YAML
  run "$CHECK" "$tmp"
  [ "$status" -eq 1 ]
  [[ "$output" == *'duplicate key "1"'* ]]
  rm -f "$tmp"
}

@test "check-lessons catches a YAML-coerced duplicate number (1_2_5 vs 125)" {
  tmp=$(mktemp)
  cp "$LESSONS" "$tmp"
  last=$(grep -oE '^[0-9]+:' "$tmp" | tail -1 | tr -d ':')
  # YAML 1.1 ints allow underscores: 1_2_5 and 125 are the same key.
  coerced=$(printf '%s' "$last" | sed 's/./&_/g' | sed 's/_$//')
  cat >> "$tmp" <<YAML
$coerced:
  title: A coerced duplicate of $last
  ✅: 'DO: something valid.'
  ❌: DO NOT rely on distinct-looking keys.
YAML
  run "$CHECK" "$tmp"
  [ "$status" -eq 1 ]
  [[ "$output" == *"duplicate key \"$last\""* ]]
  rm -f "$tmp"
}

@test "check-lessons does not flag a pruned/merged gap as a duplicate key" {
  tmp=$(mktemp)
  cp "$LESSONS" "$tmp"
  python3 -c "
import yaml
with open('$tmp') as f: d = yaml.safe_load(f)
d[74] = {'pruned': True, 'reason': 'test — obsolete lesson'}
d[75] = {'merged_into': 1, 'reason': 'test — merged into #1'}
with open('$tmp','w') as f: yaml.dump(d, f, allow_unicode=True, sort_keys=True)
"
  run "$CHECK" "$tmp"
  [ "$status" -eq 0 ]
  [[ "$output" != *"duplicate key"* ]]
  rm -f "$tmp"
}

# ── --against: cross-file duplicate detection (a consumer's own lessons) ──
# A consumer keeps its lessons in LESSONS.yml at the repo root while the
# engine's live under .boucle/, and bin/jc injects BOTH. An entry that
# restates an engine lesson is therefore paid for twice in every prompt.

# A near-copy of engine lesson #3 ("No MCP in CI").
write_restatement() {
  cat > "$1" <<'YAML'
1:
  title: MCP is stripped in our CI too
  ✅: 'DO: strip MCP in CI; use native `glob`/`grep`/`read` and the `codebase-memory-mcp cli` fallback. Every prompt citing graph tools MUST document both interfaces.'
  ❌: DO NOT rely on `codebase-memory-mcp` tools in CI (the handshake hangs).
YAML
}

# A lesson that could only come from one repository.
write_repo_specific() {
  cat > "$1" <<'YAML'
1:
  title: Seed the fixture volume first
  ✅: 'DO: run the seed task before invoking any browser suite.'
  ❌: DO NOT invoke the browser suite against an unseeded fixture volume.
YAML
}

@test "check-lessons --against fails on a duplicated key in the other file" {
  tmp=$(mktemp -d)
  write_repo_specific "$tmp/LESSONS.yml"
  cat >> "$tmp/LESSONS.yml" <<'YAML'
1:
  title: duplicate in the other file
  ✅: DO something.
  ❌: DO NOT duplicate.
YAML
  run "$CHECK" "$LESSONS" --against "$tmp/LESSONS.yml"
  [ "$status" -eq 1 ]
  [[ "$output" == *'duplicate key "1"'* ]]
  [[ "$output" == *"$tmp/LESSONS.yml"* ]]
  rm -rf "$tmp"
}

@test "check-lessons --against flags a lesson that restates one in the other file" {
  tmp=$(mktemp)
  write_restatement "$tmp"
  run "$CHECK" "$tmp" --against "$LESSONS"
  [ "$status" -eq 0 ]
  [[ "$output" == *"restates #3"* ]]
  rm -f "$tmp"
}

@test "check-lessons --against --strict fails on a restatement" {
  tmp=$(mktemp)
  write_restatement "$tmp"
  run "$CHECK" "$tmp" --against "$LESSONS" --strict
  [ "$status" -ne 0 ]
  rm -f "$tmp"
}

@test "check-lessons --against passes a lesson specific to the repository" {
  tmp=$(mktemp)
  write_repo_specific "$tmp"
  run "$CHECK" "$tmp" --against "$LESSONS" --strict
  [ "$status" -eq 0 ]
  rm -f "$tmp"
}

@test "check-lessons --against errors when the other file does not exist" {
  tmp=$(mktemp)
  write_repo_specific "$tmp"
  run "$CHECK" "$tmp" --against /nonexistent/LESSONS.yml
  [ "$status" -ne 0 ]
  [[ "$output" == *"--against file not found"* ]]
  rm -f "$tmp"
}

@test "check-lessons --against skips the AGENTS.md check (engine-only guard)" {
  # A consumer file must not be judged against AGENTS.md: the consumer does
  # not own that document. Run from a directory whose AGENTS.md WOULD trip
  # the guard and assert the consumer file still passes.
  tmp=$(mktemp -d)
  write_repo_specific "$tmp/LESSONS.yml"
  printf '## Lessons learned\n\n99. **A lesson in AGENTS.md** - would trip the guard.\n' > "$tmp/AGENTS.md"
  run bash -c "cd '$tmp' && python3 '$CHECK' LESSONS.yml --against '$LESSONS'"
  [ "$status" -eq 0 ]
  rm -rf "$tmp"
}

@test "check-lessons without --against still runs the AGENTS.md check" {
  tmp=$(mktemp -d)
  write_repo_specific "$tmp/LESSONS.yml"
  printf '## Lessons learned\n\n99. **A lesson in AGENTS.md** - would trip the guard.\n' > "$tmp/AGENTS.md"
  run bash -c "cd '$tmp' && python3 '$CHECK' LESSONS.yml"
  [ "$status" -ne 0 ]
  rm -rf "$tmp"
}

@test "check-lessons fails when two lessons share a number" {
  # A repeated key does not break YAML parsing: the loader keeps the LAST
  # definition, so the earlier lesson vanishes from every prompt while the
  # gate used to report the file as valid.
  tmp=$(mktemp)
  cat > "$tmp" <<'EOF'
1:
  title: First
  ❌: DO NOT something bad here
  ✅: DO the right thing instead
2:
  title: Earlier entry with the same number
  ❌: DO NOT the earlier thing
  ✅: DO the earlier right thing
2:
  title: Later entry with the same number
  ❌: DO NOT the later thing
  ✅: DO the later right thing
EOF
  run "$CHECK" "$tmp"
  [ "$status" -eq 1 ]
  [[ "$output" == *"duplicate key \"2\""* ]]
  rm -f "$tmp"
}

@test "check-lessons fails when a key is repeated inside one lesson" {
  tmp=$(mktemp)
  cat > "$tmp" <<'EOF'
1:
  title: First
  ❌: DO NOT something bad here
  ✅: DO the earlier right thing
  ✅: DO the later right thing
EOF
  run "$CHECK" "$tmp"
  [ "$status" -eq 1 ]
  [[ "$output" == *"duplicate key \"✅\""* ]]
  rm -f "$tmp"
}

# ── enforced_by entries and the 121 injectable cap ──
# A lesson a deterministic check enforces has title + enforced_by + reason
# (no ❌/✅) and is never injected into prompts. Injectable lessons are capped.

# enforced_root <python-mutation> [check-path] [check-content] [wire]
#   A temp root holding a mutated copy of the real LESSONS.yml and a check.
#   The real file's enforced_by entries are pruned in the copy: their checks
#   do not exist in the temp root, and a test must own the only enforced entry.
#   check-path defaults to bin/check-foo; check-content defaults to a script
#   citing lesson #18; wire="no" omits the Makefile that wires the check.
enforced_root() {
  local mutation="$1"
  local check_path="${2:-bin/check-foo}"
  local check_content="${3:-}"
  local wire="${4:-yes}"
  local root; root=$(mktemp -d)
  cp "$LESSONS" "$root/LESSONS.yml"
  python3 -c "
import yaml
with open('$root/LESSONS.yml') as f: d = yaml.safe_load(f)
for _k, _v in list(d.items()):
    if isinstance(_v, dict) and 'enforced_by' in _v:
        d[_k] = {'title': _v.get('title', 'pruned'), 'pruned': True,
                 'reason': 'pruned in the fixture: its check does not exist in the temp root'}
$mutation
with open('$root/LESSONS.yml','w') as f: yaml.dump(d, f, allow_unicode=True, sort_keys=True)
"
  if [ "$wire" != "no" ]; then
    printf 'lint:\n\t@%s\n' "$check_path" > "$root/Makefile"
  fi
  mkdir -p "$root/$(dirname "$check_path")"
  if [ -n "$check_content" ]; then
    printf '%s\n' "$check_content" > "$root/$check_path"
  else
    printf '#!/usr/bin/env bash\n# Enforces lesson #18.\nexit 0\n' > "$root/$check_path"
  fi
  printf '%s\n' "$root"
}

@test "check-lessons accepts an enforced entry wired into make check" {
  root=$(enforced_root "d[18] = {'title': 'T', 'enforced_by': 'bin/check-foo', 'reason': 'R'}")
  run bash -c "cd '$root' && python3 '$CHECK' LESSONS.yml"
  [ "$status" -eq 0 ]
  rm -rf "$root"
}

@test "check-lessons fails when an enforced lesson lacks reason" {
  root=$(enforced_root "d[18] = {'title': 'T', 'enforced_by': 'bin/check-foo'}")
  run bash -c "cd '$root' && python3 '$CHECK' LESSONS.yml"
  [ "$status" -eq 1 ]
  [[ "$output" == *'#18: enforced lesson missing "reason"'* ]]
  rm -rf "$root"
}

@test "check-lessons fails when an enforced lesson carries ❌ or ✅" {
  root=$(enforced_root "d[18] = {'title': 'T', 'enforced_by': 'bin/check-foo', 'reason': 'R', '❌': 'DO NOT x'}")
  run bash -c "cd '$root' && python3 '$CHECK' LESSONS.yml"
  [ "$status" -eq 1 ]
  [[ "$output" == *"must not carry"* ]]
  rm -rf "$root"
}

@test "check-lessons fails when the enforced_by file is missing" {
  root=$(enforced_root "d[18] = {'title': 'T', 'enforced_by': 'bin/nope', 'reason': 'R'}")
  run bash -c "cd '$root' && python3 '$CHECK' LESSONS.yml"
  [ "$status" -eq 1 ]
  [[ "$output" == *"#18: enforced_by path is missing or not a regular file: bin/nope"* ]]
  rm -rf "$root"
}

@test "check-lessons fails when the check does not cite the lesson" {
  root=$(enforced_root "d[18] = {'title': 'T', 'enforced_by': 'bin/check-foo', 'reason': 'R'}" "bin/check-foo" "# no citation")
  run bash -c "cd '$root' && python3 '$CHECK' LESSONS.yml"
  [ "$status" -eq 1 ]
  [[ "$output" == *'does not cite "lesson #18"'* ]]
  rm -rf "$root"
}

@test "check-lessons fails when the check is not wired" {
  root=$(enforced_root "d[18] = {'title': 'T', 'enforced_by': 'tools/check-foo', 'reason': 'R'}" "tools/check-foo" "" "no")
  run bash -c "cd '$root' && python3 '$CHECK' LESSONS.yml"
  [ "$status" -eq 1 ]
  [[ "$output" == *"is not wired into make check"* ]]
  rm -rf "$root"
}

@test "check-lessons --against does not check wiring" {
  root=$(enforced_root "d[18] = {'title': 'T', 'enforced_by': 'tools/check-foo', 'reason': 'R'}" "tools/check-foo" "" "no")
  run bash -c "cd '$root' && python3 '$CHECK' LESSONS.yml --against '$LESSONS'"
  [ "$status" -eq 0 ]
  rm -rf "$root"
}

@test "check-lessons rejects an enforced_by path that is not relative" {
  root=$(enforced_root "d[18] = {'title': 'T', 'enforced_by': '/etc/passwd', 'reason': 'R'}")
  run bash -c "cd '$root' && python3 '$CHECK' LESSONS.yml"
  [ "$status" -eq 1 ]
  [[ "$output" == *"must be relative to the repository root"* ]]
  rm -rf "$root"
  root=$(enforced_root "d[18] = {'title': 'T', 'enforced_by': '../x', 'reason': 'R'}")
  run bash -c "cd '$root' && python3 '$CHECK' LESSONS.yml"
  [ "$status" -eq 1 ]
  [[ "$output" == *"must be relative to the repository root"* ]]
  rm -rf "$root"
}

@test "a pruned entry with an enforced_by key is treated as pruned" {
  root=$(enforced_root "d[18] = {'pruned': True, 'enforced_by': 'bin/nope', 'reason': 'R'}")
  run bash -c "cd '$root' && python3 '$CHECK' LESSONS.yml"
  [ "$status" -eq 0 ]
  rm -rf "$root"
}

@test "check-lessons fails above 121 injectable lessons" {
  root=$(enforced_root "d[18] = {'title': 'T', '❌': 'DO NOT x', '✅': 'DO y'}")
  run bash -c "cd '$root' && python3 '$CHECK' LESSONS.yml"
  [ "$status" -eq 1 ]
  [[ "$output" == *"122 injectable lessons, cap is 121"* ]]
  rm -rf "$root"
}

@test "check-lessons applies the cap with --against" {
  root=$(enforced_root "d[18] = {'title': 'T', '❌': 'DO NOT x', '✅': 'DO y'}")
  run bash -c "cd '$root' && python3 '$CHECK' LESSONS.yml --against '$LESSONS'"
  [ "$status" -eq 1 ]
  [[ "$output" == *"122 injectable lessons, cap is 121"* ]]
  rm -rf "$root"
}

# ── the cap is a ratchet above itself, not a wall (#477) ──
# A cap judged on the standing state alone fails identically on the default
# branch, so it blocks every change a repository makes once it carries debt.
# Above the cap the verdict follows the delta between head and base.

# cap_copy <extra> — path to a temp LESSONS.yml with 121+<extra> injectable
#   entries. Graded from REPO_ROOT, so the real enforced_by checks resolve.
cap_copy() {
  local extra="$1"
  local dir; dir=$(mktemp -d)
  cp "$LESSONS" "$dir/LESSONS.yml"
  python3 -c "
import yaml
with open('$dir/LESSONS.yml') as fh: d = yaml.safe_load(fh)
nxt = max(int(k) for k in d) + 1
for i in range($extra):
    d[nxt + i] = {'title': f'synthetic cap fixture {i}',
                  '❌': f'DO NOT write synthetic fixture {i}',
                  '✅': f'DO write synthetic fixture {i}'}
with open('$dir/LESSONS.yml','w') as fh: yaml.dump(d, fh, allow_unicode=True, sort_keys=True)
"
  printf '%s\n' "$dir/LESSONS.yml"
}

@test "cap ratchet: over the cap with no increase passes with the debt stated" {
  head=$(cap_copy 1)
  run bash -c "cd '$REPO_ROOT' && python3 '$CHECK' '$head' --base '$head'"
  [ "$status" -eq 0 ]
  [[ "$output" == *"debt: 122 injectable lessons, 1 over the cap of 121"* ]]
  [[ "$output" == *"does not increase it"* ]]
  [[ "$output" == *"doc-sync OK"* ]]
  rm -rf "$(dirname "$head")"
}

@test "cap ratchet: an increase over the cap fails, counted against the base" {
  base=$(cap_copy 1)
  head=$(cap_copy 2)
  run bash -c "cd '$REPO_ROOT' && python3 '$CHECK' '$head' --base '$base'"
  [ "$status" -eq 1 ]
  [[ "$output" == *"base has 122"* ]]
  [[ "$output" == *"Free 1 injectable entry to land it"* ]]
  rm -rf "$(dirname "$base")" "$(dirname "$head")"
}

@test "cap ratchet: the excess is the distance to the base, never to the cap" {
  base=$(cap_copy 1)
  head=$(cap_copy 4)
  run bash -c "cd '$REPO_ROOT' && python3 '$CHECK' '$head' --base '$base'"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Free 3 injectable entries to land it"* ]]
  rm -rf "$(dirname "$base")" "$(dirname "$head")"
}

@test "cap ratchet: the forcing function at the cap is unchanged" {
  head=$(cap_copy 1)
  run bash -c "cd '$REPO_ROOT' && python3 '$CHECK' '$head' --base '$LESSONS'"
  [ "$status" -eq 1 ]
  [[ "$output" == *"122 injectable lessons, cap is 121, base has 121"* ]]
  rm -rf "$(dirname "$head")"
}

@test "cap ratchet: a decrease that is still over the cap passes" {
  base=$(cap_copy 9)
  head=$(cap_copy 2)
  run bash -c "cd '$REPO_ROOT' && python3 '$CHECK' '$head' --base '$base'"
  [ "$status" -eq 0 ]
  [[ "$output" == *"debt: 123 injectable lessons, 2 over the cap of 121"* ]]
  rm -rf "$(dirname "$base")" "$(dirname "$head")"
}

@test "cap ratchet: --strict turns the standing debt into an error" {
  head=$(cap_copy 1)
  run bash -c "cd '$REPO_ROOT' && python3 '$CHECK' '$head' --base '$head' --strict"
  [ "$status" -eq 1 ]
  [[ "$output" == *"debt: 122 injectable lessons"* ]]
  rm -rf "$(dirname "$head")"
}

@test "cap ratchet: an unresolvable --base is a usage error, not a silent pass" {
  run bash -c "cd '$REPO_ROOT' && python3 '$CHECK' LESSONS.yml --base no-such-thing"
  [ "$status" -eq 2 ]
  [[ "$output" == *"neither a readable file nor a git revision"* ]]
}

@test "cap ratchet: no base to resolve applies the absolute cap with a reason" {
  root=$(enforced_root "d[18] = {'title': 'T', '❌': 'DO NOT x', '✅': 'DO y'}")
  run bash -c "cd '$root' && python3 '$CHECK' LESSONS.yml"
  [ "$status" -eq 1 ]
  [[ "$output" == *"122 injectable lessons, cap is 121 (no base to compare with"* ]]
  [[ "$output" == *"not inside a git repository"* ]]
  rm -rf "$root"
}

@test "cap ratchet: the base is resolved from git when --base is omitted" {
  root=$(enforced_root "
nxt = max(int(k) for k in d) + 1
d[nxt] = {'title': 'synthetic cap fixture', '❌': 'DO NOT write a synthetic fixture', '✅': 'DO write a synthetic fixture'}")
  git -C "$root" init -q -b main
  git -C "$root" add -A
  git -C "$root" -c user.email=t@example.com -c user.name=t commit -qm "base"
  # One more injectable entry in the working tree: an increase over a base
  # that is already over the cap.
  python3 -c "
import yaml
with open('$root/LESSONS.yml') as fh: d = yaml.safe_load(fh)
nxt = max(int(k) for k in d) + 1
d[nxt] = {'title': 'second synthetic fixture', '❌': 'DO NOT add another synthetic fixture', '✅': 'DO add another synthetic fixture'}
with open('$root/LESSONS.yml','w') as fh: yaml.dump(d, fh, allow_unicode=True, sort_keys=True)
"
  run bash -c "cd '$root' && python3 '$CHECK' LESSONS.yml"
  [ "$status" -eq 1 ]
  [[ "$output" == *"123 injectable lessons, cap is 121, base has 122"* ]]
  [[ "$output" == *"main at "* ]]
  rm -rf "$root"
}

@test "cap ratchet: --cap raises the cap, the environment sets the default" {
  head=$(cap_copy 4)
  run bash -c "cd '$REPO_ROOT' && python3 '$CHECK' '$head' --cap 200"
  [ "$status" -eq 0 ]
  [[ "$output" != *"debt:"* ]]
  run bash -c "cd '$REPO_ROOT' && BOUCLE_MAX_INJECTABLE_LESSONS=200 python3 '$CHECK' '$head'"
  [ "$status" -eq 0 ]
  run bash -c "cd '$REPO_ROOT' && BOUCLE_MAX_INJECTABLE_LESSONS=nope python3 '$CHECK' '$head'"
  [ "$status" -eq 2 ]
  [[ "$output" == *"is not an integer"* ]]
  rm -rf "$(dirname "$head")"
}

@test "check-lessons counts every form" {
  run bash -c "cd '$REPO_ROOT' && python3 '$CHECK' LESSONS.yml"
  [ "$status" -eq 0 ]
  [[ "$output" == *"130 lessons (121 injectable, 2 enforced, 3 pruned, 4 merged)"* ]]
}
