#!/usr/bin/env bats
# test/related-issues.bats — tests for bin/related-issues.
#
# The scoring, selection and citation helpers read standard input and write
# standard output. The CLI tests stub the forge contract with shell functions
# defined before the script is sourced, so no forge call can escape and every
# call is recorded.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  bats_require_minimum_version 1.5.0
  STUB_DIR="$(mktemp -d)"
  stub_forge
}

teardown() {
  rm -rf "$STUB_DIR"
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

@test "ri_rank: a minimum shared-word count drops low-overlap documents" {
  local fixture
  fixture=$(printf 'Q\t100\t%s\t%s\nD\t10\t%s\t%s\nD\t11\t%s\t%s\n' \
    'alpha bravo charlie delta echo' '' \
    'alpha bravo charlie delta' 'unrelated prose here' \
    'alpha bravo charlie delta echo' 'unrelated prose here')
  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_rank' <<< "$fixture"
  assert_success
  [ "$(printf '%s\n' "$output" | cut -f2 | sort | paste -sd, -)" = "10,11" ]

  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_rank 5' <<< "$fixture"
  assert_success
  [ "$(printf '%s\n' "$output" | cut -f2)" = "11" ]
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

# line_of <fixed text> — line number of the first line of $output holding it.
line_of() {
  printf '%s\n' "$output" | grep -nF -- "$1" | head -n 1 | cut -d: -f1
}

@test "ri_digest: a validated spec gives the MR, TL;DR, exchange and Non-goals, in that order" {
  local issue notes
  notes=$(jq -n '[
    {
      id: 5,
      body: "CI status update <!-- boucle:state v=1 -->",
      author: { username: "ci-bot" }, system: true, created_at: "2026-01-05T10:00:00Z"
    },
    {
      id: 4,
      body: "The CTA opens the quiz",
      author: { username: "alice" }, system: false, created_at: "2026-01-04T10:00:00Z"
    },
    {
      id: 3,
      body: "<!-- boucle:triage v=1 -->\n## TL;DR\nThe CTA should open the quiz page.\n\n## Questions\nnone\n\n<details><summary>Detailed spec</summary>\n\n## Criteria\n\n### Acceptance\n- [ ] acceptance criterion\n\n### Must-haves\n- must-have item\n\n### Non-goals\n- do not change the scoring\n\n</details>\n\n## Metadata\n- Size — S",
      author: { username: "triage-agent" }, system: false, created_at: "2026-01-03T10:00:00Z"
    },
    {
      id: 2,
      body: "See the merge request https://forge.example/group/project/-/merge_requests/77 for details",
      author: { username: "ci-bot" }, system: true, created_at: "2026-01-02T10:00:00Z"
    }
  ]')
  issue=$(jq -n '{
    iid: 42,
    title: "Quiz CTA",
    description: "Original request that must stay out",
    state: "closed",
    labels: ["boucle:done"]
  }')

  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_digest "$1" "$2"' _ "$issue" "$notes"
  assert_success

  assert_output --partial "MR: https://forge.example/group/project/-/merge_requests/77"
  assert_output --partial "Spec (validated):"
  assert_output --partial "The CTA should open the quiz page."
  assert_output --partial "Exchange:"
  assert_output --partial "[alice] The CTA opens the quiz"
  assert_output --partial "Non-goals:"
  assert_output --partial "- do not change the scoring"

  [ "$(line_of 'MR: https://forge.example/group/project/-/merge_requests/77')" \
    -lt "$(line_of 'Spec (validated):')" ]
  [ "$(line_of 'Spec (validated):')" \
    -lt "$(line_of 'The CTA should open the quiz page.')" ]
  [ "$(line_of 'The CTA should open the quiz page.')" \
    -lt "$(line_of 'Exchange:')" ]
  [ "$(line_of 'Exchange:')" \
    -lt "$(line_of '[alice] The CTA opens the quiz')" ]
  [ "$(line_of '[alice] The CTA opens the quiz')" \
    -lt "$(line_of 'Non-goals:')" ]
  [ "$(line_of 'Non-goals:')" \
    -lt "$(line_of '- do not change the scoring')" ]

  refute_output --partial "CI status update"
  refute_output --partial "See the merge request"
  refute_output --partial "Original request that must stay out"
  refute_output --partial "acceptance criterion"
  refute_output --partial "must-have item"
  refute_output --partial "Detailed spec"
  refute_output --partial "boucle:triage"
  refute_output --partial "Size — S"
  refute_output --partial "[triage-agent]"
  refute_output --partial "[triage asked]"
}

@test "ri_digest: a spec without a validation label says so" {
  local notes gitlab_issue github_issue bare_issue gitlab_out
  notes=$(jq -n '[
    {
      id: 1,
      body: "<!-- boucle:triage v=1 -->\n## TL;DR\nSome summary.",
      author: { username: "triage" }, system: false, created_at: "2026-01-01T00:00:00Z"
    }
  ]')
  gitlab_issue='{"iid": 8, "title": "T", "description": "", "labels": ["boucle:needs-info"]}'
  github_issue='{"number": 8, "title": "T", "description": "", "labels": [{"name": "boucle:needs-info"}]}'
  bare_issue='{"iid": 8, "title": "T", "description": "", "labels": []}'

  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_digest "$1" "$2"' _ "$gitlab_issue" "$notes"
  assert_success
  assert_output --partial "Spec (not confirmed as validated):"
  assert_output --partial "Some summary."
  gitlab_out="$output"

  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_digest "$1" "$2"' _ "$github_issue" "$notes"
  assert_success
  [ "$output" = "$gitlab_out" ]

  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_digest "$1" "$2"' _ "$bare_issue" "$notes"
  assert_success
  [ "$output" = "$gitlab_out" ]

  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_digest "$1" "$2"' _ \
    '{"number": 8, "title": "T", "description": "", "labels": [{"name": "boucle:done"}]}' "$notes"
  assert_success
  assert_output --partial "Spec (validated):"
}

@test "ri_digest: a spec note without a TL;DR keeps its status line" {
  local notes issue
  notes=$(jq -n '[
    {
      id: 1,
      body: "<!-- boucle:triage v=1 -->\n## Questions\nnone",
      author: { username: "triage" }, system: false, created_at: "2026-01-01T00:00:00Z"
    }
  ]')
  issue='{"iid": 3, "title": "T", "description": "Ignored original", "labels": ["boucle:done"]}'
  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_digest "$1" "$2"' _ "$issue" "$notes"
  assert_success
  assert_output "Spec (validated):"
}

@test "ri_digest: an answer comes with the questions it answers" {
  local issue notes q
  issue='{"iid": 6, "title": "T", "description": "", "labels": []}'

  notes=$(jq -n '[
    {
      id: 3,
      body: "<!-- boucle:triage v=1 -->\n## TL;DR\nNewer summary.\n\n## Questions\nnone",
      author: { username: "triage" }, system: false, created_at: "2026-01-03T00:00:00Z"
    },
    {
      id: 2,
      body: "1 - yes, 2 - ALL",
      author: { username: "alice" }, system: false, created_at: "2026-01-02T00:00:00Z"
    },
    {
      id: 1,
      body: "<!-- boucle:triage v=1 -->\n## TL;DR\nOlder summary.\n\n## Questions\n1. Should it persist?\n2. Which store?",
      author: { username: "triage" }, system: false, created_at: "2026-01-01T00:00:00Z"
    }
  ]')
  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_digest "$1" "$2"' _ "$issue" "$notes"
  assert_success
  assert_output --partial "Spec (not confirmed as validated):"
  assert_output --partial "Newer summary."
  refute_output --partial "Older summary."
  assert_output --partial "[triage asked] 1. Should it persist? 2. Which store?"
  assert_output --partial "[alice] 1 - yes, 2 - ALL"
  [ "$(line_of '[triage asked] 1. Should it persist? 2. Which store?')" \
    -lt "$(line_of '[alice] 1 - yes, 2 - ALL')" ]

  # A Questions section of "none" or "- none" asks nothing.
  for q in "none" "- none"; do
    notes=$(jq -n --arg q "$q" '[
      {
        id: 2,
        body: "answer after none",
        author: { username: "alice" }, system: false, created_at: "2026-01-02T00:00:00Z"
      },
      {
        id: 1,
        body: ("<!-- boucle:triage v=1 -->\n## TL;DR\nSummary.\n\n## Questions\n" + $q),
        author: { username: "triage" }, system: false, created_at: "2026-01-01T00:00:00Z"
      }
    ]')
    run bash -c 'forge_init() { :; }; source bin/related-issues; ri_digest "$1" "$2"' _ "$issue" "$notes"
    assert_success
    assert_output --partial "Summary."
    assert_output --partial "[alice] answer after none"
    refute_output --partial "[triage asked]"
  done

  # The same triage note's questions are printed once, before the first answer.
  notes=$(jq -n '[
    {
      id: 4,
      body: "answer two",
      author: { username: "bob" }, system: false, created_at: "2026-01-03T00:00:00Z"
    },
    {
      id: 3,
      body: "answer one",
      author: { username: "alice" }, system: false, created_at: "2026-01-02T00:00:00Z"
    },
    {
      id: 2,
      body: "<!-- boucle:triage v=1 -->\n## TL;DR\nSummary.\n\n## Questions\n1. One question?",
      author: { username: "triage" }, system: false, created_at: "2026-01-01T00:00:00Z"
    }
  ]')
  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_digest "$1" "$2"' _ "$issue" "$notes"
  assert_success
  [ "$(printf '%s\n' "$output" | grep -cF '[triage asked] ')" = "1" ]
  [ "$(line_of '[triage asked] 1. One question?')" -lt "$(line_of '[alice] answer one')" ]
  [ "$(line_of '[alice] answer one')" -lt "$(line_of '[bob] answer two')" ]
}

@test "ri_digest: at most three human notes" {
  local issue notes
  issue='{"iid": 11, "title": "T", "description": "", "labels": []}'
  notes=$(jq -n '[
    {
      id: 6,
      body: "amendment: use the new label",
      author: { username: "alice" }, system: false, created_at: "2026-01-05T00:00:00Z"
    },
    {
      id: 5,
      body: "third note",
      author: { username: "alice" }, system: false, created_at: "2026-01-04T00:00:00Z"
    },
    {
      id: 4,
      body: "second note",
      author: { username: "alice" }, system: false, created_at: "2026-01-03T00:00:00Z"
    },
    {
      id: 3,
      body: "first note",
      author: { username: "alice" }, system: false, created_at: "2026-01-02T00:00:00Z"
    },
    {
      id: 2,
      body: "<!-- boucle:triage v=1 -->\n## TL;DR\nSummary.",
      author: { username: "triage" }, system: false, created_at: "2026-01-01T00:00:00Z"
    }
  ]')
  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_digest "$1" "$2"' _ "$issue" "$notes"
  assert_success
  assert_output --partial "[alice] second note"
  assert_output --partial "[alice] third note"
  assert_output --partial "[alice] amendment: use the new label"
  refute_output --partial "first note"
  [ "$(line_of '[alice] second note')" -lt "$(line_of '[alice] third note')" ]
  [ "$(line_of '[alice] third note')" \
    -lt "$(line_of '[alice] amendment: use the new label')" ]
}

@test "ri_digest: a note of the bot account is not human" {
  local issue notes
  issue='{"iid": 12, "title": "T", "description": "", "labels": []}'
  notes=$(jq -n '[
    {
      id: 3,
      body: "bot unmarked message",
      author: { username: "bot" }, system: false, created_at: "2026-01-03T00:00:00Z"
    },
    {
      id: 2,
      body: "alice message",
      author: { username: "alice" }, system: false, created_at: "2026-01-02T00:00:00Z"
    }
  ]')

  run env -u BOUCLE_MONO_USER BOUCLE_BOT_USERNAME=bot \
    bash -c 'forge_init() { :; }; source bin/related-issues; ri_digest "$1" "$2"' _ "$issue" "$notes"
  assert_success
  assert_output --partial "[alice] alice message"
  refute_output --partial "bot unmarked message"
  refute_output --partial "[bot]"

  run env BOUCLE_BOT_USERNAME=bot BOUCLE_MONO_USER=false \
    bash -c 'forge_init() { :; }; source bin/related-issues; ri_digest "$1" "$2"' _ "$issue" "$notes"
  assert_success
  assert_output --partial "[alice] alice message"
  refute_output --partial "bot unmarked message"

  run env BOUCLE_BOT_USERNAME=bot BOUCLE_MONO_USER=true \
    bash -c 'forge_init() { :; }; source bin/related-issues; ri_digest "$1" "$2"' _ "$issue" "$notes"
  assert_success
  assert_output --partial "[alice] alice message"
  assert_output --partial "[bot] bot unmarked message"
  [ "$(line_of '[alice] alice message')" -lt "$(line_of '[bot] bot unmarked message')" ]
}

@test "ri_digest: no spec puts the exchange before the Objective section, then before the original request" {
  local issue notes header
  notes=$(jq -n '[
    {
      id: 2,
      body: "please build it",
      author: { username: "alice" }, system: false, created_at: "2026-01-02T00:00:00Z"
    }
  ]')

  for header in Objective Objectif; do
    issue=$(jq -n --arg d "## $header
Build the quiz CTA

## Notes
hidden outline" '{iid: 15, title: "T", description: $d, labels: []}')
    run bash -c 'forge_init() { :; }; source bin/related-issues; ri_digest "$1" "$2"' _ "$issue" "$notes"
    assert_success
    assert_output --partial "Exchange:"
    assert_output --partial "Objective:"
    assert_output --partial "Build the quiz CTA"
    assert_output --partial "[alice] please build it"
    refute_output --partial "Original request:"
    refute_output --partial "hidden outline"
    [ "$(line_of 'Exchange:')" -lt "$(line_of 'Objective:')" ]
    [ "$(line_of '[alice] please build it')" -lt "$(line_of 'Objective:')" ]
  done

  issue='{"iid": 15, "title": "T", "description": "Please add the quiz CTA to the page.", "labels": []}'
  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_digest "$1" "$2"' _ "$issue" "$notes"
  assert_success
  assert_output --partial "Exchange:"
  assert_output --partial "Original request:"
  assert_output --partial "Please add the quiz CTA to the page."
  refute_output --partial "Objective:"
  [ "$(line_of 'Exchange:')" -lt "$(line_of 'Original request:')" ]
  [ "$(line_of '[alice] please build it')" -lt "$(line_of 'Original request:')" ]
}

@test "ri_digest: long material keeps the TL;DR and the three newest notes within 2000 characters" {
  local fill tldr questions nongoals n1 n2 n3 issue notes
  fill=$(printf 'x%.0s' {1..900})
  tldr="TLDRSTART-${fill}"
  questions="QSTART-${fill}"
  nongoals="NGSTART-${fill}"
  n1="NOTEONESTART-${fill}"
  n2="NOTETWOSTART-${fill}"
  n3="NOTETHREESTART-${fill}"

  notes=$(jq -n \
    --arg tldr "$tldr" --arg q "$questions" --arg ng "$nongoals" \
    --arg n1 "$n1" --arg n2 "$n2" --arg n3 "$n3" '[
    {
      id: 5,
      body: $n3,
      author: { username: "carol" }, system: false, created_at: "2026-01-04T00:00:00Z"
    },
    {
      id: 4,
      body: $n2,
      author: { username: "bob" }, system: false, created_at: "2026-01-03T00:00:00Z"
    },
    {
      id: 3,
      body: $n1,
      author: { username: "alice" }, system: false, created_at: "2026-01-02T00:00:00Z"
    },
    {
      id: 2,
      body: ("<!-- boucle:triage v=1 -->\n## TL;DR\n" + $tldr
        + "\n\n## Questions\n" + $q
        + "\n\n<details><summary>Detailed spec</summary>\n\n## Criteria\n\n### Non-goals\n" + $ng
        + "\n\n</details>"),
      author: { username: "triage" }, system: false, created_at: "2026-01-01T00:00:00Z"
    }
  ]')
  issue='{"iid": 16, "title": "T", "description": "", "labels": ["boucle:done"]}'

  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_cap "$(ri_digest "$1" "$2")" 1800' \
    _ "$issue" "$notes"
  assert_success
  assert_output --partial "Spec (validated):"
  [[ "$output" == *"TLDRSTART"* ]]
  [[ "$output" == *"[alice] NOTEONESTART"* ]]
  [[ "$output" == *"[bob] NOTETWOSTART"* ]]
  [[ "$output" == *"[carol] NOTETHREESTART"* ]]
  [ "$(printf '%s' "$output" | LC_ALL=C.utf8 wc -m | tr -d ' ')" -le 1800 ]
}

@test "ri_digest: GitHub and GitLab shapes, null body, empty notes" {
  run --separate-stderr bash -c 'forge_init() { :; }; source bin/related-issues; ri_digest "$1" "$2"' _ \
    '{"iid": 7, "title": "T", "description": null, "labels": ["boucle:done"]}' '[]'
  assert_success
  assert_output "Spec (validated): text not found"
  [ -z "$stderr" ]

  run --separate-stderr bash -c 'forge_init() { :; }; source bin/related-issues; ri_digest "$1" "$2"' _ \
    '{"number": 7, "title": "T", "description": null, "labels": [{"name": "boucle:done"}]}' '[]'
  assert_success
  assert_output "Spec (validated): text not found"
  [ -z "$stderr" ]
}

@test "ri_digest: every numbered question of a triage note starts on the asked line" {
  local issue notes pad q1 q2 q3
  pad=$(printf 'x%.0s' {1..300})
  q1="1. QONE-${pad}"
  q2="2. QTWO-${pad}"
  q3="3. QTHREE-${pad}"
  issue='{"iid": 21, "title": "T", "description": "", "labels": []}'
  notes=$(jq -n --arg q1 "$q1" --arg q2 "$q2" --arg q3 "$q3" '[
    {
      id: 2,
      body: "1 - yes, 2 - ALL",
      author: { username: "alice" }, system: false, created_at: "2026-01-02T00:00:00Z"
    },
    {
      id: 1,
      body: ("<!-- boucle:triage v=1 -->\n## TL;DR\nSummary.\n\n## Questions\n"
        + $q1 + "\n" + $q2 + "\n" + $q3),
      author: { username: "triage" }, system: false, created_at: "2026-01-01T00:00:00Z"
    }
  ]')
  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_digest "$1" "$2"' _ "$issue" "$notes"
  assert_success
  assert_output --partial "[triage asked] 1. QONE-"
  assert_output --partial "2. QTWO-"
  assert_output --partial "3. QTHREE-"
  [ "$(line_of '[triage asked] 1. QONE-')" -lt "$(line_of '[alice] 1 - yes, 2 - ALL')" ]
}

@test "ri_digest: bulleted questions with a wrapped continuation line stay one item" {
  local issue notes pad continuation
  pad=$(printf 'a%.0s' {1..200})
  continuation="  CONTSTART${pad}"
  issue='{"iid": 22, "title": "T", "description": "", "labels": []}'
  notes=$(jq -n --arg cont "$continuation" '[
    {
      id: 2,
      body: "answer",
      author: { username: "alice" }, system: false, created_at: "2026-01-02T00:00:00Z"
    },
    {
      id: 1,
      body: ("<!-- boucle:triage v=1 -->\n## TL;DR\nSummary.\n\n## Questions\n"
        + "- FIRSTLINE\n" + $cont + "\n- SECONDITEM"),
      author: { username: "triage" }, system: false, created_at: "2026-01-01T00:00:00Z"
    }
  ]')
  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_digest "$1" "$2"' _ "$issue" "$notes"
  assert_success
  assert_output --partial "[triage asked] - FIRSTLINE CONTSTART"
  assert_output --partial "- SECONDITEM"
  # One capped item only: the continuation belongs to the first bullet,
  # not to an item of its own.
  [ "$(printf '%s\n' "$output" | grep -oF ' […]' | wc -l | tr -d ' ')" = "1" ]
}

@test "ri_digest: two triage rounds share the 600-character asked budget" {
  local issue notes pad line text
  pad=$(printf 'y%.0s' {1..300})
  issue='{"iid": 23, "title": "T", "description": "", "labels": []}'
  notes=$(jq -n --arg pad "$pad" '[
    {
      id: 4,
      body: "answer two",
      author: { username: "bob" }, system: false, created_at: "2026-01-04T00:00:00Z"
    },
    {
      id: 3,
      body: ("<!-- boucle:triage v=1 -->\n## TL;DR\nSecond summary.\n\n## Questions\n"
        + "1. R2ONE-" + $pad + "\n2. R2TWO-" + $pad + "\n3. R2THREE-" + $pad),
      author: { username: "triage" }, system: false, created_at: "2026-01-03T00:00:00Z"
    },
    {
      id: 2,
      body: "answer one",
      author: { username: "alice" }, system: false, created_at: "2026-01-02T00:00:00Z"
    },
    {
      id: 1,
      body: ("<!-- boucle:triage v=1 -->\n## TL;DR\nFirst summary.\n\n## Questions\n"
        + "1. R1ONE-" + $pad + "\n2. R1TWO-" + $pad + "\n3. R1THREE-" + $pad),
      author: { username: "triage" }, system: false, created_at: "2026-01-01T00:00:00Z"
    }
  ]')
  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_digest "$1" "$2"' _ "$issue" "$notes"
  assert_success
  assert_output --partial "R1ONE-"
  assert_output --partial "R1TWO-"
  assert_output --partial "R1THREE-"
  assert_output --partial "R2ONE-"
  assert_output --partial "R2TWO-"
  assert_output --partial "R2THREE-"
  [ "$(printf '%s\n' "$output" | grep -cF '[triage asked] ')" = "2" ]
  while IFS= read -r line; do
    text="${line#*] }"
    [ "$(printf '%s' "$text" | LC_ALL=C.utf8 wc -m | tr -d ' ')" -le 300 ]
  done <<< "$(printf '%s\n' "$output" | grep -F '[triage asked] ')"
}

@test "ri_cap: truncates at 2000 characters, never inside a character, and says so" {
  local text
  text=$(printf 'é%.0s' {1..3000})
  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_cap "$1" 2000' _ "$text"
  assert_success
  [ "$(printf '%s' "$output" | LC_ALL=C.utf8 wc -m | tr -d ' ')" -le 2000 ]
  printf '%s' "$output" | iconv -f UTF-8 -t UTF-8 > /dev/null
  [[ "$output" == *" […]" ]]
}

@test "ri_cap: short text is unchanged" {
  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_cap "$1" 10' _ "short"
  assert_success
  assert_output "short"
}

# ── delivery records are not exchange ─────────────────────────────────────

@test "ri_digest: a delivery note at closing is dropped from the exchange, its MR URL stays" {
  local issue notes
  issue='{"iid": 50, "title": "T", "description": "", "state": "closed", "closed_at": "2026-01-05T10:00:00Z", "labels": ["boucle:done"]}'
  notes=$(jq -n '[
    {id: 3, body: "Merge verified: commit 1a2b3c4, MR !583 https://forge.example/group/project/-/merge_requests/583",
     author: {username: "tool"}, system: false, created_at: "2026-01-05T10:00:00.442Z"},
    {id: 2, body: "<!-- boucle:triage v=1 -->\n## Questions\n1. Is it ready?",
     author: {username: "triage"}, system: false, created_at: "2026-01-05T09:30:00Z"},
    {id: 1, body: "We ship it.", author: {username: "alice"}, system: false,
     created_at: "2026-01-05T09:00:00Z"}
  ]')

  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_digest "$1" "$2"' _ "$issue" "$notes"
  assert_success
  assert_output --partial "MR: https://forge.example/group/project/-/merge_requests/583"
  assert_output --partial "[alice] We ship it."
  refute_output --partial "Merge verified"
  refute_output --partial "[tool]"
  # The dropped note does not drag in the questions it would have answered.
  refute_output --partial "[triage asked]"
}

@test "ri_digest: a refusal written at closing without an MR or commit reference is kept" {
  local issue notes
  issue='{"iid": 51, "title": "T", "description": "", "state": "closed", "closed_at": "2026-01-05T10:00:00Z", "labels": []}'
  notes=$(jq -n '[
    {id: 1, body: "I refuse this: it is not ready to ship.",
     author: {username: "alice"}, system: false, created_at: "2026-01-05T10:05:00Z"}
  ]')

  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_digest "$1" "$2"' _ "$issue" "$notes"
  assert_success
  assert_output --partial "[alice] I refuse this: it is not ready to ship."
}

@test "ri_digest: a note with an MR reference an hour before closing is kept" {
  local issue notes
  issue='{"iid": 52, "title": "T", "description": "", "state": "closed", "closed_at": "2026-01-05T10:00:00Z", "labels": []}'
  notes=$(jq -n '[
    {id: 1, body: "Merge verified: commit 1a2b3c4, MR !583",
     author: {username: "tool"}, system: false, created_at: "2026-01-05T09:00:00Z"}
  ]')

  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_digest "$1" "$2"' _ "$issue" "$notes"
  assert_success
  assert_output --partial "[tool] Merge verified: commit 1a2b3c4, MR !583"
}

@test "ri_digest: an open issue drops no delivery-like note" {
  local issue notes
  issue='{"iid": 53, "title": "T", "description": "", "state": "open", "closed_at": null, "labels": []}'
  notes=$(jq -n '[
    {id: 1, body: "Merge verified: commit 1a2b3c4, MR !583",
     author: {username: "tool"}, system: false, created_at: "2026-01-05T10:00:00Z"}
  ]')

  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_digest "$1" "$2"' _ "$issue" "$notes"
  assert_success
  assert_output --partial "[tool] Merge verified: commit 1a2b3c4, MR !583"
}

@test "ri_digest: each delivery reference form is recognised" {
  local issue notes body
  issue='{"iid": 54, "title": "T", "description": "", "state": "closed", "closed_at": "2026-01-05T10:00:00Z", "labels": []}'
  for body in "MR !583 DELIVERED" "see https://forge.example/x/pull/42 DELIVERED" \
    "commit abc1234 DELIVERED"; do
    notes=$(jq -n --arg body "$body" '[
      {id: 2, body: $body, author: {username: "tool"}, system: false,
       created_at: "2026-01-05T10:00:00Z"},
      {id: 1, body: "We ship it.", author: {username: "alice"}, system: false,
       created_at: "2026-01-05T09:00:00Z"}
    ]')
    run bash -c 'forge_init() { :; }; source bin/related-issues; ri_digest "$1" "$2"' _ "$issue" "$notes"
    assert_success
    assert_output --partial "[alice] We ship it."
    refute_output --partial "DELIVERED"
  done
}

@test "ri_digest: delivery timestamps accept offsets and are kept when unparseable" {
  local issue notes
  issue='{"iid": 55, "title": "T", "description": "", "state": "closed", "closed_at": "2026-01-05T10:05:00Z", "labels": []}'
  notes=$(jq -n '[
    {id: 3, body: "OFFSET commit 9876abc", author: {username: "tool"},
     system: false, created_at: "2026-01-05T11:02:00+01:00"},
    {id: 2, body: "GARBAGE commit def5678", author: {username: "tool"},
     system: false, created_at: "not-a-date"},
    {id: 1, body: "We ship it.", author: {username: "alice"},
     system: false, created_at: "2026-01-05T09:00:00Z"}
  ]')

  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_digest "$1" "$2"' _ "$issue" "$notes"
  assert_success
  assert_output --partial "[alice] We ship it."
  assert_output --partial "GARBAGE commit def5678"
  refute_output --partial "OFFSET"
}

@test "ri_full: every answer comes with its questions, uncut" {
  local issue notes long
  long=$(printf 'w%.0s' {1..300})
  issue=$(jq -n '{iid: 7, state: "closed", labels: ["boucle:done"], description: "Ask."}')
  notes=$(jq -n --arg long "$long" '[
    {body: "<!-- boucle:triage v=1 -->\n## Questions\nnone", author: {username: "bot"},
      system: false, created_at: "2026-01-01T03:00:00Z"},
    {body: "1 - yes, 2 - ALL", author: {username: "alice"},
      system: false, created_at: "2026-01-01T02:00:00Z"},
    {body: ("<!-- boucle:triage v=1 -->\n## Questions\n1. First \($long)END?\n2. Which scope?"),
      author: {username: "bot"}, system: false, created_at: "2026-01-01T01:00:00Z"}]')
  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_full "$1" "$2"' _ "$issue" "$notes"
  assert_success
  [[ "$output" == *"[triage asked]"*"wEND?"*"2. Which scope?"*"[alice] 1 - yes, 2 - ALL"* ]]
  [ "$(printf '%s\n' "$output" | grep -c 'triage asked')" -eq 1 ]
}

@test "digest and full view: a validated issue without its spec note says so" {
  local issue notes view
  issue=$(jq -n '{iid: 7, state: "closed", labels: ["boucle:done"],
    description: "## Objective\nThe first request."}')
  notes=$(jq -n '[{body: "Keep it blue.", author: {username: "alice"},
    system: false, created_at: "2026-01-01T00:00:00Z"}]')
  for view in ri_digest ri_full; do
    run bash -c 'forge_init() { :; }; source bin/related-issues; "$1" "$2" "$3"' \
      _ "$view" "$issue" "$notes"
    assert_success
    assert_line "Spec (validated): text not found"
    assert_output --partial "Keep it blue."
    assert_output --partial "The first request."
  done
  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_digest "$1" "$2"' \
    _ "$(jq -c '.labels = []' <<< "$issue")" "$notes"
  refute_output --partial "Spec ("
}

@test "ri_full: keeps a delivery note hidden from the digest" {
  local issue notes
  issue='{"iid": 56, "title": "T", "description": "", "state": "closed", "closed_at": "2026-01-05T10:00:00Z", "labels": ["boucle:done"]}'
  notes=$(jq -n '[
    {id: 2, body: "Merge verified: commit 1a2b3c4, MR !583",
     author: {username: "tool"}, system: false, created_at: "2026-01-05T10:00:00Z"},
    {id: 1, body: "We ship it.", author: {username: "alice"}, system: false,
     created_at: "2026-01-05T09:00:00Z"}
  ]')

  run bash -c 'forge_init() { :; }; source bin/related-issues; ri_full "$1" "$2"' _ "$issue" "$notes"
  assert_success
  assert_output --partial "Exchange:"
  assert_output --partial "[tool] Merge verified: commit 1a2b3c4, MR !583"
  assert_output --partial "[alice] We ship it."
}

# ── CLI fixtures ──────────────────────────────────────────────────────────
#
# The CLI tests stub the forge contract with shell functions that read JSON
# fixtures from $STUB_DIR and append every call to $STUB_DIR/calls.log. The
# stubs are defined before bin/related-issues is sourced, so its bootstrap
# sees forge_issue_get already defined and never loads a backend. No network,
# no gh/glab.

stub_forge() {
  cat > "$STUB_DIR/stub.sh" <<'STUB'
forge_issue_get() {
  printf 'get %s\n' "$1" >> "$STUB_DIR/calls.log"
  if [ -f "$STUB_DIR/issue-$1.json" ]; then cat "$STUB_DIR/issue-$1.json"; fi
  return 0
}

forge_issue_notes() {
  printf 'notes %s\n' "$1" >> "$STUB_DIR/calls.log"
  if [ -f "$STUB_DIR/notes-$1.json" ]; then
    cat "$STUB_DIR/notes-$1.json"
  else
    echo '[]'
  fi
  return 0
}

forge_issue_list_closed_recent() {
  printf 'window\n' >> "$STUB_DIR/calls.log"
  if [ -f "$STUB_DIR/window.json" ]; then
    cat "$STUB_DIR/window.json"
  else
    echo '[]'
  fi
  return "$(cat "$STUB_DIR/window-status" 2>/dev/null || echo 0)"
}
STUB
}

# issue_fixture <iid> <title> <body> [state] [closed_at] [labels_json]
# closed_at defaults to a fixed date; pass "" for null.
issue_fixture() {
  local iid="$1" title="$2" body="$3" state="${4:-closed}"
  local closed_at="${5-2026-01-05T10:00:00Z}" labels="${6:-[]}"
  jq -n --argjson iid "$iid" --arg title "$title" --arg body "$body" \
    --arg state "$state" --arg closed_at "$closed_at" --argjson labels "$labels" \
    '{iid: $iid, title: $title, description: $body, state: $state,
      closed_at: (if $closed_at == "" then null else $closed_at end),
      labels: $labels}' > "$STUB_DIR/issue-$iid.json"
}

# series_window — three earlier issues of a series with decreasing overlap
# (518 > 517 > 512) and two unrelated ones. Scores with the query below:
# 518 1.873, 517 1.520, 512 1.126; the relative floor keeps all three.
series_window() {
  jq -n '[
    {iid: 518, title: "Frise histoire alternance cartes slider jalons",
     description: "Les cartes alternent slider date jalons",
     state: "closed", closed_at: "2026-01-05T10:00:00Z", labels: []},
    {iid: 517, title: "Frise histoire alternance cartes",
     description: "slider date jalons",
     state: "closed", closed_at: "2026-01-04T10:00:00Z", labels: []},
    {iid: 512, title: "Frise histoire cartes",
     description: "slider jalons",
     state: "closed", closed_at: "2026-01-03T10:00:00Z", labels: []},
    {iid: 508, title: "Taxonomie registres prise parole",
     description: "Registres et prise de parole",
     state: "closed", closed_at: "2026-01-02T10:00:00Z", labels: []},
    {iid: 500, title: "Randonnee montagne",
     description: "Sentiers balises",
     state: "closed", closed_at: "2026-01-01T10:00:00Z", labels: []}
  ]' > "$STUB_DIR/window.json"
}

