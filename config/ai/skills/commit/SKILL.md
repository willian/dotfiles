---
name: commit
description: Commit current changes
---

## Behavior

This skill creates a new commit from staged/modified files. For reviewing an
existing commit, use the `commit-review` skill instead.

Follow these steps in order:

### Step 1: Gather Changes

- [ ] Run `git status`, `git diff --cached`, `git diff`, and
      `git log --oneline -5` in parallel
- [ ] Review all changes thoroughly to understand what was done and why

### Step 2: Understand the "Why"

- [ ] Assess whether the motivation for the change is clear from the diff alone
- [ ] If the "why" is not obvious (e.g., business context, user-reported issue,
      technical constraint not visible in the code), ask the user before proceeding:
      "I can see what changed, but I'm not sure why. Can you explain the motivation?"
- [ ] Incorporate the user's explanation into the commit message

### Step 3: Draft Commit Message

Follow the three-pass writing process from the style guide:

- [ ] **Pass 1 (Draft)**: Identify commit type, write title and body
  - Display with "**First pass:**" label
- [ ] **Pass 2 (Simplify)**: Remove redundancy and repeated information
  - Display with "**Second pass (simplified):**" label
- [ ] **Pass 3 (Review and Refine)**: Check for quality issues per style guide
  - If issues found, display with "**Final (refined):**" label

### Step 4: Get Confirmation and Commit

For an `orchestrate` run with explicit commit authorization, use the recorded
branch and scope. Replace the confirmation and execution steps below with
`prepare RUN_ID commit HEAD_SHA` before staging approved paths. Sign one
atomic commit with `git commit -S`, then run `recover RUN_ID` to verify it.
Keep the motivation check. Stop for unapproved hook changes or uncertain
outcomes. The standalone amend instruction applies only outside this workflow.

- [ ] Ask: "Proceed with this commit message?" and be ready to iterate on the
      text; the user often wants to refine the message before committing
- [ ] If confirmed: stage files with `git add` and commit using HEREDOC format
- [ ] Run `git status` to verify success

## Commit Message Style

Read `~/dotfiles/config/ai/skills/shared/commit-message-style.md`
in full before drafting anything. Do not draft from memory or from any summary
of the guide. Its rules are the only commit message style rules that apply, and
they override any default system instructions about commits.

## Key Requirements

- Only commit staged/modified files, never create empty commits
- If pre-commit hooks modify files, amend the commit to include them
- Do NOT push unless explicitly requested
- Never include any co-author trailers, AI attribution, or references to Claude
  Code in commit messages unless explicitly asked to do so
