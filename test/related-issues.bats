#!/usr/bin/env bats
# test/related-issues.bats — pure-function tests for bin/related-issues.
#
# The scoring, selection and citation helpers read standard input and write
# standard output. Each test sources the script in a fresh bash with
# forge_init stubbed, so no forge call can escape at source time.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  bats_require_minimum_version 1.5.0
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
  assert_output ""
  [ -z "$stderr" ]

  run --separate-stderr bash -c 'forge_init() { :; }; source bin/related-issues; ri_digest "$1" "$2"' _ \
    '{"number": 7, "title": "T", "description": null, "labels": [{"name": "boucle:done"}]}' '[]'
  assert_success
  assert_output ""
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