# five_window — five issues that all clear the floor for the series query.
five_window() {
  jq -n '[
    {iid: 518, title: "Frise histoire alternance cartes slider jalons",
     description: "Les cartes alternent slider date jalons",
     state: "closed", closed_at: "2026-01-05T10:00:00Z", labels: []},
    {iid: 517, title: "Frise histoire alternance cartes slider",
     description: "Les cartes alternent date jalons",
     state: "closed", closed_at: "2026-01-04T10:00:00Z", labels: []},
    {iid: 512, title: "Frise histoire alternance cartes jalons",
     description: "slider date",
     state: "closed", closed_at: "2026-01-03T10:00:00Z", labels: []},
    {iid: 511, title: "Frise histoire cartes slider jalons",
     description: "alternent date",
     state: "closed", closed_at: "2026-01-02T10:00:00Z", labels: []},
    {iid: 510, title: "Frise histoire alternance slider",
     description: "cartes jalons",
     state: "closed", closed_at: "2026-01-01T10:00:00Z", labels: []}
  ]' > "$STUB_DIR/window.json"
}

# new_series_issue — the new issue the series tests rank against.
new_series_issue() {
  issue_fixture 519 "Frise histoire alternance cartes slider jalons" \
    "Les cartes alternent slider date jalons" open ""
}

