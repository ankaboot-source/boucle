# Bienvenue dans {{PROJECT_NAME}}, @{{LOGIN}}

Vous venez d'être ajouté·e à ce projet. Ce projet utilise **boucle**, un assistant qui transforme une issue en changement proposé, et ce petit guide vous montre comment travailler avec lui. Lisez-le une fois : trois minutes suffisent.

## Ce que fait boucle

Vous décrivez ce que vous voulez dans une **issue**. Boucle l'analyse, rédige un cahier des charges court, puis le met en œuvre et propose une merge request. Vous gardez la main à deux moments : vous approuvez le cahier des charges, et un humain approuve la merge request.

## Demander un changement

1. Ouvrez une issue. Décrivez le problème et le résultat attendu, en langage simple. Une issue, un seul changement.
2. Confiez-la à boucle : ajoutez le label `boucle:triage`, ou assignez l'issue au compte du robot.
3. Boucle répond par un commentaire qui contient le cahier des charges.

## Approuver le cahier des charges

- Réagissez avec 👍 sur le commentaire de cahier des charges de boucle. Seul·e l'auteur·e de l'issue peut approuver.
- Une réponse écrite n'est pas une approbation : elle modifie la demande et boucle analyse l'issue de nouveau. Répondez quand vous voulez ajouter ou corriger quelque chose, puis approuvez le nouveau cahier des charges avec 👍.
- Si quelqu'un d'autre a ouvert l'issue, demandez à cette personne d'approuver.

## Pendant que boucle travaille

- Quand boucle vous assigne l'issue, il attend quelque chose de vous : votre approbation, une réponse, ou votre décision sur la merge request. Ce n'est pas une nouvelle tâche.
- N'ajoutez et ne retirez jamais un label `boucle:` vous-même. Ces labels représentent l'état de boucle ; les modifier casse le suivi de votre issue.
- Ne fusionnez jamais votre propre merge request. Demandez la relecture à un autre membre.

## Si vous êtes mainteneur ou mainteneuse

- Ne poussez jamais directement sur la branche principale. Tout changement passe par une issue et une merge request, même une petite correction, pour que les vérifications du projet s'exécutent et que quelqu'un relise.
- Les règles du projet pour les contributeurs sont dans sa documentation, liée ci-dessous.

## Où trouver de l'aide

- Le tableau de bord liste ce qui attend votre réponse : {{BOARD_URL}}
- La documentation du projet est liée dans la section suivante.
- La documentation de référence de boucle : {{LOOP_DOC_URL}}
- Le site de boucle : https://boucle.dev

<!-- boucle:onboard v=1 user={{LOGIN}} -->
