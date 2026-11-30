# Agent-centric workflow: design

Status: approved

## Intent

Raise speed and quality on personal and work projects by letting agents drive
delivery, without regressions, while the owner grows as an engineer.

## Goals

- After a design is approved, an agent delivers a verified, green PR unaided.
- Design starts from the ideal state, then weighs the gap to the current one.
- The agent never merges without being told to.
- Work repos never receive a direct push to the default branch.

## Non-goals

- Turning off or changing the learning-output-style plugin. Its requests for
  hand-written code will keep conflicting with the delivery flow.
- Setting up GitHub branch protection.
- Detecting colleagues' branches in the hook (a written rule only).

## Anti-goals

- A PR that claims more verification than was run.
- Ceremony on small tasks.
- A guard that silently allows what it cannot understand.

## Approaches

| | What | Trade-off |
|---|---|---|
| A | Rewrite `CLAUDE.md` only | Least work; prompts keep interrupting agents |
| B | A + permission settings | Smooth, but only text protects work default branches |
| **C (chosen)** | B + guard hook | More code and tests; catches mistakes mechanically |

## 1. Rules in `claude/CLAUDE.md` (at most 100 lines)

**Delivery**

1. A request to change something covers branch, commit, push and PR.
   Questions and investigations do not.
2. Every branch gets its own new git worktree.
3. Write tests, implement, verify statically and at runtime.
4. A fresh-context reviewer checks the diff.
5. The PR lists commands run, results and what was not verified. It stays a
   draft if something important could not be verified.
6. Fix CI until green, report, stop. Merge only when told to.

**Design** (architecture, interfaces, data, security, hard-to-reverse choices)

1. The agent states the goal and hard constraints, with no solution. Current
   design is a constraint only when something depends on it.
2. The owner sketches an ideal. "just ship" skips this step.
3. The agent presents its own ideal, built from the goal, and critiques the
   differences.
4. Compare the agreed ideal with what exists. Mark each gap with effort, risk
   and value, as now, later or never.
5. On approval, start delivery.

Routine choices skip the design flow. The design sketch is the one planned
hand-back; implementation stays with the agent.

**Git**

- Check the repo's conventions first: its `CLAUDE.md`, contributing guide,
  branch rules and what a push triggers.
- Work repo: new branch and PR, never a direct push to the default branch,
  never a push to a colleague's branch.
- Personal repo: follow its convention; direct pushes only when asked. In a
  repo whose convention is direct pushes, the old "only when asked" rule for
  commit and push still applies.
- A repo is work unless its remote belongs to a personal account. Unsure means
  work.
- Force-push and history rewrites only when asked.

These replace Critical Rule 1, and update Definition of Done and Pull Requests.

## 2. Guard hook: `claude/hooks/git_guard.py`

Python, standard library only. `PreToolUse` on `Bash`.

| Command | Work repo | Personal repo |
|---|---|---|
| Push to default branch (incl. force, `--all`, `--mirror`) | deny | ask |
| Other force-push, remote branch delete, tag push | ask | ask |
| Merge a PR (`gh pr merge`, `gh api` merge or ref update) | ask | ask |
| Other push, commit, PR creation | no opinion | no opinion |

- Personal account names come from an untracked per-machine file,
  `~/.claude/git-guard.json`. Missing file: every repo is work.
- A push or merge whose target cannot be determined, or an internal error on
  one: ask.
- Limit: reading command text can be bypassed. It is not a security boundary.

## 3. Settings, per machine

Register the hook, verify it live, and only then remove the `ask` rules for
`git commit`, `git push` and `gh pr create`. The other `ask` rules stay.

## 4. Also update

- Sync scripts, their tests and the CI workflow, for the new hook.
- `.gitignore` exception for this doc; README section on Claude Code.
- References to the old rule in `~/.claude/reference/engineering-standards.md`
  and `~/.claude/skills/fanout-reconcile/SKILL.md` (neither is synced).

## 5. Amendment: work machines (approved after review)

The repo is also used on work machines.

- `git-guard.json` gains `protected_branches` (patterns), guarded like the
  default branch. An invalid file makes every push ask.
- The hook also asks before: GitLab push options that queue an auto-merge;
  GitHub workflow runs and releases; GitLab merges, pipeline runs and
  releases; Azure PR completion, pipeline runs and ref changes; and `gh api` /
  `glab api` writes that do the same or remove branch protection. Rerunning a
  CI job stays unguarded, because fixing CI needs it.
- `SYNC_SKIP="claude-md"` leaves out only `CLAUDE.md`.
- `CLAUDE.md` imports `~/.claude/CLAUDE.local.md`, which is never synced.
- The sync warns while the hook is unregistered.
- References to files the repo does not carry are marked optional.
- CI runs the hook tests on Python 3.9 and on macOS.
- Guard rule wording: "If a guard denies a command, follow its reason and never
  achieve the same effect another way. If it asks only because it can't read
  the command, you may rerun it in a plainer form it can check."

## Verification

- Hook unit tests, at least 80% coverage; existing suites stay green.
- Live check in a throwaway repo with a work-like local remote.
- Confirm how `deny` and `ask` behave in auto mode; the docs are silent on
  bypass mode.

## Left to the builder

Command parsing, file layout of tests, PR template wording.