# ri_cli <ri_main args...> — run the CLI with the stubbed forge.
ri_cli() {
  run --separate-stderr env STUB_DIR="$STUB_DIR" bash -c '
    . "$STUB_DIR/stub.sh"
    source bin/related-issues
    ri_main "$@"
  ' _ "$@"
}

# ri_cli_env <VAR=value>... -- <ri_main args...>
ri_cli_env() {
  local -a vars=()
  while [ "$1" != "--" ]; do
    vars+=("$1")
    shift
  done
  shift
  run --separate-stderr env STUB_DIR="$STUB_DIR" "${vars[@]}" bash -c '
    . "$STUB_DIR/stub.sh"
    source bin/related-issues
    ri_main "$@"
  ' _ "$@"
}

# digest_lines <output> — the digest text after the [related] line and blank.
digest_lines() {
  printf '%s\n' "$1" | sed '1,2d'
}

# ── automatic mode ────────────────────────────────────────────────────────

@test "auto: a cited issue is kept whatever its score or state" {
  new_series_issue
  issue_fixture 400 "Open feature request" "Unrelated words entirely" open ""
  jq -n '[{iid: 508, title: "Taxonomie registres prise parole",
    description: "Registres et prise de parole", state: "closed",
    closed_at: "2026-01-02T10:00:00Z", labels: []}]' > "$STUB_DIR/window.json"
  jq -n '[{id: 1, body: "Prior art: #400.", author: {username: "alice"},
    system: false, created_at: "2026-01-01T00:00:00Z"}]' > "$STUB_DIR/notes-519.json"

  ri_cli 519

  assert_success
  [ -z "$stderr" ]
  [ "$(printf '%s\n' "$output" | head -n1)" = "[related] cited=400 similar=- window=1" ]
  [ -z "$(printf '%s\n' "$output" | sed -n '2p')" ]
  assert_output --partial "#400 — Open feature request — open — cited in this issue"
  [ "$(printf '%s\n' "$output" | grep -o '^#[0-9]*')" = "#400" ]
}

