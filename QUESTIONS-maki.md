# Questions pour le Metronome — réponses attendues

Cinq décisions. Chacune a ma proposition ; réponds `oui` ou corrige la ligne.
Fichier non versionné : il ne part pas dans un commit.

---

## Q1 — Pousser la branche et ouvrir la PR ?

Rien n'est poussé. `metronome/engine-portable-skill-driven` porte ~20 commits :
moteur Rust (`engine/`), plan et config du dépôt (`.metronome/`), trois coupes
Lua (`converge.lua`, `checks.lua`, `recover.lua`) et leurs gardes.

Tant que `engine/` n'est pas sur `master`, toute tâche taillée dans `master` ne
voit pas le moteur : c'est ce qui a fait dérailler un tour de modèle.

Proposition : `git push -u origin metronome/engine-portable-skill-driven` puis
PR vers `master`.

Réponse :

    [ ] oui, pousse et ouvre la PR
    [ ] pousse seulement, pas de PR
    [ ] attends encore

---

## Q2 — Le moteur Rust remplace la pipeline Lua pour qui ?

C'est la décision de fond qui manque pour re-découper T-0011 (feuille Python
alors que la réponse contraignante est Rust) et les 21 tâches qui en dépendent,
sur deux épics entiers.

Proposition : **tous les projets** que Metronome pilote, pas seulement ce dépôt.
C'est la raison d'être d'un binaire portable.

Réponse :

    [ ] tous les projets
    [ ] ce dépôt seulement
    [ ] autre :

---

## Q3 — Périmètre de T-001d (« check régulièrement les états »)

La feuille n'a ni fichiers ni acceptance.

Proposition : `metronome status --watch` en **lecture seule** — il rend la board
et se rafraîchit, il ne décide rien et n'écrit rien dans l'état. Fichiers :
`engine/src/board.rs`, `engine/src/main.rs`, `docs/agent-sessions.md`,
`engine/skill/SKILL.md`. Test : deux rendus, état identique avant/après.

Réponse :

    [ ] oui
    [ ] autre périmètre :

---

## Q4 — Quarantaine `gate_cycle` (T-001a / T-001b)

T-001a lance `tests/docs.sh`, qui appartient à T-001b.

Proposition : `tests/docs.sh` appartient à **T-001b seul** ; T-001a le retire de
sa feuille, avec une ligne qui dit pourquoi (une feuille ne lance pas le test
d'une autre).

Réponse :

    [ ] oui
    [ ] autre :

---

## Q5 — Noms des outils exposés par maki (dernière coupe, `p1pe`)

`p1pe` supprime `pipeline.lua` et réduit le runtime à ce que le panneau lit.

Proposition : garder les noms actuels (`metronome_submit`, `metronome_status`,
`metronome_retry`, …) — ils sont dans tes prompts et tes habitudes — et les
implémenter par-dessus le CLI (`board`, `send`, `tick`, `annex report`).

Réponse :

    [ ] garder les noms actuels
    [ ] aligner sur le CLI
    [ ] autre :

---

## Ce que je ne peux pas faire d'ici (ton hôte)

- `metronome_retry` sur **T-0002**, **T-0007**, **T-0009** — ta fenêtre de quota
  est ouverte (vérifiée à 22:15 UTC par un appel réel).
- Relancer la qualification de l'intention `truncate()` (check rouge qui ne nomme
  pas l'assertion).
- `/reload` de la session maki **PID 375626**, qui a encore les anciens modules en
  mémoire.

## Ce qui tourne pendant ce temps

`T-20261205-1mpl` (quatrième coupe : le worktree) est en deuxième passe après un
check rouge ; `T-20261205-p1pe` (la boucle) la suit. Les trois premières coupes
sont `done` : `converge.lua` (936 l.), `checks.lua` (1530 l.), `recover.lua`
(1048 l.), suite Lua verte à chaque étape.
