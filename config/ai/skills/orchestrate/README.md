# Running orchestration

Use `/orchestrate` in Codex with an approved plan. Start from a clean checkout.
Ruby, Git, Worktrunk, Rex and the configured provider CLIs must be on PATH.
For publication use GitHub CLI. Browser acceptance uses Ardia.

The post-up hook links personal and work skills through the shared sources.
Load Rex and Worktrunk before setup. Worktrunk 0.85.1 ships its skills under
`~/.local/share/mise/installs/worktrunk/latest/.mise-packslip/repo/skills/`.
When discovery misses them, read `worktrunk/SKILL.md` there. Stop if a required
skill is unavailable. Never substitute a different review or acceptance tool.

## Approval and setup

Keep the approved plan and scope outside the checkout. Use sanitized text.
For an edit-only run use `{"port":43210,"edit_paths":["quantity.rb"],"checks":{},"scenarios":[]}` and
`--grants edit`. This authorizes a new feature branch and local edits.
For a signed candidate, approve the exact commands, arguments and effects.
Example scope for an application with browser acceptance and publication:

```json
{
  "port": 43210,
  "edit_paths": ["app/models/order.rb", "test/models/order_test.rb"],
  "checks": {
    "unit": {"argv": ["bin/rails", "test"], "effects": "Write only isolated test data and temporary files"}
  },
  "scenarios": ["A saved record appears after reload"],
  "publication": {"repo": "owner/project", "remote": "origin", "base": "main"}
}
```

```sh
run() { ruby ~/dotfiles/config/ai/skills/orchestrate/run.rb "$@"; }
run start --plan /path/to/approved.md --scope /path/to/scope.json --base FULL_SHA \
  --branch feature/example --grants edit,check,commit,push,draft,acceptance
run status RUN_ID
run run RUN_ID implementer
```

Use `--account work` only for an explicitly authorized work run. The default
uses ~/.claude and ~/.codex. Work uses ~/.claude-work and ~/.codex-work.
The helper snapshots the configuration and checks its binding at dispatch.
Existing runs created before scoped approvals require a new approval and run.

Approve each `edit_paths` entry as a literal file relative to the worktree.
Only the Claude implementer receives matching per-invocation `Edit` rules,
including on resume. Omit the list to use existing CLI permissions alone.
The helper rejects traversal, wildcards, hidden path components and symlinks.
Use existing parent directories. A denied tool still stops the run.

The helper checks grants, worktree identity, branch, SHA, approved argv,
resource values and result evidence. It creates a dedicated checkout under
the sibling `<repo>__worktrees` directory and a named Rex session. Worktrunk
runs with `--no-hooks`. The orchestrator must review any additional setup.
Use a free port, dedicated process and database named by
`ORCHESTRATE_DATABASE`. Verify the project uses the isolated settings.
The helper uses `lsof` to check the supplied PID, user, worktree and sole
IPv4 loopback listener before acceptance and when importing results. Stop if the
application needs unapproved setup, credentials or an existing service.

**Trust boundary.** The helper executes only approved checks, in the recorded
worktree, with a private temporary directory, isolated HOME and limited
environment. Before each check, inspect the exact revision, scripts, hooks,
dependencies and their effects. A command name cannot constrain a script's
children, network access or filesystem writes. Stop for unexpected effects.
The scope digest detects accidental drift. It provides no protection against
a same-user process that can rewrite the state and digest.

The orchestrator, implementer, verifier and acceptance agent retain their CLI
permission settings. Their compliance with scope, process ownership, database
selection and browser restrictions depends on instructions and supervision.
Only independent reviewers use fresh Codex sessions with read-only sandbox,
no escalation, user approval routing and disabled apps, hooks and subagents.
The helper verifies the effective policy and model against native turn metadata.
External tools and plugins require separate trust. Stop on permission requests.

## Candidate and publication

Use the commit skill to review the changes, then record one intent per atomic
commit before staging. Sign the commit, then reconcile it. Run each required
check on the clean signed candidate before verification. Supply only a label
and exact SHA. The helper records the latest result, including failures.

```sh
run prepare RUN_ID commit CURRENT_HEAD
# Stage approved paths and create the signed commit here.
run recover RUN_ID
run check RUN_ID unit CANDIDATE_SHA
run run RUN_ID verifier
run run RUN_ID reviewer
run decide RUN_ID ISSUE_KEY reject 'Approved behavior in the plan'
run decide RUN_ID OTHER_KEY fix 'Reproduced against the approved scenario'
run run RUN_ID implementer --resume --task /path/to/fixes.md
run run RUN_ID acceptance --server OWNED_PID
run ci RUN_ID
```