@test "auto: the earlier issues of the series are the first three similar, with their score" {
  new_series_issue
  series_window

  ri_cli 519

  assert_success
  [ -z "$stderr" ]
  [ "$(printf '%s\n' "$output" | head -n1)" = \
    "[related] cited=- similar=518:1.873,517:1.520,512:1.126 window=5" ]
  [ "$(printf '%s\n' "$output" | grep -o '^#[0-9]*' | paste -sd, -)" = "#518,#517,#512" ]
  assert_output --partial "#518 — Frise histoire alternance cartes slider jalons — closed 2026-01-05 — similarity 1.873"
}

@test "auto: nothing above the threshold gives the cited issues only" {
  new_series_issue
  jq -n '[{iid: 508, title: "Taxonomie registres prise parole",
    description: "Registres et prise de parole", state: "closed",
    closed_at: "2026-01-02T10:00:00Z", labels: []}]' > "$STUB_DIR/window.json"
  issue_fixture 400 "Open feature request" "Unrelated words entirely" open ""
  jq -n '[{id: 1, body: "Prior art: #400.", author: {username: "alice"},
    system: false, created_at: "2026-01-01T00:00:00Z"}]' > "$STUB_DIR/notes-519.json"

  ri_cli 519

  assert_success
  [ -z "$stderr" ]
  [ "$(printf '%s\n' "$output" | grep -o '^#[0-9]*' | paste -sd, -)" = "#400" ]
  [ "$(printf '%s\n' "$output" | head -n1)" = "[related] cited=400 similar=- window=1" ]
}

