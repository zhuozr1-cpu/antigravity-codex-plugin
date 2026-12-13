# Prompt Templates for Codex Delegation (Git & SVN)

Use these templates when writing prompt files for `codex_run.ps1` / `codex_run.sh`.
Tailor concrete file paths, VCS commands (`git` vs `svn`), verification commands, and
constraints to the current repository.

---

## 1. Implementation Task Spec (`exec`)

```markdown
# Task Specification

## Goal
<One concise paragraph describing the exact deliverable and desired behavior.>

## Allowed Scope
- May modify: `<path/to/file1>`, `<path/to/dir/>`
- May create: `<path/to/new_file>`
- Do NOT modify: `<protected files/dirs>`, lockfiles, or unrelated code.

## Requirements & Edge Cases
1. <Requirement 1>
2. <Requirement 2>
3. <Edge case handling>

## Constraints
- Follow the existing project code style and conventions.
- Version control safety (pick the one matching this repo):
  - Git: Do NOT run `git commit`, `git push`, `git reset`, or `git checkout --`.
  - SVN: Do NOT run `svn commit`, `svn revert`, `svn update`, or `svn cleanup --remove-unversioned`.
- Do NOT add new third-party dependencies unless explicitly listed above.

## Mandatory Self-Check Gate (Required Before Finishing)
Do NOT finish until all of the following are completed:
1. **Diff & Scope Self-Review**:
   - Git repo: Run `git status --short` and `git diff` (and re-read any new untracked files).
   - SVN working copy (with `svn` CLI): Run `svn status` and `svn diff` (and re-read any `?` untracked files).
   - No VCS CLI available: Re-read every created/modified file directly.
   Confirm zero out-of-scope edits, no leftover debug artifacts, and every requirement and
   edge case above is satisfied.
2. **Execute Verification**: Run every required check below:
   - `<exact test / build / lint / smoke command>`
   If any check fails, fix the issue and re-run until it passes. Never claim a check passed
   without running it. If a check cannot run due to environment/sandbox limits, state
   `BLOCKED` with the exact error output.

## Final Response Format
Summarize in concise bullets:
1. **Changes**: Files created/modified and why.
2. **Self-Check Checklist**: Requirement/edge-case status + diff scope confirmation.
3. **Verification Results**: Exact commands run and key observed pass/fail output (or `BLOCKED` reason).
4. **Caveats**: Any remaining risks or open questions.
```

---

## 2. Targeted Rework Feedback (`resume`)

```markdown
# Review Findings — Rework Required

Independent verification found the following issues. Fix ONLY these items and keep all
previously passing behavior intact:

1. **[<file_path>:<line>]** <Concrete defect or failing assertion>
   - Observed: <actual behavior or exact error message>
   - Expected: <required behavior>

2. **[<file_path>]** <Scope creep / missing edge case / lint failure>
   - Required action: <exact fix>

## Mandatory Self-Check Before Finishing
1. Self-review changes (`git status --short` + `git diff` for Git, `svn status` + `svn diff`
   for SVN, or re-read modified files if no VCS CLI is installed) to verify only the
   requested fixes were made and no previously passing behavior was broken.
2. Re-run `<exact test / build / lint command>` and fix any failure before finishing.
3. Report the exact commands run and observed pass/fail output concisely.
```

---

## 3. Independent Second-Opinion Review (`read-only` or `review`)

```markdown
# Code Review Request

Review the changes critically for:
1. Functional correctness and edge cases.
2. Security, error handling, and resource cleanup.
3. Unintended regressions or missing test coverage.

Do NOT modify any files. Group findings by severity (Critical / Major / Minor) with
exact file paths and line numbers. If no issues are found, state "NO_BLOCKING_ISSUES".
```
