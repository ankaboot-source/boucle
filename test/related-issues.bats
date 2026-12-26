#!/usr/bin/env bats
# test/related-issues.bats — pure-function tests for bin/related-issues.
#
# The scoring, selection and citation helpers read standard input and write
# standard output. Each test sources the script in a fresh bash with
# forge_init stubbed, so no forge call can escape at source time.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
}

# New issue Q 519 about a history timeline, plus four earlier closed issues.
# 518, 517 and 512 share its vocabulary with decreasing overlap; 508 is
# unrelated.
series_fixture() {
  printf 'Q\t519\t%s\t%s\n' \
    'Frise histoire : alternance gauche/droite des cartes, rail pleine largeur' \
    'Les cartes seules alternent, slider par date, jalons, CTA'
  printf 'D\t518\t%s\t%s\n' \
    'Frise histoire : alternance gauche/droite des cartes' \
    'Les cartes alternent, slider par date, jalons'
  printf 'D\t517\t%s\t%s\n' \
    'Frise histoire : cartes alternance' \
    'slider par date, jalons'
  printf 'D\t512\t%s\t%s\n' \
    'Frise histoire' \
    'jalons'
  printf 'D\t508\t%s\t%s\n' \
    'Taxonomie : registres prise de parole' \
    'Registres et prise de parole'
}

@test "ri_rank: ranks the earlier issues of a series first" {
  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_rank' <<< "$(series_fixture)"
  assert_success
  [ "$(printf '%s\n' "$output" | cut -f2 | paste -sd, -)" = "518,517,512" ]
  # Every line is <score>\t<iid> with three decimals, strictly descending.
  printf '%s\n' "$output" | awk -F '\t' '
    $0 !~ /^[0-9]+\.[0-9][0-9][0-9]\t[0-9]+$/ { exit 1 }
    NR > 1 && $1 >= prev { exit 1 }
    { prev = $1 }
  '
}

@test "ri_rank: a query with no word of four letters or more yields nothing" {
  local input
  input=$(printf 'Q\t100\tfix\t\nD\t99\tfix\t\n')
  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_rank' <<< "$input"
  assert_success
  assert_output ""
}

@test "ri_rank: accented words tokenize deterministically" {
  local fixture first score
  fixture=$(printf 'Q\t200\t%s\t%s\nD\t199\t%s\t%s\n' \
    'Éditable Sveltia : même chose' '' \
    'éditable Sveltia, même' '')
  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_rank' <<< "$fixture"
  assert_success
  first="$output"
  [ "$(printf '%s\n' "$first" | wc -l | tr -d ' ')" = "1" ]
  [ "$(printf '%s\n' "$first" | cut -f2)" = "199" ]
  score=$(printf '%s\n' "$first" | cut -f1)
  awk -v s="$score" 'BEGIN { exit !(s + 0 > 0) }'
  # A second run on the same input gives byte-identical output.
  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_rank' <<< "$fixture"
  assert_success
  [ "$output" = "$first" ]
}

@test "ri_rank: equal scores sort by ascending IID" {
  local fixture
  fixture=$(printf 'Q\t100\talpha bravo\t\nD\t20\talpha bravo\t\nD\t10\talpha bravo\t\n')
  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_rank' <<< "$fixture"
  assert_success
  [ "$(printf '%s\n' "$output" | cut -f2 | paste -sd, -)" = "10,20" ]
}

@test "ri_select: keeps the best three above the floor and above half of the best" {
  local input expected
  input=$(printf '0.900\t41\n0.610\t42\n0.500\t43\n0.400\t44\n0.200\t45\n')
  expected=$(printf '0.900\t41\n0.610\t42\n0.500\t43')
  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_select 3 0.25' <<< "$input"
  assert_success
  assert_output "$expected"
}

@test "ri_select: honors max" {
  local input expected
  input=$(printf '0.900\t41\n0.800\t42\n0.700\t43\n')
  expected=$(printf '0.900\t41')
  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_select 1 0.25' <<< "$input"
  assert_success
  assert_output "$expected"
}

@test "ri_select: nothing below the floor" {
  local input
  input=$(printf '0.200\t41\n0.100\t42\n')
  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_select 3 0.25' <<< "$input"
  assert_success
  assert_output ""
}

@test "ri_cited_refs: unique, in order of first appearance" {
  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_cited_refs' \
    <<< 'see #120 and #130, again #120, then #7'
  assert_success
  assert_output "$(printf '120\n130\n7')"
}

@test "ri_cited_refs: hex colours are not references" {
  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_cited_refs' <<'EOF'
colour #0d1117, #000, #fff, id #12ab, it&#39;s, page#12, `#333` and #42

```
see #77
```
EOF
  assert_success
  assert_output "42"
}

@test "ri_cited_refs: no reference prints nothing and succeeds" {
  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_cited_refs' \
    <<< 'nothing to see in #0 or #fff here'
  assert_success
  assert_output ""
}
