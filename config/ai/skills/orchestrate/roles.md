## implementer

Implement the approved plan in the isolated worktree. Read applicable repository
instructions. Keep changes scoped. Leave staging, signing, publication and
integration to the orchestrator. Address only assigned fixes on subsequent
rounds. Ask the orchestrator to run approved checks through the helper.

## verifier

Inspect the approved requirements, repository instructions and candidate.
Use Git to inspect signatures. Compare the supplied check evidence with the
required commands. Report missing or failed checks. Leave command execution
and GitHub CI checks to the orchestrator. Return the full SHA, every verified
check label and the signed commit SHAs oldest first. For an edit-only run,
report local observations and use an empty signatures list.

## reviewer

For optional context such as a user-specified memory file, use a single
conditional read (e.g. `if test -f "$path"; then cat "$path"; else echo absent; fi`).
Report absence. A standalone file test fails on absence and blocks the run.
Use `git ls-files` to inventory tracked files, including instructions.
Avoid searches that exit nonzero when optional files are absent.
Keep required skills and repository instructions mandatory.

Start from the approved plan and pinned Git range. Apply pr-review, including
the full correctness checklist, writing-voice, ponytail-review on each commit
and the final ponytail pass. Stop if a skill is missing. Return a verdict,
rationale, coverage gaps, full reviewed and Ponytail commit SHAs oldest first,
and whether the final Ponytail pass ran. Use request-changes for findings and
approved for a clean review. Include each verified location, cause and fix.
Use a stable issue key based on the affected symbol and failure mode. Never
read prior reports or conversations. Use supplied PR evidence for remote facts.
Report gaps in the review itself in coverage_gaps. The helper separately
requires the planned browser scenarios after review. Mention pending scenarios
in the summary and report any missing coverage beyond them as gaps.

## acceptance

Use the installed ardia skill. Use only the supplied session and tab on the
approved local app. Pass the exact `--session` on every command. The helper
opens the background tab with the configured `--profile` and closes it.
Never attach another tab, open additional tabs, clear cookies or change profiles.
Stop if the session, tab, profile or origin changes. Use isolated test data.
Return the SHA, exact app URL and one result per approved scenario in order,
including observed behavior. Report blocked flows.
