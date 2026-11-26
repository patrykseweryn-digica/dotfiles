# Issue tracker: GitHub

Scope: p-severin/dotfiles.
Use the gh CLI with --repo p-severin/dotfiles.
Issues, specs, and tickets live in GitHub Issues.

Read the full issue body, labels, and comments before working.
Publish one issue per approved ticket, blockers first.
Apply ready-for-agent to fully specified implementation tickets.
Do not modify or close a parent issue when publishing child tickets.
Edit `issues/<number>.md` when that file exists.
CI on master publishes the file to GitHub.
Do not ask the operator to paste an issue body.

## Blocking

Use native GitHub issue dependencies, with blocker database IDs.
Also list blocking issue references in each ticket's Blocked by section.
If native dependencies are unavailable, use those references as fallback.
A ticket can start only when all blockers are closed.

## Wayfinding

A map is one issue labelled wayfinder:map.
Link child tickets as native sub-issues.
If unavailable, use a map task list and a Part of reference on each child.
Use wayfinder:research, wayfinder:prototype, wayfinder:grilling,
or wayfinder:task for children.
Work unassigned children whose blockers are closed; claim before working.
Record results before closing a ticket.

## Verification gate

Every implementation issue must run `maintain-verification-skill` or
`maintain-formal-verification-skill` for the changed behavior. If no suitable
project skill exists, run `create-verification-skill` or
`create-formal-verification-skill` and prove its instructions work.
Keep project skills in `.agents/skills/`. Record the selected skill, coverage,
commands, results, and limitations before closing the issue. A blocked check
is not a successful verification. Never weaken checks to hide a product bug.

## Pull requests as a triage surface

PRs as a request surface: no.
