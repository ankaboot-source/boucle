# Welcome to {{PROJECT_NAME}}, @{{LOGIN}}

You were just added to this project. This project uses **boucle**, an assistant that turns an issue into a proposed change, and this short guide shows you how to work with it. Read it once: it takes three minutes.

## What boucle does

You describe what you want in an **issue**. Boucle analyses it, writes a short specification, then implements it and submits a merge request. You stay in control at two moments: you approve the specification, and a human approves the merge request.

## How to ask for a change

1. Open an issue. Describe the problem and the expected result in plain language. One issue, one change.
2. Hand it to boucle: add the `boucle:triage` label, or assign the issue to the bot account.
3. Boucle answers with a specification comment on the issue.

## How to approve the specification

- React with 👍 on boucle's specification comment. Only the issue's author can approve.
- A written reply does not approve: it changes the request and boucle analyses the issue again. Reply when you want to add or correct something, then approve the new specification with 👍.
- If someone else opened the issue, ask that person to approve.

## While boucle works

- When boucle assigns the issue back to you, it is waiting for you: your approval, an answer, or your decision on the merge request. It is not a new task.
- Never add or remove a `boucle:` label yourself. These labels are boucle's state; changing them breaks the follow-up of your issue.
- Never merge your own merge request. Ask another member to review it.

## If you are a maintainer

- Never push directly to the main branch. Every change goes through an issue and a merge request, including small fixes, so that the project's checks run and someone reviews.
- The project's rules for contributors are in its documentation, linked below.

## Where to get help

- The status board lists what is waiting for you: {{BOARD_URL}}
- The project's documentation is linked in the next section.
- Boucle's reference documentation: {{LOOP_DOC_URL}}
- Boucle's site: https://boucle.dev

<!-- boucle:onboard v=1 user={{LOGIN}} -->