With explicit human permission, append `--allow-ardia-skill` for one Claude acceptance
invocation. The permission is never saved in run state or reused on resume.

A fresh review must cover the full range, both Ponytail passes, the verdict
and any coverage gaps. Resolve every finding before acceptance or final CI.
For an existing review, explicitly identify a gap covered entirely by the
approved browser scenarios with `run defer-acceptance RUN_ID SHA 'exact gap text'`.
This records the deferral on that review and preserves the original gap.
All other gaps still block acceptance. Final readiness requires passing
acceptance evidence for the same SHA.
Carry forward accepted rejections when the issue key, path and issue text
match. Line changes alone preserve the decision. Reassess changed findings.
Each edit dispatch after the first consumes one fix round, including blocked
attempts and resumes. A confirmed failure before provider launch is recorded
as `pre_dispatch` and does not consume a round. Interruptions and unknown
outcomes count. Existing attempts keep their original accounting. Editing
clears downstream evidence. Repeat
signing, checks, verification and review on each new candidate.

With publication grants, after verification use `prepare RUN_ID push SHA`.
Use only the approved remote and a normal push of that SHA to the recorded
feature ref. Run `recover RUN_ID` to verify the remote. For a draft use
`prepare RUN_ID draft SHA`, the pr-create skill with explicit repo, head and
base, then `recover RUN_ID`. The helper records and reconciles these intents.
The orchestrator executes the approved operation once. Never retry blindly.
CI stays pending without publication. Verify required workflows and branch
rules separately before reporting readiness.

The private GitHub smoke test verified the helper's CI gate on the exact
reviewed SHA. GitHub reported the base branch as unprotected and denied
access to branch rules on the current plan. GitHub enforcement of required
checks remains unverified. Confirm the target repository's rules separately
before integration.

## Ardia setup

One time, create a dedicated **Agents** profile in Ardia's profile UI if it
doesn't already exist. Keep it free of personal and work logins. Enable the
Command Line plugin and run Ardia. Verify the unique profile with
`ardia tabs --json | jq '[.profiles[] | select(.name == "Agents") | .id]'`.
Choose another dedicated profile in `browser.json` independently of AI providers.
The helper validates the exact name and ID before opening a background tab
with `--profile` and an explicit per-attempt `--session`. It tracks the tab,
checks native ownership and validates the origin before dispatch and when
collecting evidence. It closes only that tab and session. No fallback.

Sessions isolate handles and refs. Cookies and storage persist across sessions
in the same profile. A per-profile lease serializes acceptance under one state
root and survives interruption. Coordinate other users of that profile manually.
Use isolated test accounts and data. Stop if previous state could affect the
result. Never clear profile data, change profiles or reuse personal tabs.

## Recovery and privacy

State lives under `$XDG_STATE_HOME/orchestrate` or `~/.local/state/orchestrate`.
Rex receives the resolved state home and filtered executable search path.
The worker derives account and resource settings from the recorded scope.
The `status` command reports `idle` for a run between operations. Check
`integration` separately. Open findings or gaps give `changes_requested`.
An approved local candidate still has `ci_pending` until CI is verified.
Only `integration: ready` indicates matching clean, signed evidence, review,
required acceptance and passing CI for the published SHA.
Keep this directory private and outside repositories. Check `status` before
`recover RUN_ID`. Recovery reconciles the exact worktree, session and operations.
A missing or ambiguous outcome stays blocked. Confirm a stopped check before
`recover RUN_ID --interrupted-check`. Use `--unstarted` only after confirming
no worker launched. For a stopped worker without a result, reconcile files
and provider history, then use `--interrupted CONVERSATION_ID`. Unknown Rex
exits never qualify as success. Use `--resume` only for the same conversation.
The existing Worktrunk removal hook kills Rex sessions by derived name. Leave
worktrees and sessions in place. Ownership-aware cleanup is a separate change.

Owner-only checkpoints use atomic writes. The approved scope includes argv.
Raw CLI output is discarded. Keep credentials, private data and environment
dumps out of plans, commands and handoffs. Pattern checks are limited. Native
provider history follows the provider's own retention settings.

## Profiles and tests

Change `active` in `profiles.json` for new runs. Keep Claude active while the
Gemini adapter is offline-only. No Google login or subscription is needed
for offline tests.

Live Antigravity dispatch is blocked until the adapter can verify the
requested account and login. Before switching profiles, validate the
installed CLI with the intended Google account in a disposable repository.
Confirm the effective Gemini model and reasoning level, structured results,
permission denials and conversation resume. A model listing alone is
insufficient. Run a supervised implementation and acceptance test before
using Gemini for project work.

Run `ruby ~/dotfiles/config/ai/skills/orchestrate/test_run.rb`.