@test "auto: nothing at all when none is cited" {
  new_series_issue
  jq -n '[{iid: 508, title: "Taxonomie registres prise parole",
    description: "Registres et prise de parole", state: "closed",
    closed_at: "2026-01-02T10:00:00Z", labels: []}]' > "$STUB_DIR/window.json"

  ri_cli 519 --state "$STUB_DIR/state"

  assert_success
  [ -z "$stderr" ]
  assert_output ""
  [ "$(cat "$STUB_DIR/state")" = "$(printf 'source=none\nrefs=')" ]
}

@test "auto: at most five digests, cited first, never the issue itself" {
  new_series_issue
  five_window
  issue_fixture 1 "First cited" "Unrelated one" open ""
  issue_fixture 2 "Second cited" "Unrelated two" open ""
  issue_fixture 3 "Third cited" "Unrelated three" open ""
  jq -n '[
    {id: 2, body: "Also see my own #519.", author: {username: "alice"},
     system: false, created_at: "2026-01-02T00:00:00Z"},
    {id: 1, body: "Cited: #1 #2 #3", author: {username: "alice"},
     system: false, created_at: "2026-01-01T00:00:00Z"}
  ]' > "$STUB_DIR/notes-519.json"

  ri_cli 519

  assert_success
  [ -z "$stderr" ]
  [ "$(printf '%s\n' "$output" | grep -o '^#[0-9]*' | paste -sd, -)" = "#1,#2,#3,#518,#517" ]
  [ "$(printf '%s\n' "$output" | head -n1)" = \
    "[related] cited=1,2,3 similar=518:1.882,517:1.738 window=5" ]
  refute_output --partial "#519"
}

