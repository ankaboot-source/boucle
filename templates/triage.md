<!-- boucle:triage v=1 -->

## TL;DR
{{tldr}}

## Diagram *(mandatory when ## Metadata declares a structural impact; omit otherwise)*
{{diagram_caption}}

```mermaid
%%{init: {"theme":"base","themeVariables":{"background":"#ffffff","primaryColor":"#f5c842","primaryTextColor":"#0d1117","primaryBorderColor":"#c9a233","secondaryColor":"#fdf3d7","secondaryTextColor":"#0d1117","tertiaryColor":"#e8e6f5","tertiaryTextColor":"#0d1117","textColor":"#0d1117","titleColor":"#0d1117","nodeTextColor":"#0d1117","lineColor":"#6b6f80","clusterBkg":"#faf7f2","clusterBorder":"#c9a233","edgeLabelBackground":"#ffffff","labelBackgroundColor":"#ffffff","attributeBackgroundColorOdd":"#ffffff","attributeBackgroundColorEven":"#faf7f2","actorTextColor":"#0d1117","signalTextColor":"#0d1117","noteBkgColor":"#fdf3d7","noteTextColor":"#0d1117","labelBoxBkgColor":"#fdf3d7","labelTextColor":"#0d1117","fontFamily":"Sora, system-ui, sans-serif","fontSize":"14px"}}}%%
{{mermaid_body}}
```

<!-- boucle:diagram v=1 types={{diagram_types}} -->

## Questions
{{questions}}

If no blocking questions, write "none" on its own line.

## Creative proposals *(optional — omit if you did not run Phase 3)*
{{creative_proposals}}

## Consequences *(optional — omit if you did not run Phase 3)*
{{consequences}}

<details><summary>📄 Detailed spec — analysis and criteria</summary>

## Analysis
{{analysis}}

## Criteria

### Acceptance
- [ ] **Happy path** — Given {{context}}, When {{action}}, Then {{result}}
- [ ] **Edge case** — Given {{boundary}}, When {{action}}, Then {{result}}
- [ ] **Error state** — Given {{failure}}, When {{action}}, Then {{recovery}}
- [ ] **Non-functional** — Given {{constraint}}, When {{action}}, Then {{bar}}

### Must-haves
- **Truths** — {{truths}}
- **Artifacts** — {{artifacts}}
- **Key links** — {{key_links}}

### Non-goals
- {{non_goal_1}}
- {{non_goal_2}}

## Recurring theme *(optional — omit if no prior instances found)*
🔁 Part of a recurring class (see #{{prior1}}, #{{prior2}}). Consider a root-cause fix, not a patch.

<!-- boucle:recurring v=1 refs={{prior1}},{{prior2}} -->

</details>

## Metadata
<details><summary>machine block — CI reads this, you do not have to</summary>

<!-- boucle:impacts v=1 kinds={{impacts_kinds}} -->
<!-- boucle:files v=1 paths={{impacted_files}} -->
- **Impacts** — 🏗️ {{impacts_visible}}
- **Impacted files** — 📁 `{{impacted_files}}`
- **Size** — {{size}}
- **Validation** — {{validation}}
- **Disposition** — {{disposition}}

</details>
