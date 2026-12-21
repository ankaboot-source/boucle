# Travailler en mode interactif avec boucle

Guide pour les personnes qui utilisent un assistant de code (Claude Code, Codex, OpenCode, Cursor…) sur ce projet.

Boucle ne remplace pas ce travail interactif. Il l'encadre, pour que votre travail et celui de la boucle autonome se lisent l'un l'autre et pour que le projet garde la trace de chaque changement.

## Ce que boucle ajoute au travail interactif

Sans boucle, une session d'assistant produit un changement dont l'historique reste dans la conversation. Avec boucle :

1. **L'issue est le point de départ de tout changement.** Avant de coder, ouvrez une issue qui décrit le contexte, l'objectif, les critères d'acceptation, les questions ouvertes et les documents concernés. Cette issue reste la description de référence du changement, que ce soit vous ou la boucle qui le réalisez.
2. **Vous choisissez qui réalise le travail.** Ajoutez le label `boucle:triage` (ou assignez l'issue au robot) : la boucle autonome prend l'issue, de l'analyse jusqu'à la mise en production, avec une relecture par un agent. Laissez l'issue sans label `boucle:` : c'est votre session qui la réalise. Dans les deux cas, le changement arrive par une merge request relue par un humain.
3. **Votre assistant lit les mêmes règles que la boucle.** Les règles du projet sont dans `AGENTS.md`, et la liste des erreurs déjà rencontrées dans `LESSONS.yml`. La boucle et votre assistant lisent les deux : une erreur corrigée une fois ne se répète plus.
4. **La documentation évolue avec le code.** Chaque changement met à jour, dans la même merge request, les documents qu'il concernait.
5. **Le tableau de bord indique qui attend quoi.** C'est l'issue « boucle — status board » du projet : elle liste les issues en attente de votre réponse, en cours ou bloquées.
6. **La boucle et vous pouvez reprendre la main l'un sur le travail de l'autre.** Dans un commentaire d'issue, `boucle pause` met la boucle en attente pour que vous repreniez une issue en cours, `boucle resume` lui rend, `boucle restart` recommence depuis le début, et `boucle takeover` affiche la marche à suivre.

## Le déroulé d'un travail interactif

1. Ouvrez l'issue, sans label `boucle:`.
2. Demandez à votre assistant de la réaliser. Il lit l'issue, les règles du projet et la liste des erreurs, puis travaille sur la branche `boucle/<numéro>-<nom>`.
3. Relisez la merge request et faites-la fusionner.
4. Fermez l'issue avec `boucle done <numéro>` si la fusion a lieu pendant que votre session est encore active ; sinon le moteur la ferme automatiquement à la fusion de la merge request, et le docteur rattrape un webhook manqué. La fermeture vérifie que le changement est fusionné, publie les preuves, ferme l'issue et supprime les branches.

## Pour aller plus loin

- Le site de boucle : https://boucle.dev