@test "auto: an unknown cited IID is skipped with a warning and exit 0" {
  new_series_issue
  jq -n '[]' > "$STUB_DIR/window.json"
  issue_fixture 400 "Open feature request" "Unrelated words entirely" open ""
  jq -n '[{id: 1, body: "Prior art: #400 and #999.",
    author: {username: "alice"}, system: false,
    created_at: "2026-01-01T00:00:00Z"}]' > "$STUB_DIR/notes-519.json"

  ri_cli 519 --state "$STUB_DIR/state"

  assert_success
  assert_output --partial "#400 — Open feature request — open — cited in this issue"
  refute_output --partial "#999"
  [ "$(printf '%s\n' "$output" | head -n1)" = "[related] cited=400 similar=- window=0" ]
  [ "$(cat "$STUB_DIR/state")" = "$(printf 'source=matched\nrefs=400')" ]
  printf '%s' "$stderr" | grep -qF '999'
}

@test "auto: a cited pull request number is skipped" {
  new_series_issue
  jq -n '[]' > "$STUB_DIR/window.json"
  jq -n '{number: 123, title: "A pull request", state: "open", closed_at: null,
    labels: [], description: "", pull_request: {url: "https://forge/pull/123"}}' \
    > "$STUB_DIR/issue-123.json"
  issue_fixture 400 "Open feature request" "Unrelated words entirely" open ""
  jq -n '[{id: 1, body: "See #123 and #400.", author: {username: "alice"},
    system: false, created_at: "2026-01-01T00:00:00Z"}]' > "$STUB_DIR/notes-519.json"

  ri_cli 519

  assert_success
  assert_output --partial "#400 — Open feature request — open — cited in this issue"
  refute_output --partial "#123"
  printf '%s' "$stderr" | grep -qF '123'
}

@test "auto: unknown and pull request numbers use none of the five places" {
  new_series_issue
  jq -n '[]' > "$STUB_DIR/window.json"
  jq -n '{number: 123, title: "A pull request", state: "open",
    pull_request: {url: "https://forge/pull/123"}}' > "$STUB_DIR/issue-123.json"
  local n
  for n in 401 402 403 404 405 406; do
    issue_fixture "$n" "Open request $n" "Unrelated words entirely" open ""
  done
  jq -n '[{id: 1, body: "See #123, #998, #999, #401, #402, #403, #404, #405, #406.",
    author: {username: "alice"}, system: false,
    created_at: "2026-01-01T00:00:00Z"}]' > "$STUB_DIR/notes-519.json"

  ri_cli 519

  assert_success
  [ "$(printf '%s\n' "$output" | head -n1)" = \
    "[related] cited=401,402,403,404,405 similar=- window=0" ]
}

@test "auto: at most ten cited numbers are looked up" {
  new_series_issue
  jq -n '[]' > "$STUB_DIR/window.json"
  issue_fixture 400 "Open feature request" "Unrelated words entirely" open ""
  jq -n '[{id: 1, author: {username: "alice"}, system: false,
    body: "#901 #902 #903 #904 #905 #906 #907 #908 #909 #910 #400",
    created_at: "2026-01-01T00:00:00Z"}]' > "$STUB_DIR/notes-519.json"

  ri_cli 519

  assert_success
  refute_output --partial "#400"
  [ "$(printf '%s\n' "$stderr" | grep -c 'cannot read issue')" -eq 10 ]
}

@test "auto: a window failure keeps the cited issues" {
  new_series_issue
  echo '[]' > "$STUB_DIR/window.json"
  echo 1 > "$STUB_DIR/window-status"
  issue_fixture 400 "Open feature request" "Unrelated words entirely" open ""
  jq -n '[{id: 1, body: "Prior art: #400.", author: {username: "alice"},
    system: false, created_at: "2026-01-01T00:00:00Z"}]' > "$STUB_DIR/notes-519.json"

  ri_cli 519 --state "$STUB_DIR/state"

  assert_success
  assert_output --partial "#400 — Open feature request — open — cited in this issue"
  [ "$(printf '%s\n' "$output" | head -n1)" = "[related] cited=400 similar=- window=0" ]
  [ "$(cat "$STUB_DIR/state")" = "$(printf 'source=error\nrefs=400')" ]
  [ -n "$stderr" ]
}

@test "auto: a window failure with nothing cited prints nothing and reports error" {
  new_series_issue
  echo '[]' > "$STUB_DIR/window.json"
  echo 1 > "$STUB_DIR/window-status"

  ri_cli 519 --state "$STUB_DIR/state"

  assert_success
  assert_output ""
  [ "$(cat "$STUB_DIR/state")" = "$(printf 'source=error\nrefs=')" ]
  [ -n "$stderr" ]
}

@test "auto: a project without closed issues is not an error" {
  new_series_issue
  jq -n '[]' > "$STUB_DIR/window.json"

  ri_cli 519 --state "$STUB_DIR/state"

  assert_success
  assert_output ""
  [ -z "$stderr" ]
  [ "$(cat "$STUB_DIR/state")" = "$(printf 'source=none\nrefs=')" ]
}

@test "auto: the issue itself cannot be read" {
  jq -n '[]' > "$STUB_DIR/window.json"

  ri_cli 519 --state "$STUB_DIR/state"

  assert_success
  assert_output ""
  [ -n "$stderr" ]
  [ "$(cat "$STUB_DIR/state")" = "$(printf 'source=error\nrefs=')" ]
  # No window read after the new issue failed: the forge is called once.
  [ "$(cat "$STUB_DIR/calls.log")" = "get 519" ]
}

@test "auto: one notes call per selected issue and one get per cited issue outside the window" {
  new_series_issue
  jq -n '[
    {iid: 518, title: "Frise histoire alternance cartes slider jalons",
     description: "Les cartes alternent slider date jalons",
     state: "closed", closed_at: "2026-01-05T10:00:00Z", labels: []},
    {iid: 508, title: "Taxonomie registres prise parole",
     description: "Registres et prise de parole",
     state: "closed", closed_at: "2026-01-02T10:00:00Z", labels: []}
  ]' > "$STUB_DIR/window.json"
  issue_fixture 400 "Open feature request" "Unrelated words entirely" open ""
  jq -n '[{id: 1, body: "Prior art: #400 and #518.",
    author: {username: "alice"}, system: false,
    created_at: "2026-01-01T00:00:00Z"}]' > "$STUB_DIR/notes-519.json"

  ri_cli 519

  assert_success
  [ "$(printf '%s\n' "$output" | grep -o '^#[0-9]*' | paste -sd, -)" = "#400,#518" ]
  [ "$(cat "$STUB_DIR/calls.log")" = "$(printf 'get 519\nnotes 519\nwindow\nget 400\nnotes 400\nnotes 518')" ]
}

