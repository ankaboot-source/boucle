# Working interactively with boucle

A guide for people who use a coding assistant (Claude Code, Codex, OpenCode, Cursor…) on this project.

Boucle does not replace that interactive work. It frames it, so that your work and the autonomous loop's work can read each other, and so the project keeps a record of every change.

## What boucle adds to interactive work

Without boucle, an assistant session produces a change whose history stays in the conversation. With boucle:

1. **The issue is the starting point of every change.** Before coding, open an issue that describes the context, the goal, the acceptance criteria, the open questions and the documents concerned. That issue remains the reference description of the change, whether you or the loop deliver it.
2. **You choose who does the work.** Add the `boucle:triage` label (or assign the issue to the bot): the autonomous loop takes the issue, from analysis to production, with a review by an agent. Leave the issue with no `boucle:` label: your own session delivers it. In both cases the change arrives as a merge request reviewed by a human.
3. **Your assistant reads the same rules as the loop.** The project's rules are in `AGENTS.md`, and the list of mistakes already made is in `LESSONS.yml`. The loop and your assistant read both: a mistake fixed once does not recur.
4. **The documentation moves with the code.** Every change updates, in the same merge request, the documents it concerns.
5. **The status board shows who is waiting for what.** It is the project's “boucle — status board” issue: it lists the issues waiting for your answer, in progress or blocked.
6. **The loop and you can each take over the other's work.** In an issue comment, `boucle pause` puts the loop on hold so you can take an issue in progress, `boucle resume` hands it back, `boucle restart` begins again from the start, and `boucle takeover` prints the steps to follow.

## An interactive piece of work, step by step

1. Open the issue, with no `boucle:` label.
2. Ask your assistant to deliver it. It reads the issue, the project rules and the list of mistakes, then works on the branch `boucle/<number>-<name>`.
3. Review the merge request and have it merged.
4. Close the issue with `boucle done <number>` if the merge happens while your session is still active; otherwise the engine closes it automatically when the merge request is merged, and the doctor sweeps a missed webhook. The close checks the change is merged, publishes the evidence, closes the issue and deletes the branches.

## Going further

- The boucle website: https://boucle.dev