@test "auto: a digest never exceeds 2000 characters, header included, and says it was truncated" {
  local fill digest
  fill=$(printf 'x%.0s' {1..900})
  new_series_issue
  jq -n '[]' > "$STUB_DIR/window.json"
  issue_fixture 777 "A very long history" "" closed "" '["boucle:done"]'
  jq -n --arg fill "$fill" '[
    {id: 6, body: ("NOTE3-" + $fill), author: {username: "carol"},
     system: false, created_at: "2026-01-06T00:00:00Z"},
    {id: 5, body: ("T3 <!-- boucle:triage v=1 -->\n## TL;DR\n" + $fill
      + "\n\n## Questions\n1. QONE?\n2. QTWO?\n3. QTHREE?\n\n"
      + "<details><summary>Detailed spec</summary>\n\n### Non-goals\n"
      + $fill + "\n\n</details>"), author: {username: "triage"},
     system: false, created_at: "2026-01-05T00:00:00Z"},
    {id: 4, body: ("NOTE2-" + $fill), author: {username: "bob"},
     system: false, created_at: "2026-01-04T00:00:00Z"},
    {id: 3, body: ("T2 <!-- boucle:triage v=1 -->\n## Questions\n1. A?\n2. B?\n3. C?"),
     author: {username: "triage"}, system: false, created_at: "2026-01-03T00:00:00Z"},
    {id: 2, body: ("NOTE1-" + $fill), author: {username: "alice"},
     system: false, created_at: "2026-01-02T00:00:00Z"},
    {id: 1, body: ("T1 <!-- boucle:triage v=1 -->\n## Questions\n1. D?\n2. E?\n3. F?"),
     author: {username: "triage"}, system: false, created_at: "2026-01-01T00:00:00Z"}
  ]' > "$STUB_DIR/notes-777.json"
  jq -n '[{id: 1, body: "See #777.", author: {username: "alice"},
    system: false, created_at: "2026-01-01T00:00:00Z"}]' > "$STUB_DIR/notes-519.json"

  ri_cli 519

  assert_success
  digest=$(digest_lines "$output")
  [ "$(printf '%s' "$digest" | LC_ALL=C.utf8 wc -m | tr -d ' ')" -le 2000 ]
  [[ "$digest" == *" […]"* ]]
  assert_output --partial "#777 — A very long history — closed — cited in this issue"
}

@test "ri_related_min_score: 0.30 when unset or invalid" {
  run bash -c 'forge_init() { :; }; source bin/related-issues
    ri_related_min_score; BOUCLE_RELATED_MIN_SCORE=x ri_related_min_score
    BOUCLE_RELATED_MIN_SCORE=0.4 ri_related_min_score'
  assert_output "$(printf '0.30\n0.30\n0.4')"
}

@test "auto: invalid MIN_SCORE and MAX fallbacks" {
  new_series_issue
  series_window

  ri_cli 519
  assert_success
  local default_output="$output"

  ri_cli_env BOUCLE_RELATED_MAX=abc BOUCLE_RELATED_MIN_SCORE=x -- 519
  assert_success
  [ "$output" = "$default_output" ]
}

@test "auto: disabled makes no forge call" {
  new_series_issue
  series_window

  ri_cli_env BOUCLE_RELATED_ENABLED=false -- 519 --state "$STUB_DIR/state"

  assert_success
  assert_output ""
  [ "$(cat "$STUB_DIR/state")" = "$(printf 'source=disabled\nrefs=')" ]
  [ ! -f "$STUB_DIR/calls.log" ]
}

@test "auto: the state file carries the source and the refs" {
  new_series_issue
  series_window
  issue_fixture 400 "Open feature request" "Unrelated words entirely" open ""
  jq -n '[{id: 1, body: "Prior art: #400.", author: {username: "alice"},
    system: false, created_at: "2026-01-01T00:00:00Z"}]' > "$STUB_DIR/notes-519.json"

  ri_cli_env BOUCLE_RELATED_MAX=1 -- 519 --state "$STUB_DIR/nested/dir/state"

  assert_success
  [ -z "$stderr" ]
  [ "$(cat "$STUB_DIR/nested/dir/state")" = "$(printf 'source=matched\nrefs=400,518')" ]
  [ "$(printf '%s\n' "$output" | grep -o '^#[0-9]*' | paste -sd, -)" = "#400,#518" ]
}

@test "auto: an unwritable state file is a warning, never a failure" {
  new_series_issue
  jq -n '[]' > "$STUB_DIR/window.json"
  issue_fixture 400 "Open feature request" "Unrelated words entirely" open ""
  jq -n '[{id: 1, body: "Prior art: #400.", author: {username: "alice"},
    system: false, created_at: "2026-01-01T00:00:00Z"}]' > "$STUB_DIR/notes-519.json"
  : > "$STUB_DIR/blocker"

  ri_cli 519 --state "$STUB_DIR/blocker/state"

  assert_success
  assert_output --partial "#400 — Open feature request — open — cited in this issue"
  [ -n "$stderr" ]
}

@test "auto: an empty body causes no error" {
  issue_fixture 519 "fix" "" open ""
  jq -n '[]' > "$STUB_DIR/window.json"

  ri_cli 519 --state "$STUB_DIR/state"

  assert_success
  assert_output ""
  [ -z "$stderr" ]
  [ "$(cat "$STUB_DIR/state")" = "$(printf 'source=none\nrefs=')" ]
}

@test "auto: a title-only issue is ranked on its title" {
  issue_fixture 519 "Frise histoire alternance cartes slider jalons" "" open ""
  series_window

  ri_cli 519

  assert_success
  assert_output --partial "#518 — Frise histoire alternance cartes slider jalons"
  [ "$(cat "$STUB_DIR/calls.log" | grep -c '^window$')" = "1" ]
}

@test "auto: a similar issue sharing four query words is filtered out, search keeps it" {
  issue_fixture 600 "alpha bravo charlie delta echo foxtrot" "golf hotel zulu" open ""
  jq -n '[{iid: 601, title: "alpha bravo charlie delta",
    description: "unrelated prose here", state: "closed",
    closed_at: "2026-01-05T10:00:00Z", labels: []}]' > "$STUB_DIR/window.json"

  ri_cli 600 --state "$STUB_DIR/state"

  assert_success
  assert_output ""
  [ -z "$stderr" ]
  [ "$(cat "$STUB_DIR/state")" = "$(printf 'source=none\nrefs=')" ]

  ri_cli search "alpha bravo charlie delta echo foxtrot"
  assert_success
  [ -z "$stderr" ]
  assert_output --partial "#601 — alpha bravo charlie delta — closed 2026-01-05 — similarity "
}

@test "auto: a similar issue sharing five query words is kept by both modes" {
  issue_fixture 600 "alpha bravo charlie delta echo foxtrot" "golf hotel zulu" open ""
  jq -n '[{iid: 602, title: "alpha bravo charlie delta echo",
    description: "unrelated prose here", state: "closed",
    closed_at: "2026-01-05T10:00:00Z", labels: []}]' > "$STUB_DIR/window.json"

  ri_cli 600 --state "$STUB_DIR/state"

  assert_success
  [ -z "$stderr" ]
  assert_output --partial "#602 — alpha bravo charlie delta echo — closed 2026-01-05 — similarity "
  [ "$(cat "$STUB_DIR/state")" = "$(printf 'source=matched\nrefs=602')" ]

  ri_cli search "alpha bravo charlie delta echo foxtrot"
  assert_success
  [ -z "$stderr" ]
  assert_output --partial "#602 — alpha bravo charlie delta echo — closed 2026-01-05 — similarity "
}

@test "auto: BOUCLE_RELATED_MAX=1 lists one similar issue" {
  new_series_issue
  series_window
  issue_fixture 400 "Open feature request" "Unrelated words entirely" open ""
  jq -n '[{id: 1, body: "Prior art: #400.", author: {username: "alice"},
    system: false, created_at: "2026-01-01T00:00:00Z"}]' > "$STUB_DIR/notes-519.json"

  ri_cli_env BOUCLE_RELATED_MAX=1 -- 519

  assert_success
  [ "$(printf '%s\n' "$output" | grep -o '^#[0-9]*' | paste -sd, -)" = "#400,#518" ]
  [ "$(printf '%s\n' "$output" | head -n1)" = \
    "[related] cited=400 similar=518:1.873 window=5" ]
}

@test "auto: BOUCLE_RELATED_MAX=0 lists no similar issue" {
  new_series_issue
  series_window
  issue_fixture 400 "Open feature request" "Unrelated words entirely" open ""
  jq -n '[{id: 1, body: "Prior art: #400.", author: {username: "alice"},
    system: false, created_at: "2026-01-01T00:00:00Z"}]' > "$STUB_DIR/notes-519.json"

  ri_cli_env BOUCLE_RELATED_MAX=0 -- 519

  assert_success
  [ "$(printf '%s\n' "$output" | grep -o '^#[0-9]*' | paste -sd, -)" = "#400" ]
  [ "$(printf '%s\n' "$output" | head -n1)" = "[related] cited=400 similar=- window=5" ]
}

@test "auto: usage on a non-numeric IID or an unknown option" {
  ri_cli abc
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [ -n "$stderr" ]

  ri_cli 519 --bogus
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [ -n "$stderr" ]
}

# ── show mode ─────────────────────────────────────────────────────────────

@test "show: prints the digest of each named issue" {
  issue_fixture 42 "Quiz CTA" "Original request" closed "2026-01-05T10:00:00Z" '["boucle:done"]'
  jq -n '[{id: 1, body: ("<!-- boucle:triage v=1 -->\n## TL;DR\n"
      + "The CTA opens the quiz."), author: {username: "triage"},
    system: false, created_at: "2026-01-01T00:00:00Z"}]' > "$STUB_DIR/notes-42.json"
  jq -n '{number: 43, title: "Second issue", body: "", state: "closed",
    closed_at: null, labels: [], description: ""}' > "$STUB_DIR/issue-43.json"
  jq -n '[]' > "$STUB_DIR/notes-43.json"

  ri_cli show 42 43

  assert_success
  [ -z "$stderr" ]
  [ "$(printf '%s\n' "$output" | grep -o '^#[0-9]*' | paste -sd, -)" = "#42,#43" ]
  assert_output --partial "#42 — Quiz CTA — closed 2026-01-05"
  assert_output --partial "#43 — Second issue — closed"
  assert_output --partial "Spec (validated):"
  refute_output --partial "cited in this issue"
  refute_output --partial "similarity "
  [ "$(printf '%s\n' "$output" | grep -c "^#43 — Second issue — closed\$")" = "1" ]
}

@test "show: an unknown IID exits non-zero with the error on stderr" {
  issue_fixture 42 "Quiz CTA" "" closed ""
  jq -n '[]' > "$STUB_DIR/notes-42.json"
  jq -n '{message: "404 Not Found"}' > "$STUB_DIR/issue-999.json"

  ri_cli show 42 999

  [ "$status" -eq 1 ]
  assert_output --partial "#42 — Quiz CTA — closed"
  refute_output --partial "#999"
  printf '%s' "$stderr" | grep -qF '999'
}

@test "show: usage with no IID, a non-numeric IID or an unknown option" {
  ri_cli show
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [ -n "$stderr" ]

  ri_cli show abc
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [ -n "$stderr" ]

  ri_cli show 42 --bogus
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [ -n "$stderr" ]
}

@test "show --full: prints the whole request, spec and exchange, comments removed" {
  local body
  body=$(printf 'Original request line one\n<!-- hidden -->\nOriginal request line two')
  issue_fixture 42 "Quiz CTA" "$body" closed "2026-01-05T10:00:00Z" '["boucle:done"]'
  jq -n '[
    {id: 6, body: "bob line one\nbob line two", author: {username: "bob"},
     system: false, created_at: "2026-01-06T00:00:00Z"},
    {id: 5, body: "alice first\n\nsecond paragraph", author: {username: "alice"},
     system: false, created_at: "2026-01-05T00:00:00Z"},
    {id: 4, body: "dave note", author: {username: "dave"},
     system: false, created_at: "2026-01-04T00:00:00Z"},
    {id: 3, body: ("<!-- boucle:triage v=1 -->\n## TL;DR\nSummary line.\n\n"
      + "## Questions\n1. Q1?\n2. Q2?\n\n"
      + "<details><summary>Detailed spec</summary>\n\n### Acceptance\n- AC one\n\n</details>"),
     author: {username: "triage"}, system: false, created_at: "2026-01-03T00:00:00Z"},
    {id: 2, body: "erin oldest note", author: {username: "erin"},
     system: false, created_at: "2026-01-02T00:00:00Z"}
  ]' > "$STUB_DIR/notes-42.json"

  ri_cli show --full 42

  assert_success
  [ -z "$stderr" ]
  assert_output --partial "Request:"
  assert_output --partial "Original request line one"
  assert_output --partial "Original request line two"
  refute_output --partial "hidden"
  assert_output --partial "Spec (validated):"
  assert_output --partial "## TL;DR"
  assert_output --partial "1. Q1?"
  assert_output --partial "2. Q2?"
  assert_output --partial "### Acceptance"
  assert_output --partial "- AC one"
  assert_output --partial "Exchange:"
  assert_output --partial "[erin] erin oldest note"
  assert_output --partial "[dave] dave note"
  assert_output --partial "[alice] alice first"
  assert_output --partial "second paragraph"
  assert_output --partial "[bob] bob line one"
  assert_output --partial "bob line two"
  [ "$(line_of 'Request:')" -lt "$(line_of 'Spec (validated):')" ]
  [ "$(line_of 'Spec (validated):')" -lt "$(line_of 'Exchange:')" ]
  [ "$(line_of '[erin] erin oldest note')" -lt "$(line_of '[dave] dave note')" ]
  [ "$(line_of '[dave] dave note')" -lt "$(line_of '[alice] alice first')" ]
  [ "$(line_of '[alice] alice first')" -lt "$(line_of '[bob] bob line one')" ]

  # --full is accepted at any position.
  local first_output="$output"
  ri_cli show 42 --full
  assert_success
  [ "$output" = "$first_output" ]
}

@test "show --full: caps the whole view at 20000 characters" {
  local huge
  huge=$(jq -n '"z" * 25000')
  issue_fixture 42 "Huge" "$huge" closed "" '[]'
  jq -n '[]' > "$STUB_DIR/notes-42.json"

  ri_cli show --full 42

  assert_success
  [ "$(printf '%s' "$output" | LC_ALL=C.utf8 wc -m | tr -d ' ')" -le 20000 ]
  [[ "$output" == *" […]"* ]]
}

@test "show: BOUCLE_RELATED_ENABLED=false does not disable it" {
  issue_fixture 42 "Quiz CTA" "" closed ""
  jq -n '[]' > "$STUB_DIR/notes-42.json"

  ri_cli_env BOUCLE_RELATED_ENABLED=false -- show 42

  assert_success
  [ -z "$stderr" ]
  assert_output --partial "#42 — Quiz CTA — closed"
}

# ── search mode ───────────────────────────────────────────────────────────

@test "search: free text ranks the closed issues" {
  series_window

  ri_cli search "slider par date"

  assert_success
  [ -z "$stderr" ]
  [ "$(printf '%s\n' "$output" | grep -o '^#[0-9]*' | paste -sd, -)" = "#518,#517" ]
  assert_output --partial "#518 — Frise histoire alternance cartes slider jalons — closed 2026-01-05 — similarity 1.455"
  assert_output --partial "#517 — Frise histoire alternance cartes — closed 2026-01-04 — similarity 1.000"
  refute_output --partial "[related]"
}

@test "search: nothing found is a message on stderr and an empty success" {
  series_window

  ri_cli search "zzzz"

  assert_success
  assert_output ""
  [ -n "$stderr" ]
}

@test "search: a window failure exits non-zero with the error on stderr" {
  echo '[]' > "$STUB_DIR/window.json"
  echo 1 > "$STUB_DIR/window-status"

  ri_cli search "slider par date"

  [ "$status" -eq 1 ]
  assert_output ""
  [ -n "$stderr" ]
}
